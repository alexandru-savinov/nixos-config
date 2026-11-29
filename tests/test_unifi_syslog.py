"""Exercise the collector with synthetic events and an inherited UDP socket."""
import importlib.util
import ipaddress
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = Path(os.environ.get("UNIFI_SYSLOG_SCRIPT", ROOT / "hosts/rpi5-full/unifi-syslog.py"))
FIXTURES = Path(os.environ.get("UNIFI_SYSLOG_FIXTURES", ROOT / "tests/fixtures/unifi-syslog.txt"))
spec = importlib.util.spec_from_file_location("unifi_syslog", SCRIPT)
collector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(collector)
LINES = FIXTURES.read_text().splitlines()


class UniFiSyslogTests(unittest.TestCase):
    def test_parser(self):
        events = [collector.parse(line) for line in LINES]
        self.assertEqual([e["class"] for e in events], [
            "ips-alert", "admin-login", "admin-login", "config-change", "client-new",
            "firewall-block", "unknown", "unknown", "ips-alert", "admin-login",
        ])
        self.assertEqual(events[0]["severity"], "medium")
        self.assertEqual(events[0]["syslog"]["host"], "gateway.example")
        self.assertEqual(events[0]["cef"]["name"], "Threat Detected | Blocked")
        self.assertEqual(events[0]["cef"]["extensions"]["msg"], "synthetic x=y detail")
        self.assertEqual(events[1]["outcome"], "ok")
        self.assertEqual(events[1]["source"], "203.0.113.4")
        self.assertEqual(events[1]["syslog"]["app"], "unifi")
        self.assertEqual(events[2]["outcome"], "fail")
        self.assertEqual(events[2]["source"], "192.0.2.4")
        self.assertEqual(events[6]["raw"], LINES[6])
        self.assertEqual(events[8]["severity"], "high")
        self.assertEqual(events[9]["source"], "2001:db8::4")

    def test_rotation_never_exceeds_cap_and_recovers_partial_tail(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for index in range(50):
                if index in (0, 25):
                    log = collector.EventLog(root, segment_bytes=160)
                with self.subTest(index=index):
                    log.append({"sequence": index, "raw": "\u2603" * 12})
                    self.assertLessEqual(sum(p.stat().st_size for p in root.iterdir()), 640)
            active = root / "events.jsonl"
            data = active.read_bytes()
            with active.open("ab") as handle:
                handle.write(b'{"partial"')
            collector.EventLog(root, segment_bytes=160)
            self.assertEqual(active.read_bytes(), data)
            kept = [json.loads(line)["sequence"] for p in root.glob("*.jsonl")
                    for line in p.read_text().splitlines()]
            self.assertEqual(max(kept), 49)
            self.assertNotIn(0, kept)
            self.assertEqual(len(kept), len(set(kept)))

    def test_alarm_windows_and_local_source_policy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            receiver = collector.Feed(root, [ipaddress.ip_network("192.0.2.0/24")])
            now = 2_000_000_000
            collector.write_alarm_stamps(root, now)
            self.assertTrue(all((root / f"{name}-clean").stat().st_mtime != 1
                                for name in collector.ALARMS))
            receiver.record(LINES[0].replace("|4|", "|3|"), "192.0.2.1", now)
            receiver.record(LINES[1].replace("203.0.113.4", "192.0.2.4"), "192.0.2.1", now)
            receiver.record(LINES[1].replace("203.0.113.4", "unknown"), "192.0.2.1", now)
            receiver.record(LINES[2], "192.0.2.1", now)
            receiver.record(LINES[2], "192.0.2.1", now + 300)
            receiver.record(LINES[2], "192.0.2.1", now + 301)
            receiver.publish()
            collector.write_alarm_stamps(root, now + 301)
            self.assertTrue(all((root / f"{name}-clean").stat().st_mtime != 1
                                for name in collector.ALARMS))
            receiver = collector.Feed(root, [ipaddress.ip_network("192.0.2.0/24")])
            for line in LINES[:4]:
                receiver.record(line, "192.0.2.1", now + 302)
            receiver.publish()
            collector.write_alarm_stamps(root, now + 302)
            self.assertTrue(all((root / f"{name}-clean").stat().st_mtime == 1
                                for name in collector.ALARMS))
            collector.write_alarm_stamps(root, now + 302 + 1200)
            self.assertTrue(all((root / f"{name}-clean").stat().st_mtime != 1
                                for name in collector.ALARMS))

    def test_loopback_receiver_filters_sender_and_counts_without_logging_blocks(self):
        with (tempfile.TemporaryDirectory() as tmp,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as listener,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as allowed,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as other):
            root = Path(tmp)
            listener.bind(("127.0.0.1", 0))
            allowed.bind(("127.0.0.1", 0))
            # Linux routes all of 127/8 to loopback. macOS only has 127.0.0.1
            # configured by default, so the CI/flake test exercises the extra peer.
            if sys.platform == "linux":
                other.bind(("127.0.0.2", 0))
            command = [sys.executable, str(SCRIPT), "--sender", "127.0.0.1",
                       "--lan", "192.0.2.0/24"]
            with subprocess.Popen(command, stdin=listener, stderr=subprocess.PIPE,
                                  env={**os.environ, "STATE_DIRECTORY": tmp}) as process:
                try:
                    address = listener.getsockname()
                    if sys.platform == "linux":
                        other.sendto(b"synthetic forged line", address)
                    for line in (LINES[1], LINES[5], LINES[6]):
                        allowed.sendto(line.encode(), address)
                    stats_path = root / "stats.json"
                    deadline = time.monotonic() + 10
                    while time.monotonic() < deadline and process.poll() is None:
                        if stats_path.exists():
                            stats = json.loads(stats_path.read_text())
                            if stats["lines"] >= 3:
                                break
                        time.sleep(0.025)
                    else:
                        self.fail("receiver did not publish three lines")
                    self.assertEqual(stats["lines"], 3)
                    self.assertEqual(stats["sender"], "127.0.0.1")
                    self.assertEqual(stats["counts"]["unknown"], 1)
                    self.assertEqual(stats["counts"]["firewall-block"], 1)
                    events = [json.loads(line) for line in (root / "events.jsonl").read_text().splitlines()]
                    self.assertEqual([e["class"] for e in events], ["admin-login", "unknown"])
                    self.assertEqual(events[1]["raw"], LINES[6])
                finally:
                    if process.poll() is None:
                        process.terminate()
                    _, stderr = process.communicate(timeout=5)
                    self.assertEqual(stderr, b"")


if __name__ == "__main__":
    unittest.main(verbosity=2)

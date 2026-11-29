"""Exercise the collector with synthetic events and an inherited UDP socket."""
import importlib.util
import ipaddress
import json
import os
from pathlib import Path
import signal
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


def verdicts(root, now):
    collector.evaluate(root, now)
    return {name: value["verdict"] for name, value in
            json.loads((root / "evidence.json").read_text())["checks"].items()}


def wait_for_stats(root, process, predicate):
    stats_path = root / "stats.json"
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline and process.poll() is None:
        if stats_path.exists():
            stats = json.loads(stats_path.read_text())
            if predicate(stats):
                return stats
        time.sleep(0.025)
    raise AssertionError("receiver did not publish expected stats")


class UniFiSyslogTests(unittest.TestCase):
    def test_parser(self):
        events = [collector.parse(line) for line in LINES]
        self.assertEqual([e["class"] if e else None for e in events], [
            "ips-alert", "admin-login", "admin-login", "config-change", "client-new",
            "firewall-block", None, "unknown", "ips-alert", "admin-login",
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
        self.assertEqual(events[7]["raw"], LINES[7])
        self.assertEqual(collector.parse("<134>" + LINES[7])["raw"], "<134>" + LINES[7])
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

    def test_largest_well_formed_datagram_is_one_bounded_jsonl_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            feed = collector.Feed(root, [])
            prefix = LINES[0] + " multiline=\r\n"
            raw = prefix + "\x01" * (collector.MAX_DATAGRAM - len(prefix.encode()))
            feed.record(raw, "192.0.2.1", 2_000_000_000)
            data = (root / "events.jsonl").read_bytes()
            self.assertLessEqual(len(data), collector.MAX_RECORD_BYTES)
            self.assertEqual(data.count(b"\n"), 1)
            self.assertEqual(json.loads(data)["class"], "ips-alert")

    def test_rejected_datagrams_cannot_refresh_valid_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            feed = collector.Feed(Path(tmp), [])
            now = 2_000_000_000
            feed.record(LINES[7], "192.0.2.1", now)
            for raw in ("", " ", LINES[6], "<134>garbage", "CEF:0|broken", "\udcff",
                        "<134>Nov 29 12:00:00 gateway.example CEF:broken",
                        "<192>Nov 29 12:00:00 gateway.example ordinary event",
                        "<134>Foo 99 99:99:99 gateway.example ordinary event",
                        "<134>1 garbage gateway.example app - - - ordinary event"):
                feed.record(raw, "192.0.2.1", now + 30)
            self.assertEqual(feed.stats["lines"], 1)
            self.assertEqual(feed.stats["last_received"], now)
            self.assertEqual(feed.stats["rejected"], 10)

    def test_duplicate_security_fields_raise_conservative_alarms(self):
        with tempfile.TemporaryDirectory() as tmp:
            feed = collector.Feed(Path(tmp), [ipaddress.ip_network("192.0.2.0/24")])
            now = 2_000_000_000
            feed.record(LINES[1] + " src=192.0.2.4 outcome=success outcome=failed", "192.0.2.1", now)
            feed.record(LINES[0].replace("|4|", "|1|") + " severity=9 severity=1", "192.0.2.1", now)
            self.assertIn("admin-non-lan", feed.stats["last_alarm"])
            self.assertIn("ips", feed.stats["last_alarm"])
            self.assertEqual(feed.stats["ambiguous"], 2)

    def test_missing_collector_evidence_does_not_create_clean_stamps(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.assertEqual(set(verdicts(root, 2_000_000_000).values()), {"galben"})
            self.assertEqual(list(root.glob("*-clean")), [])

    def test_stale_collector_heartbeat_or_receipt_cannot_recover_alarms(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            feed = collector.Feed(root, [])
            now = 2_000_000_000
            feed.record(LINES[3], "192.0.2.1", now)
            feed.publish(now)
            self.assertEqual(verdicts(root, now)["unifi-config-change"], "picat")
            self.assertEqual(verdicts(root, now + collector.ALARM_HOLD)["unifi-config-change"], "NECITIT")
            now += collector.FEED_AGE
            feed.publish(now)
            self.assertEqual(verdicts(root, now)["unifi-feed"], "galben")
            self.assertEqual(verdicts(root, now)["unifi-config-change"], "NECITIT")
            feed.record(LINES[7], "192.0.2.1", now)
            feed.publish(now)
            self.assertEqual(verdicts(root, now)["unifi-config-change"], "verde")
            (root / "stats.json").unlink()
            self.assertEqual(verdicts(root, now)["unifi-config-change"], "galben")

    def test_legacy_receipt_cannot_be_refreshed_by_a_new_heartbeat(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            now = 2_000_000_000
            (root / "stats.json").write_text(json.dumps({
                "lines": 1, "counts": {"unknown": 1}, "last_received": now,
                "last_alarm": {"config-change": now}, "failed_admin": [],
            }))
            feed = collector.Feed(root, [])
            feed.publish(now)
            state = verdicts(root, now)
            self.assertEqual(state["unifi-feed"], "galben")
            self.assertEqual(state["unifi-config-change"], "picat")
            self.assertNotIn("verde", state.values())

    def test_alarm_windows_and_local_source_policy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            receiver = collector.Feed(root, [ipaddress.ip_network("192.0.2.0/24")])
            now = 2_000_000_000
            self.assertEqual(set(verdicts(root, now).values()), {"galben"})
            receiver.record(LINES[0].replace("|4|", "|3|"), "192.0.2.1", now)
            receiver.record(LINES[1].replace("203.0.113.4", "192.0.2.4"), "192.0.2.1", now)
            receiver.record(LINES[1].replace("203.0.113.4", "unknown"), "192.0.2.1", now)
            receiver.record(LINES[2], "192.0.2.1", now)
            receiver.record(LINES[2], "192.0.2.1", now + 300)
            receiver.record(LINES[2], "192.0.2.1", now + 301)
            receiver.publish(now + 301)
            self.assertEqual(set(verdicts(root, now + 301).values()), {"verde"})
            receiver = collector.Feed(root, [ipaddress.ip_network("192.0.2.0/24")])
            for line in LINES[:4]:
                receiver.record(line, "192.0.2.1", now + 302)
            receiver.publish(now + 302)
            self.assertEqual(verdicts(root, now + 302), {
                "unifi-feed": "verde",
                **{f"unifi-{name}": "picat" for name in collector.ALARMS},
            })
            first = receiver.stats["last_alarm_id"]["config-change"]
            receiver.record(LINES[3], "192.0.2.1", now + 302)
            self.assertNotEqual(receiver.stats["last_alarm_id"]["config-change"], first)
            receiver.publish(now + 302 + collector.ALARM_HOLD)
            self.assertEqual(set(verdicts(root, now + 302 + collector.ALARM_HOLD).values()), {"verde"})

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
                        other.sendto(LINES[3].encode(), address)
                    for line in ("", LINES[6], "<134>bare prefix", LINES[1], LINES[5], LINES[7]):
                        allowed.sendto(line.encode(), address)
                    stats = wait_for_stats(root, process, lambda stats: stats["lines"] >= 3)
                    self.assertEqual(stats["lines"], 3)
                    self.assertEqual(stats["rejected"], 3)
                    self.assertEqual(stats["sender"], "127.0.0.1")
                    self.assertEqual(stats["counts"]["unknown"], 1)
                    self.assertEqual(stats["counts"]["firewall-block"], 1)
                    events = [json.loads(line) for line in (root / "events.jsonl").read_text().splitlines()]
                    self.assertEqual([e["class"] for e in events], ["admin-login", "unknown"])
                    self.assertEqual(events[1]["raw"], LINES[7])
                finally:
                    if process.poll() is None:
                        process.terminate()
                    _, stderr = process.communicate(timeout=5)
                    self.assertEqual(stderr, b"")

    @unittest.skipUnless(sys.platform == "linux", "SO_RXQ_OVFL is Linux-specific")
    def test_kernel_receive_queue_drops_block_recovery_without_refreshing_receipt(self):
        with (tempfile.TemporaryDirectory() as tmp,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as listener,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender):
            root = Path(tmp)
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            listener.bind(("127.0.0.1", 0))
            target = listener.getsockname()
            command = [sys.executable, str(SCRIPT), "--sender", "127.0.0.1", "--lan", "192.0.2.0/24"]
            with subprocess.Popen(command, stdin=listener, stderr=subprocess.PIPE,
                                  env={**os.environ, "STATE_DIRECTORY": tmp}) as process:
                try:
                    sender.sendto(LINES[7].encode(), target)
                    before = wait_for_stats(root, process, lambda value: value["lines"] == 1)
                    process.send_signal(signal.SIGSTOP)
                    os.waitpid(process.pid, os.WUNTRACED)
                    for _ in range(128):
                        sender.sendto(b"", target)
                    process.send_signal(signal.SIGCONT)
                    # The kernel attaches the counter to a later datagram.
                    for _ in range(30):
                        sender.sendto(b"", target)
                        time.sleep(0.025)
                    after = wait_for_stats(root, process, lambda value: value.get("rx_drops", 0) > 0)
                    self.assertEqual(after["lines"], 1)
                    self.assertEqual(after["last_received"], before["last_received"])
                    checks = verdicts(root, time.time())
                    self.assertEqual(checks["unifi-feed"], "picat")
                    self.assertEqual(checks["unifi-config-change"], "NECITIT")
                    self.assertEqual(json.loads((root / "evidence.json").read_text())["checks"]["unifi-feed"]["motiv"],
                                     "receive-drops")
                finally:
                    if process.poll() is None:
                        process.send_signal(signal.SIGCONT)
                        process.terminate()
                    _, stderr = process.communicate(timeout=5)
                    self.assertEqual(stderr, b"")


if __name__ == "__main__":
    unittest.main(verbosity=2)

"""Exercise the collector with synthetic events and an inherited UDP socket."""
import importlib.util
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
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = Path(os.environ.get("UNIFI_SYSLOG_SCRIPT", ROOT / "hosts/rpi5-full/unifi-syslog.py"))
FIXTURES = Path(os.environ.get("UNIFI_SYSLOG_FIXTURES", ROOT / "tests/fixtures/unifi-syslog.txt"))
spec = importlib.util.spec_from_file_location("unifi_syslog", SCRIPT)
collector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(collector)
LINES = FIXTURES.read_text().splitlines()


def udp_row(root, inode, drops):
    (root / "udp").write_text(
        "  sl  local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid timeout inode ref pointer drops\n"
        f"   0: 2501A8C0:158A 00000000:0000 07 00000000:00000000 00:00000000 00000000 0 0 {inode} 2 0 {drops}\n"
    )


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
        self.assertIsNone(collector.parse(LINES[6]))
        events = [collector.parse(line) for line in LINES]
        for index, (raw, event) in enumerate(zip(LINES, events)):
            if index == 6:
                continue
            self.assertEqual(event["class"], "unknown")
            self.assertEqual(event["raw"], raw)
        self.assertEqual(events[0]["syslog"]["host"], "gateway.example")
        self.assertEqual(events[1]["syslog"]["format"], "rfc5424")
        self.assertEqual(events[1]["syslog"]["app"], "unifi")
        self.assertEqual(events[8]["syslog"]["format"], "rfc3164")
        self.assertEqual(events[8]["syslog"]["app"], "ips")
        self.assertEqual(collector.parse("<134>" + LINES[7])["raw"], "<134>" + LINES[7])

    def test_rfc3164_without_priority_requires_unifi_cef(self):
        for raw, timestamp in ((LINES[10], "Dec  1 19:02:32"), (LINES[11], "Dec 12 19:04:15"),
                               (LINES[12], "Dec 01 19:02:32")):
            with self.subTest(timestamp=timestamp):
                self.assertEqual(collector.parse(raw), {
                    "class": "unknown", "raw": raw,
                    "syslog": {"format": "rfc3164", "timestamp": timestamp, "host": "unifi-example-gw1"},
                })

        cef = LINES[10][LINES[10].index("CEF:"):]
        for raw in ("Dec  1 19:02:32 gw-example-01 sshd[1]: hello",
                    "Dec  1 19:02:32 gw-example-01 " + cef.replace("|Ubiquiti|", "|Example Vendor|", 1),
                    "Feb 30 19:02:32 gw-example-01 " + cef,
                    "Dec  1 19:02:32 gw-example-01 CEF:0|Ubiquiti|UniFi Network|"):
            with self.subTest(raw=raw):
                self.assertIsNone(collector.parse(raw))

    def test_rfc3164_without_priority_rejects_nonconforming_headers(self):
        cef = LINES[10][LINES[10].index("CEF:"):]
        for header in ("Dec  1 1:002:03 h", "Dec 00 19:02:32 h",
                       "Dec 1 19:02:32 h", "Dec 001 19:02:32 h",
                       "Dec  1 19:02:32 h\x1b", "\ufeffDec  1 19:02:32 h",
                       "Dec 32 19:02:32 h", "Dec  1 24:00:00 h"):
            with self.subTest(header=header):
                raw = f"{header} {cef}"
                self.assertEqual(collector.syslog(raw), ({}, raw.removeprefix("\ufeff")))
                self.assertIsNone(collector.parse(raw))

    def test_rfc5424_accepts_omitted_message(self):
        header = "<134>1 2026-01-01T00:00:00Z gateway.example unifi - - "
        for data in ("-", "[fixture@32473]",
                     r'[fixture@32473 note="é \] \" \\ \q"][other@32473 empty=""]'):
            with self.subTest(data=data):
                raw = header + data
                event = collector.parse(raw)
                self.assertIsNotNone(event)
                self.assertEqual(event["raw"], raw)
                self.assertEqual(event["syslog"], {
                    "priority": 134, "format": "rfc5424", "timestamp": "2026-01-01T00:00:00Z",
                    "host": "gateway.example", "app": "unifi",
                })

    def test_rfc5424_rejects_malformed_structured_data(self):
        header = "<134>1 - gateway.example unifi - - "
        for data in ("[bogus data]", "[]", '[fixture@32473 note=bare]',
                     '[fixture@32473 note="unescaped ] bracket"]', '[fixture@32473 note="missing quote]',
                     '[fixture@32473][fixture@32473]', '[é@32473]', '[' + 'x' * 33 + ']'):
            for message in ("", " ordinary event"):
                with self.subTest(data=data, message=message):
                    self.assertIsNone(collector.parse(header + data + message))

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
            feed = collector.Feed(root)
            prefix = LINES[0] + " multiline=\r\n"
            raw = prefix + "\x01" * (collector.MAX_DATAGRAM - len(prefix.encode()))
            feed.record(raw, "192.0.2.1", 2_000_000_000)
            data = (root / "events.jsonl").read_bytes()
            self.assertLessEqual(len(data), collector.MAX_RECORD_BYTES)
            self.assertEqual(data.count(b"\n"), 1)
            self.assertEqual(json.loads(data)["raw"], raw)

    def test_rejected_datagrams_cannot_refresh_valid_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            feed = collector.Feed(Path(tmp))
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

    def test_duplicate_fields_are_counted_and_preserved(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            feed = collector.Feed(root)
            raw = LINES[1] + " SRC=192.0.2.4 src=192.0.2.5 anotherKey=one anotherKey=two"
            feed.record(raw, "192.0.2.1", 2_000_000_000)
            self.assertEqual(feed.stats["ambiguous"], 1)
            self.assertEqual(feed.stats["counts"], {"unknown": 1})
            event = json.loads((root / "events.jsonl").read_text())
            self.assertEqual(event["duplicate_fields"], {"src": 2, "anotherkey": 1})
            self.assertEqual(event["raw"], raw)

    def test_restart_preserves_receiver_counters_and_discards_old_alarm_stats(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stats = root / "stats.json"
            previous = {"lines": 2, "counts": {"unknown": 1, "admin-login": 1},
                        "rejected": 3, "ambiguous": 1, "last_received": 2_000_000_000,
                        "sender": "192.0.2.1", "last_alarm": {"ips": 2_000_000_000}}
            stats.write_text(json.dumps(previous))
            feed = collector.Feed(root)
            self.assertNotIn("last_received", feed.stats)
            self.assertEqual(feed.stats, {
                "lines": 2, "counts": {"unknown": 1}, "rejected": 3, "ambiguous": 1, "rate_limited": 0,
            })
            stats.write_text(json.dumps({**previous, "published_at": 2_000_000_001, "rate_limited": 5}))
            stats_after_restart = collector.Feed(root).stats
            self.assertEqual(stats_after_restart["last_received"], previous["last_received"])
            self.assertEqual(stats_after_restart["rate_limited"], 5)

    def test_drop_samples_follow_the_socket_counter_and_inode(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            feed = collector.Feed(root)
            drops = root / "drops.json"
            with patch.object(collector, "UDP_TABLE", root / "udp"):
                collector.sample_drops(root)
                self.assertFalse(drops.exists())
                feed.stats["socket_inode"] = 1234
                feed.publish()
                udp_row(root, 1234, 31)
                for sampled_at in (2_000_000_000, 2_000_000_060):
                    with patch.object(collector.time, "time", return_value=sampled_at):
                        collector.sample_drops(root)
                    self.assertEqual(json.loads(drops.read_text()), {
                        "rx_socket": 1234, "rx_drops": 31, "sampled_at": sampled_at,
                    })
                udp_row(root, 4567, 31)
                with patch.object(collector.time, "time", return_value=2_000_000_120):
                    collector.sample_drops(root)
                self.assertEqual(json.loads(drops.read_text()), {
                    "rx_socket": 1234, "rx_drops": None, "sampled_at": 2_000_000_120,
                })
                feed.stats["socket_inode"] = 4567
                feed.publish()
                udp_row(root, 4567, 0)
                with patch.object(collector.time, "time", return_value=2_000_000_180):
                    collector.sample_drops(root)
                self.assertEqual(json.loads(drops.read_text()), {
                    "rx_socket": 4567, "rx_drops": 0, "sampled_at": 2_000_000_180,
                })

    def test_receiver_counts_and_skips_datagrams_over_per_second_cap(self):
        with (tempfile.TemporaryDirectory() as tmp,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock,
              patch.object(collector.signal, "signal") as register_stop,
              patch.object(collector, "MAX_DATAGRAMS_PER_SECOND", 2)):
            root = Path(tmp)
            sender = "192.0.2.1"
            packets = iter((
                (10.1, LINES[3], "192.0.2.2"),
                (10.2, LINES[7], sender),
                (10.3, LINES[1], sender),
                (10.4, LINES[5], sender),
                (10.5, LINES[6], sender),
                (11.1, LINES[0], sender),
            ))
            now = 10.0

            def recvmsg(_size):
                nonlocal now
                packet = next(packets, None)
                if packet is None:
                    register_stop.call_args.args[1](signal.SIGTERM, None)
                    raise TimeoutError
                now, raw, peer = packet
                return raw.encode(), [], 0, (peer, 12345)

            listener = Mock(wraps=sock)
            listener.recvmsg.side_effect = recvmsg
            with (patch.object(collector.time, "monotonic", side_effect=lambda: now),
                  patch.object(collector, "parse", wraps=collector.parse) as parse):
                collector.receive(listener, collector.Feed(root), sender)
            self.assertEqual([call.args[0] for call in parse.call_args_list], [LINES[7], LINES[1], LINES[0]])
            stats = json.loads((root / "stats.json").read_text())
            self.assertEqual(stats["rate_limited"], 2)
            self.assertEqual(stats["lines"], 3)
            self.assertEqual(stats["rejected"], 0)
            events = [json.loads(line) for line in (root / "events.jsonl").read_text().splitlines()]
            self.assertEqual([event["raw"] for event in events], [LINES[7], LINES[1], LINES[0]])

    def test_loopback_receiver_keeps_valid_lines_private_and_counts_rejections(self):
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
            command = [sys.executable, str(SCRIPT), "--sender", "127.0.0.1"]
            with subprocess.Popen(command, stdin=listener, stderr=subprocess.PIPE,
                                  env={**os.environ, "STATE_DIRECTORY": tmp}, umask=0o077) as process:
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
                    self.assertEqual(stats["counts"]["unknown"], 3)
                    events = [json.loads(line) for line in (root / "events.jsonl").read_text().splitlines()]
                    self.assertEqual([e["raw"] for e in events], [LINES[1], LINES[5], LINES[7]])
                    for file in (root / "events.jsonl", root / "stats.json"):
                        self.assertEqual(file.stat().st_mode & 0o777, 0o600)

                    allowed.sendto((LINES[10] + "\n").encode(), address)
                    wait_for_stats(root, process, lambda stats: stats["lines"] == 4)
                    event = json.loads((root / "events.jsonl").read_text().splitlines()[-1])
                    self.assertEqual(event["raw"], LINES[10])
                    self.assertEqual(event["syslog"]["format"], "rfc3164")
                finally:
                    if process.poll() is None:
                        process.terminate()
                    _, stderr = process.communicate(timeout=5)
                    self.assertEqual(stderr, b"")

    @unittest.skipUnless(sys.platform == "linux", "/proc/net/udp is Linux-specific")
    def test_kernel_overflow_is_sampled_without_a_later_datagram(self):
        with (tempfile.TemporaryDirectory() as tmp,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as listener,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender):
            root = Path(tmp)
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            listener.bind(("127.0.0.1", 0))
            target = listener.getsockname()
            command = [sys.executable, str(SCRIPT), "--sender", "127.0.0.1"]
            with subprocess.Popen(command, stdin=listener, stderr=subprocess.PIPE,
                                  env={**os.environ, "STATE_DIRECTORY": tmp}, umask=0o077) as process:
                try:
                    sender.sendto(LINES[7].encode(), target)
                    before = wait_for_stats(root, process, lambda value: value["lines"] == 1)
                    process.send_signal(signal.SIGSTOP)
                    os.waitpid(process.pid, os.WUNTRACED)
                    for _ in range(128):
                        sender.sendto(b"", target)
                    process.send_signal(signal.SIGCONT)
                    after = wait_for_stats(root, process, lambda value: value["rejected"] > 0)
                    self.assertEqual(after["lines"], 1)
                    self.assertEqual(after["last_received"], before["last_received"])
                    subprocess.run([sys.executable, str(SCRIPT), "--sample-drops"],
                                   env={**os.environ, "STATE_DIRECTORY": tmp}, umask=0o077, check=True)
                    drop_file = root / "drops.json"
                    drops = json.loads(drop_file.read_text())
                    self.assertGreater(drops["rx_drops"], 0)
                    self.assertEqual(drops["rx_socket"], before["socket_inode"])
                    self.assertEqual(drop_file.stat().st_mode & 0o777, 0o600)
                finally:
                    if process.poll() is None:
                        process.send_signal(signal.SIGCONT)
                        process.terminate()
                    _, stderr = process.communicate(timeout=5)
                    self.assertEqual(stderr, b"")


if __name__ == "__main__":
    unittest.main(verbosity=2)

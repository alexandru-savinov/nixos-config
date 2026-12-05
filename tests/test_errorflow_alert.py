"""Local forced-command and delivery fixtures with synthetic IDs."""

import contextlib
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Event
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch


SOURCE = Path(__file__).resolve().parents[1] / "hosts/sancta-choir/errorflow-alert"
spec = importlib.util.spec_from_file_location("relay", SOURCE / "relay.py")
relay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(relay)


class CommandTest(unittest.TestCase):
    def test_sources_prefixes_probe_and_template(self):
        for source in (
            "owner-correction", "peer", "agent", "ci", "alert", "deadline",
            "deadman", "tool", "recheck", "legacy",
        ):
            for prefix in ("I", "C"):
                id_ = f"{prefix}-Fixture-42"
                key = f"item:{id_.lower()}"
                request = relay.validate(f"{id_} {source} {key}".encode())
                self.assertEqual(
                    request.message(),
                    f"errorflow URGENT {id_} ({source}, {key}). "
                    f"Details on the Mac in errorflow/out/URGENT-{id_}.md.",
                )
        self.assertEqual(relay.validate(relay.PROBE).key, "relay:probe")
        id_ = b"C-" + 40 * b"x"
        longest = id_ + b" owner-correction item:" + id_.lower()
        self.assertEqual(len(longest), 107)
        relay.validate(longest)
        for size, reason in ((140, "invalid-command"), (141, "command-too-long")):
            with self.assertRaisesRegex(relay.Rejected, reason):
                relay.validate(longest.ljust(size, b"x"))

    def test_rejections_and_fixed_response(self):
        valid = b"I-Fixture agent item:i-fixture"
        for raw in (
            None, b"", b" ", valid + b" extra", b"I- agent item:i-",
            b"I-Fixture  item:i-fixture", b"I-Fixture agent ",
            b"I-Fixture agent item:i-other", b"I-Fixture agent item:I-fixture",
            b"I-Fixture agent example.test", b"I-Fixture agent relay:probe",
            b"I-relay-probe agent relay:probe", b"i-relay-probe tool relay:probe",
            b"I-Fixture invented item:i-fixture", b"I-Fixture  agent item:i-fixture",
            valid + b"\r", valid + b"\n", valid + b"\x00",
            valid.replace(b" ", b"\t"), valid.replace(b"I-F", b"I-\xff"),
            valid.replace(b"I-F", b"I-\xc3\x89"), valid + b";$(echo fixture)",
        ):
            with self.subTest(raw=raw):
                with self.assertRaises(relay.Rejected):
                    relay.validate(raw)
                reply = io.StringIO()
                with (
                    patch.object(relay.os, "environb", {} if raw is None else {b"SSH_ORIGINAL_COMMAND": raw}),
                    patch.object(relay.sys, "argv", ["errorflow-alert-submit"]),
                    patch.object(relay, "submit_log") as log,
                    contextlib.redirect_stdout(reply),
                ):
                    self.assertEqual(relay.submit(), 2)
                self.assertEqual(reply.getvalue(), "errorflow alert rejected\n")
                log.assert_called_once()

    def test_gate_exact_argv_closed_stdin_and_clean_environment(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            fixture = directory / "fixture.c"
            fixture.write_text("""
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
extern char **environ;
int main(int argc, char **argv) {
    return (argc == 1 && fcntl(0, F_GETFD) == -1 && environ[0] && !environ[1]
            && strcmp(environ[0], "SSH_ORIGINAL_COMMAND=I-Fixture agent item:i-fixture") == 0)
        ? 42 : 1;
}
""")
            submitter = str(directory / "errorflow-alert-submit")
            gate = str(directory / "gate")
            subprocess.run(["cc", str(fixture), "-o", submitter], check=True)
            subprocess.run([
                "cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-D_GNU_SOURCE",
                "-D_DARWIN_C_SOURCE", f'-DSUBMIT="{submitter}"',
                str(SOURCE / "gate.c"), "-o", gate,
            ], check=True)
            env = {"SSH_ORIGINAL_COMMAND": "I-Fixture agent item:i-fixture", "UNRELATED": "fixture"}
            for args in (
                [], ["-c"], ["-x", submitter], ["-c", "errorflow-alert-submit"],
                ["-c", "/bin/sh"], ["-c", submitter + " "], ["-c", submitter, "extra"],
            ):
                result = subprocess.run([gate, *args], env=env, capture_output=True)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stderr, b"errorflow alert rejected\n")
            result = subprocess.run([gate, "-c", submitter], env=env, capture_output=True)
            self.assertEqual(result.returncode, 42)


class LedgerTest(unittest.TestCase):
    def setUp(self):
        storage = tempfile.TemporaryDirectory()
        self.addCleanup(storage.cleanup)
        self.directory = Path(storage.name)
        self.ledger = relay.Ledger(self.directory)
        self.now = 10 * relay.DAY
        self.messages = []
        self.confirm = True

    def send(self, message):
        self.messages.append(message)
        return self.confirm

    def item(self, sequence):
        return relay.validate(f"I-Fixture-{sequence} agent item:i-fixture-{sequence}".encode())

    def deliver(self, sequence=None, when=None):
        request = self.item(sequence) if sequence is not None else None
        with self.ledger.open() as db:
            return relay.deliver(db, request, self.send, self.now if when is None else when)

    def test_hourly_quota_replay_and_periodic_summary(self):
        for index in range(5):
            self.assertEqual(self.deliver(index), 0)
        self.assertEqual(self.deliver(5), 3)
        self.ledger = relay.Ledger(self.directory)
        self.assertEqual(self.deliver(5), 3)
        self.assertEqual(self.deliver(6), 3)
        self.assertEqual(self.deliver(0), 0)
        self.assertEqual(self.deliver(), 0)
        self.assertEqual(len(self.messages), 5)
        self.assertEqual(self.deliver(when=self.now + relay.HOUR), 0)
        self.assertEqual(self.messages[-1], "errorflow URGENT: 2 more items rate-limited")
        for index in range(7, 11):
            self.assertEqual(self.deliver(index, self.now + relay.HOUR), 0)
        self.assertEqual(self.deliver(11, self.now + relay.HOUR), 3)
        self.assertEqual(self.deliver(when=self.now + 2 * relay.HOUR), 0)
        self.assertEqual(len(self.messages), 10)
        self.assertEqual(self.deliver(when=self.now + relay.DAY + relay.HOUR), 0)
        self.assertEqual(self.messages[-1], "errorflow URGENT: 1 more items rate-limited")

    def test_daily_quota_and_summary_precedence(self):
        for index in range(20):
            self.assertEqual(self.deliver(index, self.now + index // 5 * relay.HOUR), 0)
        self.assertEqual(self.deliver(20, self.now + 4 * relay.HOUR), 3)
        self.assertEqual(self.deliver(21, self.now + relay.DAY), 75)
        self.assertEqual(self.messages[-1], "errorflow URGENT: 1 more items rate-limited")
        self.assertEqual(self.deliver(21, self.now + relay.DAY), 0)

    def test_overflow_failed_send_retries_on_later_tick(self):
        for index in range(5):
            self.assertEqual(self.deliver(index), relay.OK)
        self.assertEqual(self.deliver(5), relay.LIMITED)

        first_attempt = self.now + relay.HOUR
        self.confirm = False
        self.assertEqual(self.deliver(when=first_attempt), relay.UNCONFIRMED)
        self.assertEqual(self.messages[-1], "errorflow URGENT: 1 more items rate-limited")

        self.confirm = True
        for index in range(6, 10):
            self.assertEqual(self.deliver(index, first_attempt), relay.OK)
        self.assertEqual(self.deliver(10, first_attempt), relay.LIMITED)
        self.assertEqual(self.deliver(5, first_attempt), relay.LIMITED)
        self.assertEqual(self.deliver(when=first_attempt + relay.HOUR - 1), relay.OK)
        self.assertEqual(len(self.messages), 10)

        retry = first_attempt + relay.HOUR
        self.ledger = relay.Ledger(self.directory)
        self.assertEqual(self.deliver(when=retry), relay.OK)
        self.assertEqual(self.messages[-1], "errorflow URGENT: 2 more items rate-limited")
        for index in range(11, 15):
            self.assertEqual(self.deliver(index, retry), relay.OK)
        self.assertEqual(self.deliver(15, retry), relay.LIMITED)
        self.assertEqual(self.deliver(when=retry + relay.HOUR), relay.OK)
        self.assertEqual(len(self.messages), 15)
        self.assertEqual(self.deliver(when=retry + relay.DAY), relay.OK)
        self.assertEqual(self.messages[-1], "errorflow URGENT: 1 more items rate-limited")
        self.assertEqual(len(self.messages), 16)

    def test_overflow_spends_both_reservations_and_waits_a_day_after_retry_fails(self):
        with self.ledger.open() as db, db:
            db.execute("UPDATE overflow SET pending = 2")
        self.confirm = False
        self.assertEqual(self.deliver(), relay.UNCONFIRMED)
        retry = self.now + relay.HOUR
        self.assertEqual(self.deliver(when=retry), relay.UNCONFIRMED)
        with self.ledger.open() as db:
            self.assertEqual(db.execute("SELECT reserved_at FROM reservations ORDER BY reserved_at").fetchall(), [
                (self.now,), (retry,),
            ])
            self.assertEqual(db.execute("SELECT pending FROM overflow").fetchone(), (2,))
        self.assertEqual(self.deliver(when=retry + relay.DAY - 1), relay.OK)
        self.assertEqual(len(self.messages), 2)
        self.confirm = True
        self.assertEqual(self.deliver(when=retry + relay.DAY), relay.OK)
        self.assertEqual(len(self.messages), 3)

    def test_overflow_retry_waits_for_daily_quota(self):
        first_attempt = self.now + 4 * relay.HOUR
        with self.ledger.open() as db, db:
            db.execute("UPDATE overflow SET pending = 1")
            db.executemany("INSERT INTO reservations VALUES (?)", [
                (self.now + index // 5 * relay.HOUR,) for index in range(19)
            ])
        self.confirm = False
        self.assertEqual(self.deliver(when=first_attempt), relay.UNCONFIRMED)
        self.confirm = True
        self.assertEqual(self.deliver(when=first_attempt + relay.HOUR), relay.OK)
        self.assertEqual(len(self.messages), 1)
        self.assertEqual(self.deliver(when=self.now + relay.DAY), relay.OK)
        self.assertEqual(len(self.messages), 2)

    def test_v1_ledger_migrates_without_resetting_history_or_cooldown(self):
        self.assertEqual(self.deliver(0), relay.OK)
        with self.ledger.open() as db, db:
            db.execute("ALTER TABLE overflow DROP COLUMN summary_retry")
            db.execute("UPDATE overflow SET pending = 2, last_summary = ?", (self.now,))
            db.execute("PRAGMA user_version = 1")
        self.ledger = relay.Ledger(self.directory)
        self.assertEqual(self.deliver(0, self.now + relay.HOUR), relay.OK)
        self.assertEqual(self.deliver(when=self.now + relay.HOUR), relay.OK)
        self.assertEqual(len(self.messages), 1)
        with self.ledger.open() as db:
            self.assertEqual(db.execute("PRAGMA user_version").fetchone(), (2,))
            self.assertEqual(db.execute("SELECT pending, last_summary FROM overflow").fetchone(), (2, self.now))
            self.assertEqual(db.execute("SELECT reserved_at FROM reservations").fetchall(), [(self.now,)])
        self.assertEqual(self.deliver(when=self.now + relay.DAY), relay.OK)
        self.assertEqual(self.messages[-1], "errorflow URGENT: 2 more items rate-limited")

    def test_overflow_interruption_preserves_pending_and_reservation(self):
        for index in range(5):
            self.assertEqual(self.deliver(index), relay.OK)
        self.assertEqual(self.deliver(5), relay.LIMITED)

        first_attempt = self.now + relay.HOUR
        result = subprocess.run([
            sys.executable, "-B", "-c", """
import os
from pathlib import Path
import runpy
import sys

relay = runpy.run_path(sys.argv[1])
with relay["Ledger"](Path(sys.argv[2])).open() as db:
    relay["deliver"](db, None, lambda _: os._exit(42), int(sys.argv[3]))
""", str(SOURCE / "relay.py"), str(self.directory), str(first_attempt),
        ], capture_output=True, text=True)
        self.assertEqual(result.returncode, 42, result.stderr)
        with self.ledger.open() as db:
            self.assertEqual(db.execute("SELECT pending, last_summary FROM overflow").fetchone(), (1, first_attempt))
            self.assertEqual(db.execute("SELECT max(reserved_at) FROM reservations").fetchone(), (first_attempt,))
        self.assertEqual(self.deliver(when=first_attempt + relay.HOUR - 1), relay.OK)
        self.assertEqual(len(self.messages), 5)
        self.assertEqual(self.deliver(when=first_attempt + relay.HOUR), relay.OK)
        self.assertEqual(self.messages[5:], ["errorflow URGENT: 1 more items rate-limited"])

    def test_probe_and_alert_wait_for_overflow_to_release_ledger(self):
        with self.ledger.open() as db, db:
            db.execute("UPDATE overflow SET pending = 2")

        sending = Event()
        release = Event()

        def send_summary(message):
            sending.set()
            self.assertTrue(release.wait(timeout=5))
            return self.send(message)

        probe = relay.validate(relay.PROBE)
        alert = self.item(0)
        with ThreadPoolExecutor(max_workers=3) as pool:
            overflow = pool.submit(relay.operate, relay.Ledger(self.directory), send_summary)
            try:
                self.assertTrue(sending.wait(timeout=2))
                requests = [
                    pool.submit(relay.operate, relay.Ledger(self.directory), self.send, request)
                    for request in (probe, alert)
                ]
                for result in requests:
                    with self.assertRaises(TimeoutError):
                        result.result(timeout=0.05)
            finally:
                release.set()
            self.assertEqual(overflow.result(timeout=2), relay.OK)
            for result in requests:
                self.assertEqual(result.result(timeout=2), relay.OK)

        self.assertEqual(self.messages, ["errorflow URGENT: 2 more items rate-limited", alert.message()])

    def test_alert_returns_75_when_ledger_lock_wait_expires(self):
        request = self.item(0)
        with self.ledger.open() as db, patch.object(relay, "log") as log:
            started = time.monotonic()
            self.assertEqual(relay.operate(relay.Ledger(self.directory), self.send, request), 75)
            elapsed = time.monotonic() - started
            log.assert_called_once_with("reason=ledger-busy")
            self.assertEqual(db.execute("SELECT count(*) FROM reservations").fetchone(), (0,))
        self.assertGreaterEqual(elapsed, 3)
        self.assertLess(elapsed, 5)
        self.assertEqual(self.messages, [])

    def test_two_attempts_including_unknown_reservation(self):
        request = self.item(0)
        with self.ledger.open() as db:
            self.assertEqual(relay.reserve(db, request, self.now)[0], 4)
        self.ledger = relay.Ledger(self.directory)
        self.confirm = False
        self.assertEqual(self.deliver(0), 4)
        self.assertEqual(self.deliver(0), 4)
        self.assertEqual(len(self.messages), 1)
        with self.ledger.open() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM reservations").fetchone(), (2,))
        self.confirm = True
        for index in (1, 2, 3):
            self.assertEqual(self.deliver(index), 0)
        self.assertEqual(self.deliver(4), 3)

    def test_probe_is_readiness_only_and_missing_ledger_fails_closed(self):
        probe = relay.validate(relay.PROBE)
        self.assertEqual(relay.operate(self.ledger, self.send, probe), 0)
        self.assertTrue(self.ledger.initialized.is_file())
        with self.ledger.open() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM reservations").fetchone(), (0,))
        self.assertEqual(self.messages, [])
        self.ledger.path.unlink()
        self.assertEqual(relay.operate(self.ledger, self.send, probe), 75)
        self.assertFalse(self.ledger.path.exists())

    def test_unavailable_credential_defers_probe_alert_and_overflow(self):
        probe = relay.validate(relay.PROBE)
        with self.ledger.open() as db, db:
            db.execute("UPDATE overflow SET pending = 2")
        for request in (probe, self.item(0), None):
            self.assertEqual(relay.operate(self.ledger, None, request), relay.TEMPORARY)
        with self.ledger.open() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM reservations").fetchone(), (0,))
            self.assertEqual(db.execute("SELECT count(*) FROM items").fetchone(), (0,))
            self.assertEqual(db.execute("SELECT pending FROM overflow").fetchone(), (2,))

    def test_startup_initializes_without_credentials_and_reports_missing_ledger(self):
        with (
            patch.dict(relay.os.environ, {"STATE_DIRECTORY": str(self.directory)}, clear=True),
            patch.object(relay.sys, "argv", ["errorflow-alert-send", "--init-ledger"]),
            patch.object(relay, "log") as log,
        ):
            self.assertEqual(relay.sender(), relay.OK)
            self.assertTrue(self.ledger.initialized.is_file())
            self.ledger.path.unlink()
            self.assertEqual(relay.sender(), 75)
            log.assert_called_once_with("reason=startup-ledger-unavailable detail=ledger-missing")
            self.assertFalse(self.ledger.path.exists())

    def test_corruption_moves_all_files_aside_and_stays_closed(self):
        self.assertEqual(self.deliver(0), 0)
        self.ledger.path.write_bytes(b"broken fixture")
        sidecars = [Path(str(self.ledger.path) + suffix) for suffix in ("-journal", "-wal", "-shm")]
        for path in sidecars:
            path.write_bytes(b"broken fixture")
        self.assertEqual(relay.operate(self.ledger, self.send, self.item(1)), 75)
        (quarantined,) = self.directory.glob("corrupt-*")
        self.assertEqual(
            {path.name for path in quarantined.iterdir()},
            {path.name for path in [self.ledger.path, *sidecars]},
        )
        self.assertEqual(relay.operate(relay.Ledger(self.directory), self.send, self.item(2)), 75)
        self.assertEqual(len(self.messages), 1)

    def test_dedup_capacity_preserves_existing_outcomes(self):
        with self.ledger.open() as db, db:
            db.executemany(
                "INSERT INTO items VALUES (?, ?, 0, 3)",
                ((self.item(index).id, self.now) for index in range(4096)),
            )
        self.assertEqual(self.deliver(4096), 75)
        self.assertEqual(self.deliver(1), 3)
        self.assertEqual(self.deliver(4096, self.now + relay.DAY), 0)


class TelegramTest(unittest.TestCase):
    def test_fixed_https_policy_and_response_contract(self):
        settings = {}
        options = dict.fromkeys(
            "URL PROXY FOLLOWLOCATION SSL_VERIFYPEER SSL_VERIFYHOST CAINFO NOSIGNAL "
            "HTTP_VERSION CONNECTTIMEOUT_MS TIMEOUT_MS HTTPHEADER POSTFIELDS WRITEFUNCTION "
            "RESPONSE_CODE CURL_HTTP_VERSION_1_1".split()
        )
        stub = SimpleNamespace(**{name: name for name in options}, error=OSError)
        response = [200, b'{"ok": true}']
        stub.Curl = lambda: SimpleNamespace(
            setopt=settings.__setitem__, getinfo=lambda _: response[0],
            perform=lambda: settings["WRITEFUNCTION"](response[1]), close=lambda: None,
        )
        with patch.dict(sys.modules, {"pycurl": stub}):
            send = relay.telegram_sender("fixture", "fixture-chat")
            self.assertTrue(send("fixture message"))
            self.assertEqual(settings["URL"], "https://api.telegram.org/botfixture/sendMessage")
            self.assertEqual(settings["PROXY"], "")
            self.assertEqual(settings["FOLLOWLOCATION"], 0)
            self.assertEqual(settings["SSL_VERIFYPEER"], 1)
            self.assertEqual(settings["SSL_VERIFYHOST"], 2)
            self.assertEqual(settings["CONNECTTIMEOUT_MS"], 2000)
            self.assertEqual(settings["TIMEOUT_MS"], 6000)
            self.assertEqual(json.loads(settings["POSTFIELDS"]), {
                "chat_id": "fixture-chat",
                "text": "fixture message",
                "link_preview_options": {"is_disabled": True},
            })
            for code, body in (
                (302, b'{"ok": true}'), (400, b'{"ok": true}'), (200, b'{"ok": false}'),
                (200, b'{"ok": 1}'), (200, b"invalid fixture"),
            ):
                response[:] = [code, body]
                self.assertFalse(send("fixture message"))


if __name__ == "__main__":
    unittest.main()

import copy
from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import call, patch

import sancta_inbox_poll as poller
import sancta_inbox_send as sender

OVERDUE = "20261129T150000Z-deadline"
MISMATCH = "20261129T150000Z-mismatch"
MATCH = "20261129T150000Z-goodhash"
PENDING = "20261129T150000Z-future00"
STORED = "20261129T150000Z-stored00"
BODY = "Fixture: café\n"
BODY_SHA = hashlib.sha256(BODY.encode("utf-8")).hexdigest()
ROWS = [
    {"id": OVERDUE, "state": "overdue", "ack_ok": False},
    {"id": MISMATCH, "state": "overdue", "ack_ok": False},
    {"id": MATCH, "state": "acknowledged", "ack_ok": True},
    {"id": PENDING, "state": "delivered", "ack_ok": False},
    {"id": STORED, "state": "stored", "ack_ok": False},
]


class PollTests(unittest.TestCase):
    def setUp(self):
        self.fixture = tempfile.TemporaryDirectory()
        self.addCleanup(self.fixture.cleanup)
        self.base = Path(self.fixture.name)
        self.state = self.base / "state"
        self.state.mkdir()
        self.ledger = self.base / "inbox.jsonl"
        self.fake = self.base / "incident"
        self.calls = self.base / "calls"
        bash = shutil.which("bash")
        self.fake.write_text(f"""#!{bash}
set -eu
[[ "$1" = add && "$3" = --source && "$4" = tool && "$5" = --host && "$6" = sancta-choir && "$9" = --key ]]
printf '%s\n' "${{10}}" >> "$ERRORFLOW_HOME/calls"
[[ ! -f "$ERRORFLOW_HOME/before-append" ]] || exit 1
printf '{{"key":"%s","source":"tool","host":"sancta-choir"}}\n' "${{10}}" >> "$ERRORFLOW_HOME/inbox.jsonl"
[[ ! -f "$ERRORFLOW_HOME/after-append" ]] || exit 1
""")
        self.fake.chmod(0o700)
        self.cfg = {"sancta_inbox": {"incident": str(self.fake), "errorflow_home": str(self.base)}}

    def run_poll(self, rows=ROWS, state=None):
        state = {} if state is None else state
        with patch.object(poller, "ssh_status", return_value=json.dumps(rows)):
            return poller.lead_events(self.cfg, state, self.state)

    def counts(self):
        return (
            len(self.calls.read_text().splitlines()) if self.calls.exists() else 0,
            len(self.ledger.read_text().splitlines()) if self.ledger.exists() else 0,
            len(list((self.state / "owner-alerts").glob("*.md"))),
        )

    def test_hook_off_negative_then_retry_and_restart(self):
        st = {}
        events = self.run_poll(state=st)
        self.assertEqual(len(events), 2)
        self.assertEqual(self.counts(), (2, 2, 2))
        st["pending"] = [["fixture", event] for event in events]
        self.assertEqual(self.run_poll(state=copy.deepcopy(st)), [])
        poller.mark_emitted(st)
        st["pending"] = []
        self.assertEqual(self.run_poll(state=st), [])
        # If the watcher crashes before saving its pending event, the same
        # durable owner item is discoverable again without a duplicate append.
        self.assertEqual(len(self.run_poll()), 2)
        self.assertEqual(self.counts(), (2, 2, 2))

    def test_acknowledged_and_future(self):
        self.assertEqual(self.run_poll(ROWS[2:]), [])
        self.assertEqual(self.counts(), (0, 0, 0))

    def test_late_envelope_without_marker_still_alerts(self):
        self.assertEqual(len(self.run_poll([{**ROWS[0], "state": "undelivered_overdue"}])), 1)
        self.assertEqual(self.counts(), (1, 1, 1))

    def send(self, *, rejection=False, resume=None, states=(), body=BODY, digest=BODY_SHA,
             disconnect=False):
        config = self.base / "config.json"
        config.write_text(json.dumps(self.cfg))
        envelope = self.base / "envelope.json"
        envelope.write_text(json.dumps({"id": OVERDUE, "body": body, "sha256": digest}))
        writer = self.base / "writer"
        writer.write_text(f'#!{shutil.which("bash")}\ncat > "$0.input"\n'
                          + ("echo 'unacknowledged inbox capacity exceeded' >&2\nexit 75\n"
                             if rejection else f"exit {255 if disconnect else 0}\n"))
        writer.chmod(0o700)
        args = ["--config", str(config), "--state-dir", str(self.state)]
        args += [str(envelope)] if resume is None else ["--resume-id", resume]
        out, err = io.StringIO(), io.StringIO()
        with (patch.object(sender, "ssh_command", return_value=[str(writer)]) as command,
              patch.object(sender, "ssh_status", side_effect=states) as status,
              patch.object(sender.time, "sleep"),
              redirect_stdout(out), redirect_stderr(err)):
            rc = sender.main(args)
        return rc, out.getvalue(), err.getvalue(), command.call_count, status.call_count

    def test_sender_nudges_on_first_overdue_snapshot_for_its_id(self):
        later = [{**ROWS[0], "state": "delivered"}]
        rc, out, err, writes, polls = self.send(states=map(json.dumps, (ROWS, later)))
        self.assertEqual((rc, err, writes, polls), (0, "", 1, 1))
        self.assertEqual(out.count("Check only the Sancta inbox envelope"), 1)
        self.assertIn(OVERDUE, out)
        self.assertNotIn(PENDING, out)

    def test_sender_waits_until_marked_and_can_resume_without_writing(self):
        stored = {**ROWS[0], "state": "stored"}
        unmarked = {**ROWS[0], "state": "undelivered_overdue"}
        delivered = {**ROWS[0], "state": "delivered"}
        rc, out, err, writes, polls = self.send(
            resume=OVERDUE, states=map(json.dumps, ([ROWS[3]], [stored], [unmarked], [delivered])))
        self.assertEqual((rc, err, writes, polls), (0, "", 0, 4))
        self.assertIn(OVERDUE, out)

    def test_sender_skips_already_acknowledged_id(self):
        acknowledged = {**ROWS[2], "id": OVERDUE}
        rc, out, err, writes, polls = self.send(states=[json.dumps([acknowledged])])
        self.assertEqual((rc, out, writes, polls), (0, "", 1, 1))
        self.assertIn("already acknowledged", err)

    def test_sender_keeps_body_digest_when_ssh_disconnects(self):
        receipt = self.state / "sancta-inbox-sent" / f"{OVERDUE}.sha256"
        rc, _, _, writes, polls = self.send(disconnect=True)
        self.assertEqual((rc, writes, polls), (255, 1, 0))
        transmitted = json.loads((self.base / "writer.input").read_bytes())
        self.assertEqual(transmitted["body"], BODY)
        self.assertEqual(receipt.read_text(), BODY_SHA + "\n")
        self.assertEqual(receipt.stat().st_mode & 0o777, 0o600)

        self.assertEqual(self.send(states=[json.dumps(ROWS)])[0], 0)
        changed = "A different body"
        changed_digest = hashlib.sha256(changed.encode("utf-8")).hexdigest()
        for digest in (BODY_SHA, changed_digest):
            rc, _, _, writes, polls = self.send(body=changed, digest=digest)
            self.assertEqual((rc, writes, polls), (1, 0, 0))
            self.assertEqual(receipt.read_text(), BODY_SHA + "\n")

    def test_sender_exits_when_delivery_is_unconfirmed(self):
        with patch.object(sender.time, "monotonic", side_effect=[0, 0, 121, 121]):
            rc, out, err, writes, polls = self.send(resume=OVERDUE, states=["[]"])
        self.assertEqual((rc, out, writes, polls), (2, "", 0, 1))
        self.assertIn(f"--resume-id {OVERDUE}", err)

    def test_capacity_rejection_preserves_exit_and_dedupes_errorflow(self):
        (self.base / "after-append").touch()
        for _ in range(2):
            rc, out, err, writes, polls = self.send(rejection=True)
            self.assertEqual((rc, out, writes, polls), (75, "", 1, 0))
            self.assertIn("unacknowledged inbox capacity exceeded", err)
        self.assertEqual(self.counts(), (1, 1, 0))
        self.assertEqual(json.loads(self.ledger.read_text())["key"],
                         f"sancta-inbox-capacity:{OVERDUE}")

    def test_watcher_retries_capacity_incident_after_sink_failure(self):
        fail = self.base / "before-append"
        fail.touch()
        rc, out, err, writes, polls = self.send(rejection=True)
        self.assertEqual((rc, out, writes, polls), (75, "", 1, 0))
        self.assertIn("queued for retry", err)
        self.assertEqual(self.counts(), (1, 0, 0))
        fail.unlink()
        self.assertEqual(self.run_poll([]), [])
        self.assertEqual(self.run_poll([]), [])
        self.assertEqual(self.counts(), (2, 1, 0))

    def test_failure_before_append_remains_pending_even_after_ack(self):
        fail = self.base / "before-append"
        fail.touch()
        self.assertEqual(self.run_poll(ROWS[:1]), [])
        self.assertEqual(self.counts(), (1, 0, 0))
        fail.unlink()
        self.assertEqual(len(self.run_poll([])), 1)
        self.assertEqual(self.counts(), (2, 1, 1))

    def test_failure_after_append_recovers_by_receipt(self):
        (self.base / "after-append").touch()
        st = {}
        events = self.run_poll(ROWS[:1], st)
        self.assertEqual(len(events), 1)
        st["pending"] = [["fixture", events[0]]]
        self.assertEqual(self.run_poll(ROWS[:1], st), [])
        self.assertEqual(self.counts(), (1, 1, 1))

    def test_crash_between_alert_and_state_write(self):
        original = poller.persist

        def interrupted(path, text):
            if path.name == "sancta-inbox.json" and '"alerted"' in text:
                raise OSError("simulated state save failure")
            original(path, text)

        with patch.object(poller, "persist", side_effect=interrupted):
            self.run_poll(ROWS[:1])
        self.assertEqual(self.counts(), (1, 1, 1))
        self.assertEqual(len(self.run_poll([])), 1)
        self.assertEqual(self.counts(), (1, 1, 1))

    def test_retry_syncs_alert_directory_after_interrupted_publish(self):
        alerts = self.state / "owner-alerts"
        original = poller.sync_dir

        def interrupted(path):
            if path == alerts:
                raise OSError("simulated interruption after renaming the alert")
            original(path)

        with patch.object(poller, "sync_dir", side_effect=interrupted):
            self.assertEqual(self.run_poll(ROWS[:1]), [])
        self.assertEqual(self.counts(), (1, 1, 1))
        with patch.object(poller, "sync_dir", wraps=original) as sync:
            self.assertEqual(len(self.run_poll([])), 1)
            self.assertIn(call(alerts), sync.call_args_list)
        self.assertEqual(self.counts(), (1, 1, 1))

    def test_boolean_ack_status_contract(self):
        rows = [{"id": OVERDUE, "state": "overdue", "ack_ok": False},
                {"id": MATCH, "state": "acknowledged", "ack_ok": True}]
        self.assertEqual(poller.overdue(json.dumps(rows)), {OVERDUE})
        for invalid in (1, "false", None, True):
            with self.subTest(ack_ok=invalid), self.assertRaises(ValueError):
                poller.overdue(json.dumps([{**rows[0], "ack_ok": invalid}]))

    def test_interrupted_watcher_replays_pending_owner_output(self):
        workspace = self.base / "proposal"
        watcher = workspace / "tools/lead-watch/lead-watch.py"
        watcher.parent.mkdir(parents=True)
        source = os.environ.get("LEAD_WATCH_SOURCE")
        if source is None:
            self.skipTest("LEAD_WATCH_SOURCE is needed to exercise the integration patch")
        shutil.copyfile(Path(source).expanduser(), watcher)
        proposal = Path(__file__).resolve().parent
        subprocess.run(["git", "apply", "--include=tools/lead-watch/lead-watch.py",
                        str(proposal / "lead-watch-integration.diff")], cwd=workspace, check=True)
        cfg = {**self.cfg, "sources": []}
        runner = """
import json, os, runpy, sys
from types import SimpleNamespace
import sancta_inbox_poll

watcher, state_dir, cfg, rows, interrupt = sys.argv[1:]
sancta_inbox_poll.ssh_status = lambda cfg: rows
if interrupt == "1":
    class InterruptedOutput:
        def write(self, text):
            return len(text)

        def flush(self):
            os._exit(79)

    sys.stdout = InterruptedOutput()

watch = runpy.run_path(watcher)["watch"]
os._exit(watch(SimpleNamespace(once=True, config="fixture"), json.loads(cfg), state_dir)
         or sys.stdout.flush() or 0)
"""

        def run(rows, interrupt=False):
            return subprocess.run(
                [sys.executable, "-c", runner, str(watcher), str(self.state),
                 json.dumps(cfg), json.dumps(rows), str(int(interrupt))],
                env={**os.environ, "PYTHONPATH": str(proposal)}, capture_output=True, text=True,
                timeout=10,
            )

        interrupted = run(ROWS[:1], interrupt=True)
        self.assertEqual(interrupted.returncode, 79, interrupted.stderr)
        self.assertEqual(interrupted.stdout, "")
        self.assertEqual(self.counts(), (1, 1, 1))
        saved = json.loads((self.state / "state.json").read_text())
        self.assertEqual(len(saved["pending"]), 1)
        self.assertNotIn(OVERDUE, saved.get("sancta_inbox_alerts", []))
        restarted = run([])
        self.assertEqual(restarted.returncode, 0, restarted.stderr)
        self.assertIn(f"! owner-alert: Sancta inbox {OVERDUE}", restarted.stdout)
        self.assertEqual(self.counts(), (1, 1, 1))
        self.assertNotIn("owner-alert:", run([]).stdout)

    def test_malformed_snapshot_is_rejected_whole(self):
        for bad in ({"id": "../bad", "state": "overdue", "ack_ok": False}, ROWS[0],
                    {**ROWS[0], "body": "never accepted"}):
            with self.subTest(bad=bad):
                self.assertEqual(self.run_poll([ROWS[0], bad]), [])
        self.assertEqual(self.counts(), (0, 0, 0))

    def test_ssh_uses_only_pinned_diag_verb(self):
        cfg = {"host": "sancta-choir-1", "identity_file": "/fixture/diag", "known_hosts": "/fixture/host pins"}
        with patch.object(poller.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "[]")) as run:
            self.assertEqual(poller.ssh_status(cfg), "[]")
        argv = run.call_args.args[0]
        self.assertEqual(argv[:8], ["/usr/bin/ssh", "-F", "/dev/null", "-nT", "-p", "2222", "-i", "/fixture/diag"])
        self.assertEqual(argv[-2:], ["diag@sancta-choir-1", "inbox-status"])
        for opt in ('UserKnownHostsFile="/fixture/host pins"', "IdentityAgent=none", "StrictHostKeyChecking=yes"):
            self.assertIn(opt, argv)

    def test_ssh_writer_uses_dedicated_key_and_stdin(self):
        cfg = {"host": "sancta-choir-1", "identity_file": "/fixture/diag",
               "writer_identity_file": "/fixture/writer", "known_hosts": "/fixture/host pins"}
        argv = poller.ssh_command(cfg, writer=True)
        self.assertEqual(argv[:8], ["/usr/bin/ssh", "-F", "/dev/null", "-T", "-p", "2222", "-i", "/fixture/writer"])
        self.assertEqual(argv[-1], "sancta-inbox@sancta-choir-1")
        self.assertIn('UserKnownHostsFile="/fixture/host pins"', argv)

    def test_unavailable_status_does_not_create_alert(self):
        self.cfg["fail_polls"] = 2
        st = {}
        with patch.object(poller, "ssh_status", side_effect=subprocess.TimeoutExpired("ssh", 20)):
            self.assertEqual(poller.lead_events(self.cfg, st, self.state), [])
            self.assertEqual(len(poller.lead_events(self.cfg, st, self.state)), 1)
            self.assertEqual(poller.lead_events(self.cfg, st, self.state), [])
        self.assertEqual(self.counts(), (0, 0, 0))


if __name__ == "__main__":
    unittest.main()

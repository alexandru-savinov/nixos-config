"""Protocol and reconnect regressions; optional real-zmx PTY acceptance test."""
import importlib.util
import io
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import unittest
from unittest.mock import patch

SCRIPTS = Path(os.environ.get("AGT_ZMX_SCRIPTS", Path(__file__).resolve().parents[1] / "scripts/agterm-zmx"))


def load(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


client, host, interface = load("client"), load("host"), load("interface")
ui = load("ui")
with patch.dict(sys.modules, {"host": host}):
    sessions = load("sessions")


FIXTURE_TOKEN = "a" * 64

def stage_route(name, port):
    with patch.object(host.sys, "stdin", io.StringIO(json.dumps({"token": FIXTURE_TOKEN}) + "\n")):
        host.prepare_route(name, port)
    return port


CONVERSATION = "66666666-8bc5-467a-b603-4eecce495341"
OTHER_CONVERSATION = "77777777-8bc5-467a-b603-4eecce495341"


class OpenFixture:
    """A fake /proc, Claude config and zmx state for `sessions open`."""

    def __init__(self, root):
        self.root = Path(root)
        self.proc, self.state, self.config = self.root / "proc", self.root / "state", self.root / "claude"
        self.home = self.root / "home"
        for path in (self.proc, self.state, self.config / "sessions", self.config / "projects" / "p", self.home):
            path.mkdir(parents=True)
        self.state.chmod(0o700)
        (self.proc / "stat").write_text("cpu 0\nbtime 1790000000\n")
        (self.config / "projects" / "p" / (CONVERSATION + ".jsonl")).write_text("")
        (self.state / "agt-mvp-sancta-main-owned-20260928.json").write_text(json.dumps(
            {"cwd": str(self.home), "agent": "claude", "resume": CONVERSATION, "user_scope": True}))
        self.process(1, 0, "systemd", ["/sbin/init"], cwd="/")

    def process(self, pid, ppid, comm, argv, cwd=None, tty=0):
        directory = self.proc / str(pid)
        directory.mkdir()
        (directory / "stat").write_text(
            f"{pid} ({comm}) S {ppid} {pid} {pid} {tty} -1 " + "0 " * 13 + "12345 0 0\n")
        (directory / "cmdline").write_bytes(("\0".join(argv) + "\0").encode())
        os.symlink(cwd or str(self.home), directory / "cwd")

    def metadata(self, pid, conversation=CONVERSATION):
        (self.config / "sessions" / f"{pid}.json").write_text(json.dumps({"pid": pid, "sessionId": conversation}))

    def environment(self):
        return {"AGT_ZMX_STATE": str(self.state), "CLAUDE_CONFIG_DIR": str(self.config)}

    def open(self, inventory=(), owners=None):
        """Run `sessions open sancta`; returns (exec mock, error or None)."""
        inventory = inventory if callable(inventory) else (lambda records=list(inventory): records)
        with patch.dict(os.environ, self.environment()), \
                patch.object(sessions, "resolve", return_value="sancta-main-owned-20260928"), \
                patch.object(host, "inventory", side_effect=lambda: inventory()), \
                patch.object(sessions, "backend_pids", return_value=dict(owners or {})), \
                patch.object(sessions.os, "chdir"), \
                patch.object(sessions.time, "sleep"), \
                patch.object(sessions.os, "execvpe") as execute:
            try:
                sessions.open_conversation("sancta", proc_root=self.proc)
            except ValueError as error:
                return execute, error
            return execute, None

    def records(self):
        return sorted(path.name for path in self.state.glob("agt-mvp-*.json"))


def live(name, conversation=CONVERSATION):
    return {"name": name, "cwd": "/x", "agent": "claude", "resume": conversation, "user_scope": True, "alive": True}


class ProtocolTests(unittest.TestCase):
    def test_terminal_attach_refuses_missing_or_ended_backend(self):
        for records in [[], [{"name": "example", "alive": False}]]:
            with patch.object(sessions, "resolve", return_value="example"), \
                 patch.object(host, "inventory", return_value=records), \
                 patch.object(sessions.os, "execvpe") as execute:
                with self.assertRaisesRegex(ValueError, "not running"):
                    sessions.attach("example")
                execute.assert_not_called()

    def test_terminal_attach_refusal_names_stale_alias_target(self):
        # A stale alias must be diagnosable, not a bare "not running".
        with patch.object(sessions, "resolve", return_value="sancta-old"), \
             patch.object(host, "inventory", return_value=[{"name": "sancta-new", "alive": True}]), \
             patch.object(sessions.os, "execvpe") as execute:
            with self.assertRaisesRegex(ValueError, r"^sancta -> sancta-old: .*not running.*agt-zmx-aliases\.json"):
                sessions.attach("sancta")
            execute.assert_not_called()

    def test_terminal_attach_preserves_routes_and_never_starts_agent(self):
        with patch.object(sessions, "resolve", return_value="example"), \
             patch.object(host, "inventory", return_value=[{"name": "example", "alive": True}]), \
             patch.object(sessions.os, "execvpe") as execute, \
             patch.object(host, "write_json", side_effect=AssertionError("route mutation")):
            sessions.attach("example")
            command = execute.call_args.args[1]
            self.assertEqual(command, ["zmx", "attach", "agt-mvp-example", "false"])
            self.assertIn("ZMX_DIR", execute.call_args.args[2])

    def test_relay_rejects_missing_wrong_and_rotated_tokens_over_real_sockets(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory(dir="/tmp") as directory:
            with client.Relay(directory + "/relay", client.StatusHandler) as relay:
                relay.target, relay.pane_id = "session", "pane"
                relay.token = FIXTURE_TOKEN
                relay.ui = Mock()
                relay.tracker.receive = Mock()
                runner = threading.Thread(target=relay.serve_forever)
                runner.start()
                def send(payload):
                    with socket.socket(socket.AF_UNIX) as channel:
                        channel.settimeout(2)
                        channel.connect(directory + "/relay")
                        channel.sendall((json.dumps(payload) + "\n").encode())
                        self.assertEqual(channel.recv(4096), b"")
                try:
                    send({"status": "active"})
                    send({"token": "wrong", "payload": {"status": "active"}})
                    send({"token": "wrong", "payload": {"ui": "ask", "title": "Forged"}})
                    relay.tracker.receive.assert_not_called()
                    relay.ui.ask.assert_not_called()
                    send({"token": FIXTURE_TOKEN, "payload": {"status": "active"}})
                    relay.tracker.receive.assert_called_once_with("active")
                    relay.token = "b" * 64
                    send({"token": FIXTURE_TOKEN, "payload": {"status": "blocked"}})
                    self.assertEqual(relay.tracker.receive.call_count, 1)
                    send({"token": relay.token, "payload": {"status": "completed"}})
                    self.assertEqual(relay.tracker.receive.call_count, 2)
                finally:
                    relay.shutdown()
                    runner.join()

    def test_route_token_uses_ssh_stdin_and_private_staging_file(self):
        result = subprocess.CompletedProcess([], 0, "", "")
        with patch.object(client.subprocess, "run", return_value=result) as run:
            client.prepare_route(self.gui_args(), 22222, FIXTURE_TOKEN)
            self.assertNotIn(FIXTURE_TOKEN, str(run.call_args.args))
            self.assertEqual(json.loads(run.call_args.kwargs["input"]), {"token": FIXTURE_TOKEN})
        with tempfile.TemporaryDirectory(dir="/tmp") as directory, patch.dict(os.environ, {"AGT_ZMX_STATE": directory}):
            stage_route("test", 22222)
            path = Path(directory) / "agt-mvp-test.pending-22222"
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(json.loads(path.read_text())["token"], FIXTURE_TOKEN)
            self.assertFalse((Path(directory) / "agt-mvp-test.route").exists())

    def test_hud_ownership_update_disconnect_and_foreign_slot(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(ui.Path, "home", return_value=Path(directory)):
            first = ui.Bridge("socket", "session", "pane-a")
            second = ui.Bridge("socket", "session", "pane-b")
            state = {}
            requests = []
            def call(request):
                requests.append(request)
                if request["cmd"] == "session.hud.close":
                    state.pop("hud", None)
                else:
                    state["hud"] = dict(request["args"])
                return {}
            with patch.object(first, "require_native_ui"), patch.object(second, "require_native_ui"), \
                    patch.object(first, "session", return_value=state), \
                    patch.object(second, "session", return_value=state), \
                    patch.object(first, "call", side_effect=call):
                first.hud(dict(ui="hud.open", message="Counting files"))
                self.assertEqual(requests[-1]["args"]["paneID"], "pane-a")
                with self.assertRaises(BlockingIOError):
                    second.hud(dict(ui="hud.open", message="Other task"))
                first.hud(dict(ui="hud.update", message="Count complete"))
                first.disconnect()
                self.assertNotIn("hud", state)
                self.assertIsNone(first.hud_lease)
                state["hud"] = {"message": "Owner panel"}
                with self.assertRaises(ValueError):
                    second.hud(dict(ui="hud.open", message="Other task"))
                self.assertEqual(state["hud"]["message"], "Owner panel")

    def test_hud_does_not_close_replaced_panel_or_accept_target(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(ui.Path, "home", return_value=Path(directory)):
            bridge = ui.Bridge("socket", "session", "pane")
            state = {}
            def call(request):
                state["hud"] = dict(request["args"])
                return {}
            with patch.object(bridge, "require_native_ui"), patch.object(bridge, "session", return_value=state), \
                    patch.object(bridge, "call", side_effect=call) as send:
                with self.assertRaises(ValueError):
                    bridge.hud(dict(ui="hud.open", message="Text", target="other"))
                bridge.hud(dict(ui="hud.open", message="Mine"))
                state["hud"] = {"message": "Replacement"}
                bridge.disconnect()
                self.assertEqual(send.call_count, 1)
                self.assertEqual(state["hud"]["message"], "Replacement")

    def test_custom_picker_returns_query_and_rejects_unexpected_custom(self):
        reply = subprocess.CompletedProcess([], 0, '{"result":"custom","query":"/work/new"}')
        with patch.object(client, "agterm", return_value=reply):
            self.assertEqual(interface.pick(client, "Directory", [], True), "/work/new")
            with self.assertRaises(ValueError):
                interface.pick(client, "Session", [])

    def test_question_rejects_target_injection_and_invalid_choices(self):
        payload = dict(ui="ask", title="Choose", buttons=[dict(id="yes", label="Yes")])
        request = ui.question(payload, "local-session", "local-pane")
        self.assertEqual(request["target"], "local-session")
        self.assertEqual(request["args"]["paneID"], "local-pane")
        for bad in [dict(payload, target="other"), dict(payload, title="escape\x1b"),
                    dict(payload, buttons=payload["buttons"] * 2),
                    dict(payload, buttons=[dict(id="yes", label="Yes", command="exec")])]:
            with self.assertRaises(ValueError):
                ui.question(bad, "local-session", "local-pane")

    def test_question_answer_cancel_disconnect_and_timeout(self):
        payload = dict(ui="ask", title="Choose", buttons=[dict(id="yes", label="Yes")])
        for state in ["answered", "escaped", "cancelled", "disconnect", "timeout", "invalid"]:
            with self.subTest(state=state):
                bridge = ui.Bridge("unused", "session", "pane")
                calls = []
                def call(request):
                    calls.append(request)
                    if request["cmd"] == "version":
                        return {"app": {"version": "0.31.0"}}
                    if request["cmd"] == "ask.open":
                        return {"id": "owned-question"}
                    return {"ask": {"result": state if state != "invalid" else "answered",
                                    "id": "yes" if state != "invalid" else "unknown"}}
                with patch.object(bridge, "call", side_effect=call), \
                        patch.object(bridge, "peer_closed", return_value=state == "disconnect"):
                    if state == "invalid":
                        with self.assertRaises(ValueError):
                            bridge.ask(payload, None)
                    else:
                        result = bridge.ask(payload, None, timeout=0 if state == "timeout" else 1)
                        self.assertEqual(result["result"], state if state in {"answered", "escaped"}
                                         else "cancelled")
                    self.assertEqual(any(c["cmd"] == "ask.cancel" for c in calls),
                                     state in {"disconnect", "timeout", "invalid"})
                    self.assertFalse(bridge.lock.locked())

    def test_question_refuses_old_app_before_opening(self):
        bridge = ui.Bridge("unused", "session", "pane")
        with patch.object(bridge, "call", return_value={"app": {"version": "0.26.1"}}) as call:
            with self.assertRaisesRegex(ValueError, "0.31.0"):
                bridge.ask(dict(ui="ask", title="Choose", buttons=[dict(id="a", label="A")]), None)
            self.assertEqual(call.call_count, 1)

    def test_ssh_connection_notice_requires_local_ready_marker(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ready"
            callback = Mock()
            process = Mock()
            def wait(timeout):
                if not path.exists():
                    path.touch()
                    raise subprocess.TimeoutExpired("ssh", timeout)
                return 0
            process.wait.side_effect = wait
            with patch.object(client.subprocess, "Popen", return_value=process):
                self.assertEqual(client.wait_for_ssh(["ssh"], path, callback), 0)
            callback.assert_called_once()
            callback.reset_mock()
            process.wait.side_effect = None
            process.wait.return_value = 255
            with patch.object(client.subprocess, "Popen", return_value=process):
                self.assertEqual(client.wait_for_ssh(["ssh"], path, callback), 255)
            callback.assert_not_called()

    def gui_args(self, **changes):
        from argparse import Namespace
        values = dict(host="root@choir", user="sancta", remote_bin="/helper", name="test",
                      cwd="/work", agent="shell", resume=None, user_scope=False,
                      workspace="choir", title=None, split=False, session=None, menu=False)
        values.update(changes)
        return Namespace(**values)

    def host_args(self, **changes):
        return self.gui_args(host=None, user=None, cwd=None, workspace=None, remote_bin=None,
                             user_scope=None, **changes)

    def test_host_picker_resolves_rpi5_before_any_remote_inventory(self):
        config = {"default_host": "choir", "hosts": {
            "choir": {"host": "root@choir", "user": "sancta"},
            "rpi5": {"host": "nixos@rpi5", "user": "", "cwd": "/home/nixos",
                     "remote_bin": "/arm/helper", "user_scope": True}}}
        args = self.host_args(menu=True, open=False, pick=False, profile=None)
        with patch.object(interface, "pick", return_value="rpi5"), \
                patch.object(interface, "inventory", side_effect=AssertionError("early SSH")):
            chosen = interface.select_profile(client, args, config)
        self.assertEqual(chosen, config["hosts"]["rpi5"])
        self.assertEqual((args.host, args.user, args.cwd, args.workspace, args.remote_bin),
                         ("nixos@rpi5", "", "/home/nixos", "rpi5", "/arm/helper"))
        self.assertTrue(args.user_scope)
        with patch.object(interface, "pick", return_value=None):
            self.assertIsNone(interface.select_profile(client,
                self.host_args(menu=True, open=False, pick=False, profile=None), config))

    def test_host_profile_preserves_explicit_restore_identity_and_scope(self):
        config = {"default_host": "choir", "hosts": {
            "choir": {"host": "root@choir", "user_scope": True},
            "rpi5": {"host": "nixos@rpi5", "user": "", "user_scope": True}}}
        args = self.gui_args(host="nixos@rpi5", user="", cwd="/saved", remote_bin="/saved/helper",
                             user_scope=None, profile=None, open=False, pick=False)
        with patch.object(interface, "pick", side_effect=AssertionError("unexpected picker")):
            chosen = interface.select_profile(client, args, config)
        self.assertEqual(chosen, config["hosts"]["rpi5"])
        self.assertEqual((args.host, args.user, args.cwd, args.remote_bin),
                         ("nixos@rpi5", "", "/saved", "/saved/helper"))
        self.assertFalse(args.user_scope)
        args.profile = "missing"
        with self.assertRaisesRegex(ValueError, "unknown remote host"):
            interface.select_profile(client, args, config)

    def test_unknown_host_cannot_inherit_choir_but_explicit_restore_survives(self):
        config = {"hosts": {"choir": {"host": "root@choir", "user": "sancta"}}}
        args = self.host_args(menu=False, open=True, pick=False, profile=None)
        args.host = "nixos@unregistered"
        with self.assertRaisesRegex(ValueError, "no unique profile"):
            interface.select_profile(None, args, config)
        args.user, args.cwd, args.remote_bin, args.workspace = "", "/saved", "/saved/helper", "saved"
        args.open = False
        self.assertEqual(interface.select_profile(None, args, config), {})
        self.assertEqual((args.host, args.user, args.cwd, args.remote_bin),
                         ("nixos@unregistered", "", "/saved", "/saved/helper"))
        self.assertFalse(args.user_scope)

    def test_legacy_choir_profile_and_explicit_sancta_shortcut(self):
        args = self.host_args(menu=False, open=False, pick=False, session="sancta", profile="choir")
        config = {"host": "root@choir", "user_scope": True}
        with patch.object(interface, "pick", side_effect=AssertionError("unexpected picker")):
            self.assertEqual(interface.select_profile(client, args, config), config)
        self.assertEqual(args.host, "root@choir")
        self.assertTrue(args.user_scope)

    def test_gui_alias_uses_record_identity_and_rejects_missing_backend(self):
        args = self.gui_args(session="sancta")
        record = dict(name="main", cwd="/original", agent="claude", resume="saved-id",
                      user_scope=True, alive=True)
        config = {"aliases": {"sancta": {"name": "main", "title": "sancta"}}}
        with patch.object(interface, "inventory", return_value=[record]), \
                patch.object(interface, "place", return_value=0) as place:
            self.assertEqual(interface.run(client, args, config), 0)
            self.assertEqual((args.name, args.cwd, args.resume, args.user_scope),
                             ("main", "/original", "saved-id", True))
            place.assert_called_once()
        with patch.object(interface, "inventory", return_value=[]), \
                patch.object(interface, "place") as place:
            with self.assertRaisesRegex(ValueError, "missing"):
                interface.run(client, args, config)
            place.assert_not_called()

    def test_direct_open_does_not_require_remote_inventory(self):
        with patch.object(interface, "inventory", side_effect=RuntimeError("unrelated inventory unavailable")) as inventory, \
                patch.object(interface, "place", return_value=0) as place:
            args = self.gui_args()
            self.assertEqual(interface.run(client, args, {}), 0)
            inventory.assert_not_called()
            place.assert_called_once_with(client, args, {})

    def test_gui_menu_cancellation_at_each_stage_creates_nothing(self):
        for replies in [[None], ["new:shell", None], ["new:shell", "/work", None]]:
            with patch.object(interface, "inventory", return_value=[]), \
                    patch.object(interface, "pick", side_effect=replies), \
                    patch.object(interface, "place") as place:
                self.assertEqual(interface.run(client, self.gui_args(menu=True), {}), 0)
                place.assert_not_called()

    def test_gui_new_conversation_cannot_reuse_old_record(self):
        record = dict(name="existing", cwd="/work", agent="shell", alive=False)
        with patch.object(interface, "inventory", return_value=[record]), \
                patch.object(interface, "pick", side_effect=["new:claude", "/work", "existing"]), \
                patch.object(interface, "place") as place:
            with self.assertRaisesRegex(ValueError, "already recorded"):
                interface.run(client, self.gui_args(menu=True), {})
            place.assert_not_called()

    def test_gui_focus_matches_host_user_backend_not_title(self):
        args = self.gui_args()
        command = __import__('shlex').join(client.attach_argv(args))
        tree = {"tree": {"workspaces": [{"sessions": [
            {"id": "wrong", "name": "test", "restoreCommand": command.replace("root@choir", "root@other")},
            {"id": "right", "name": "renamed by owner", "restoreCommand": command},
        ]}]}}
        with patch.object(interface, "ctl", side_effect=[{"windows": [{"id": "window", "open": True}]}, tree, {}, {}]) as ctl:
            self.assertTrue(interface.focus_existing(client, args))
            self.assertEqual(ctl.call_args.args[1], ["session", "select", "--target", "right", "--window", "window"])

    def test_gui_split_refuses_hidden_existing_pane_before_typing(self):
        tree = {"tree": {"workspaces": [{"sessions": [{"id": "target", "hasSplit": True, "split": False}]}]}}
        with patch.dict(os.environ, {"AGTERM_SESSION_ID": "target", "AGT_SESSION_ID": "target"}), \
                patch.object(interface, "focus_existing", return_value=False), \
                patch.object(interface, "ctl", return_value=tree) as ctl:
            with self.assertRaisesRegex(ValueError, "already has a split"):
                interface.place(client, self.gui_args(split=True), {})
            self.assertEqual(ctl.call_count, 1)

    def test_gui_display_name_is_separate_from_restore_identity(self):
        args = self.gui_args(name="technical-backend")
        config = {"aliases": {"sancta": {"name": args.name, "title": "sancta", "workspace": "choir"}}}
        with patch.object(interface, "focus_existing", return_value=False), \
                patch.object(interface, "ctl", return_value={"id": "created"}) as ctl:
            interface.place(client, args, config)
            command = ctl.call_args_list[0].args[1]
            self.assertEqual(command[command.index("--name") + 1], "sancta")
            self.assertEqual(command[command.index("--workspace-name") + 1], "choir")
            self.assertIn("technical-backend", command[command.index("--command") + 1])

    def test_picker_transport_failures_are_clean_nonzero_diagnostics(self):
        import io
        for error in [subprocess.CalledProcessError(255, ["ssh"]),
                      subprocess.TimeoutExpired(["ssh"], 20), OSError("socket unavailable")]:
            output = io.StringIO()
            with patch.object(sys, "argv", ["client.py", "--pick"]), \
                    patch.object(client.subprocess, "run", side_effect=error), \
                    patch.object(sys, "stderr", output):
                self.assertEqual(client.main(), 1)
            self.assertIn("Could not open zmx pane:", output.getvalue())
            self.assertNotIn("Traceback", output.getvalue())

    def test_codex_resume_respects_native_writer_lock_without_mutating_it(self):
        identifier = '11111111-2222-3333-4444-555555555555'
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with self.assertRaisesRegex(ValueError, 'transcript not found'):
                host.validate_resume('codex', identifier, root)
            (root / 'sessions').mkdir()
            transcript = root / 'sessions' / ('rollout-test-' + identifier + '.jsonl')
            transcript.write_text('private test sentinel')
            (root / 'thread-writer-locks').mkdir()
            path = root / 'thread-writer-locks' / (identifier + '.lock')
            path.write_text('native lock sentinel')
            with path.open('rb') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with self.assertRaisesRegex(ValueError, 'active Codex writer'):
                    host.validate_resume('codex', identifier, root)
            host.validate_resume('codex', identifier, root)
            self.assertEqual(path.read_text(), 'native lock sentinel')
            self.assertEqual(transcript.read_text(), 'private test sentinel')

    approval_screen = """Would you like to run the following command?
Environment: local
Reason: Do you approve running exactly sleep 2 outside the sandbox?
$ sleep 2
› 1. Yes, proceed (y)
2. Yes, and don't ask again for commands that start with `sleep 2` (p)
3. No, and tell Codex what to do differently (esc)
Press enter to confirm or esc to cancel
"""

    def test_codex_dialog_detection_requires_live_dialog_layout(self):
        self.assertTrue(client.codex_approval_visible(self.approval_screen))
        self.assertFalse(client.codex_approval_visible('Would you approve this?'))
        self.assertFalse(client.codex_approval_visible('Press enter to confirm or esc to cancel'))
        self.assertFalse(client.codex_approval_visible(self.approval_screen + '\n› Ask Codex to do anything\n'))
        self.assertFalse(client.codex_approval_visible('Hooks need review\nPress enter to confirm or esc to go back'))

    def test_dialog_status_clears_and_stale_reads_cannot_overwrite_stop(self):
        sent = []
        tracker = client.StatusTracker(sent.append)
        tracker.receive('active')
        tracker.observe(self.approval_screen, tracker.snapshot())
        tracker.observe(self.approval_screen, tracker.snapshot())
        tracker.observe('Working...', tracker.snapshot())
        self.assertEqual(sent, ['active', 'blocked', 'active'])
        stale = tracker.snapshot()
        tracker.receive('completed')
        tracker.observe(self.approval_screen, stale)
        self.assertEqual(sent[-1], 'completed')
        self.assertEqual(sent.count('blocked'), 1)

    def test_failed_dialog_delivery_is_retried(self):
        from unittest.mock import Mock
        send = Mock(side_effect=[OSError('temporarily disconnected'), None])
        tracker = client.StatusTracker(send)
        with self.assertRaises(OSError):
            tracker.observe(self.approval_screen, tracker.snapshot())
        tracker.observe(self.approval_screen, tracker.snapshot())
        self.assertEqual(send.call_count, 2)

    claude_ready_screen = """────────────────────
❯
────────────────────
ctx5%
⏸ manual mode on · ← 1 agent
"""

    def test_claude_cancelled_permission_clears_only_at_empty_ready_prompt(self):
        sent = []
        tracker = client.StatusTracker(sent.append)
        tracker.receive('blocked')
        for screen in ['', '❯', self.approval_screen,
                       self.claude_ready_screen.replace('❯', '❯ draft text'),
                       '✻ Thinking…\n' + self.claude_ready_screen,
                       'esc to interrupt\n' + self.claude_ready_screen]:
            tracker.observe_claude(screen, tracker.snapshot())
            self.assertEqual(sent, ['blocked'])
        tracker.observe_claude(self.claude_ready_screen, tracker.snapshot())
        tracker.observe_claude(self.claude_ready_screen, tracker.snapshot())
        self.assertEqual(sent, ['blocked', 'idle'])
        self.assertTrue(client.claude_empty_prompt_visible(
            '✻ Cogitated for 2s · done 2:44 PM\n' + self.claude_ready_screen))

    def test_claude_ready_probe_cannot_overwrite_new_activity_or_completion(self):
        sent = []
        tracker = client.StatusTracker(sent.append)
        tracker.receive('blocked')
        stale = tracker.snapshot()
        tracker.receive('active')
        tracker.observe_claude(self.claude_ready_screen, stale)
        tracker.observe_claude(self.claude_ready_screen, tracker.snapshot())
        tracker.receive('completed')
        tracker.observe_claude(self.claude_ready_screen, tracker.snapshot())
        self.assertEqual(sent, ['blocked', 'active', 'completed'])

    def test_claude_cancel_delivery_failure_is_retried(self):
        from unittest.mock import Mock
        send = Mock(side_effect=[None, OSError('temporarily disconnected'), None])
        tracker = client.StatusTracker(send)
        tracker.receive('blocked')
        with self.assertRaises(OSError):
            tracker.observe_claude(self.claude_ready_screen, tracker.snapshot())
        tracker.observe_claude(self.claude_ready_screen, tracker.snapshot())
        self.assertEqual(tracker.latest, 'idle')
        self.assertEqual(send.call_count, 3)

    def test_relay_bounds_connections_and_reuses_released_slots(self):
        ready, release = threading.Event(), threading.Event()
        count_lock = threading.Lock()
        started = []

        class HoldingHandler(client.socketserver.BaseRequestHandler):
            def handle(self):
                with count_lock:
                    started.append(1)
                    if len(started) == 2:
                        ready.set()
                release.wait(3)
                try:
                    self.request.sendall(b'ok')
                except OSError:
                    pass

        with tempfile.TemporaryDirectory(dir='/tmp') as directory, \
                patch.object(client.Relay, 'max_connections', 2, create=True), \
                client.Relay(directory + '/relay', HoldingHandler) as relay:
            runner = threading.Thread(target=relay.serve_forever)
            runner.start()
            peers = []
            try:
                for _ in range(2):
                    peer = socket.socket(socket.AF_UNIX)
                    peer.settimeout(1)
                    peer.connect(directory + '/relay')
                    peers.append(peer)
                self.assertTrue(ready.wait(1))
                with socket.socket(socket.AF_UNIX) as rejected:
                    rejected.settimeout(1)
                    rejected.connect(directory + '/relay')
                    self.assertEqual(rejected.recv(1), b'')
                self.assertEqual(len(started), 2)
                release.set()
                for peer in peers:
                    self.assertEqual(peer.recv(2), b'ok')
                    self.assertEqual(peer.recv(1), b'')
                deadline = time.monotonic() + 2
                while time.monotonic() < deadline:
                    with socket.socket(socket.AF_UNIX) as following:
                        following.settimeout(1)
                        following.connect(directory + '/relay')
                        if following.recv(2) == b'ok':
                            break
                    time.sleep(.01)
                else:
                    self.fail('Relay did not release completed connection slots')
            finally:
                release.set()
                for peer in peers:
                    peer.close()
                relay.shutdown()
                runner.join(timeout=3)

    def test_lost_daemon_never_relaunches_or_overwrites_recovery_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            record = root / "agt-mvp-ended.json"
            route = root / "agt-mvp-ended.route"
            record.write_text(json.dumps({"cwd": str(root.resolve()), "agent": "claude"}))
            route.write_text('{"port": 22222}')
            original = record.read_bytes(), route.read_bytes()
            with patch.dict(os.environ, {"AGT_ZMX_STATE": directory}), \
                    patch.object(host.shutil, "which", return_value="/bin/tool"), \
                    patch.object(host.subprocess, "check_output", return_value=""), \
                    patch.object(host.os, "execvpe") as execute:
                with self.assertRaisesRegex(ValueError, "preserve this record"):
                    host.attach("ended", directory, "claude", stage_route("ended", 33333))
                execute.assert_not_called()
            self.assertEqual((record.read_bytes(), route.read_bytes()), original)

    def test_scope_wraps_backend_creation_but_not_reattachment(self):
        original = Path.cwd()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            try:
                with patch.dict(os.environ, {"AGT_ZMX_STATE": str(root / "state")}), \
                        patch.object(host.shutil, "which", return_value="/bin/tool"), \
                        patch.object(host.os, "execvpe") as execute:
                    host.attach("scoped", directory, "shell", stage_route("scoped", 22222), user_scope=True)
                    binary, argv, env = execute.call_args[0]
                    self.assertEqual(binary, "systemd-run")
                    self.assertIn("--unit=agt-mvp-scoped.scope", argv)
                    self.assertEqual(env["XDG_RUNTIME_DIR"], f"/run/user/{os.getuid()}")
                    with patch.object(host.subprocess, "check_output", return_value="agt-mvp-scoped\n"):
                        host.attach("scoped", directory, "shell", stage_route("scoped", 22223), user_scope=True)
                    self.assertEqual(execute.call_args[0][0], "zmx")
                    # If the backend disappears after inventory, zmx can only
                    # execute false, never the agent launch callback.
                    self.assertEqual(execute.call_args[0][1], ["zmx", "attach", "agt-mvp-scoped", "false"])
            finally:
                os.chdir(original)

    def test_resume_requires_existing_transcript_and_stopped_process(self):
        identifier = "11111111-2222-3333-4444-555555555555"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with self.assertRaisesRegex(ValueError, "transcript not found"):
                host.validate_resume("claude", identifier, root)
            project = root / "projects" / "test"
            project.mkdir(parents=True)
            transcript = project / (identifier + ".jsonl")
            transcript.write_text('private test sentinel, never parsed')
            with self.assertRaisesRegex(ValueError, "cannot inspect conversation process metadata"):
                host.validate_resume("claude", identifier, root)
            (root / "sessions").write_text("not a directory")
            with self.assertRaisesRegex(ValueError, "cannot inspect conversation process metadata"):
                host.validate_resume("claude", identifier, root)
            (root / "sessions").unlink()
            (root / "sessions").mkdir()
            with patch.object(Path, "iterdir", side_effect=PermissionError):
                with self.assertRaisesRegex(ValueError, "cannot inspect conversation process metadata"):
                    host.validate_resume("claude", identifier, root)
            host.validate_resume("claude", identifier, root)
            metadata = root / "sessions" / "test.json"
            metadata.write_text(json.dumps({"sessionId": identifier, "pid": os.getpid()}))
            with self.assertRaisesRegex(ValueError, "live process"):
                host.validate_resume("claude", identifier, root)
            with patch.object(host.os, "kill", side_effect=ProcessLookupError):
                host.validate_resume("claude", identifier, root)
            for value in [None, "invalid", 0, -1]:
                metadata.write_text(json.dumps({"sessionId": identifier, "pid": value}))
                with self.assertRaisesRegex(ValueError, "invalid conversation process metadata"):
                    host.validate_resume("claude", identifier, root)
            metadata.write_text(json.dumps({"sessionId": identifier}))
            with self.assertRaisesRegex(ValueError, "invalid conversation process metadata"):
                host.validate_resume("claude", identifier, root)
            self.assertEqual(transcript.read_text(), 'private test sentinel, never parsed')
            for agent, value in [("shell", identifier), ("codex", identifier), ("claude", "../../other")]:
                with self.assertRaises(ValueError):
                    host.validate_resume(agent, value, root)

    def test_fresh_claude_identity_is_locked_and_existing_transcript_cannot_restart(self):
        original = Path.cwd()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            state = root / "state"
            config = root / "claude"
            try:
                with patch.dict(os.environ, {"AGT_ZMX_STATE": str(state), "CLAUDE_CONFIG_DIR": str(config)}), \
                        patch.object(host.shutil, "which", return_value="/bin/tool"), \
                        patch.object(host.os, "execvpe"):
                    host.attach("new", directory, "claude", stage_route("new", 22222))
                    record = json.loads((state / "agt-mvp-new.json").read_text())
                    identifier = record["conversation"]
                    def inspect_launch(binary, argv):
                        self.assertEqual(binary, "bash")
                        self.assertIn("--session-id " + identifier, argv[-1])
                        self.assertNotIn("exec bash", argv[-1])
                        with self.assertRaisesRegex(ValueError, "owns this conversation"):
                            host.resume_lock(identifier)
                        raise RuntimeError("fixture exec boundary")
                    with patch.object(host.os, "execvp", side_effect=inspect_launch):
                        with self.assertRaisesRegex(RuntimeError, "fixture exec boundary"):
                            host.launch("new")
                    project = config / "projects" / "fixture"
                    project.mkdir(parents=True)
                    (project / (identifier + ".jsonl")).write_text("fixture")
                    with patch.object(host.os, "execvp") as execute:
                        with self.assertRaisesRegex(ValueError, "already exists"):
                            host.launch("new")
                        execute.assert_not_called()
                    with patch.object(host.subprocess, "check_output", return_value="agt-mvp-new\n"):
                        host.attach("new", directory, "claude", stage_route("new", 22223))
                    self.assertEqual(json.loads((state / "agt-mvp-new.json").read_text()), record)
            finally:
                os.chdir(original)

    def test_resume_lock_survives_parent_handoff_and_releases_after_exit(self):
        identifier = "11111111-2222-3333-4444-555555555555"
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": directory}):
            lock = host.resume_lock(identifier)
            child = subprocess.Popen(["bash", "-c", "read -r value"], stdin=subprocess.PIPE,
                                     pass_fds=(lock.fileno(),))
            lock.close()
            try:
                with self.assertRaisesRegex(ValueError, "owns this conversation"):
                    host.resume_lock(identifier)
            finally:
                child.communicate(b"exit\n", timeout=5)
            host.resume_lock(identifier).close()

    def test_resume_lock_is_shared_across_backend_namespaces(self):
        identifier = "11111111-2222-3333-4444-555555555555"
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": directory}):
            with patch.dict(os.environ, {"AGT_ZMX_STATE": directory + "/first"}):
                lock = host.resume_lock(identifier)
            try:
                with patch.dict(os.environ, {"AGT_ZMX_STATE": directory + "/second"}):
                    with self.assertRaisesRegex(ValueError, "owns this conversation"):
                        host.resume_lock(identifier)
            finally:
                lock.close()
            host.resume_lock(identifier).close()

    def test_resume_lock_refuses_symlink_and_hardlink(self):
        identifier = "11111111-2222-3333-4444-555555555555"
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": directory}):
            root = Path(directory)
            target = root / "owner-file"
            target.write_text("untouched")
            target.chmod(0o600)
            locks = root / "agt-writer-locks"
            locks.mkdir(mode=0o700)
            path = locks / (identifier + ".lock")
            path.symlink_to(target)
            with self.assertRaises(OSError):
                host.resume_lock(identifier)
            path.unlink()
            os.link(target, path)
            with self.assertRaisesRegex(ValueError, "singly linked"):
                host.resume_lock(identifier)
            self.assertEqual(target.read_text(), "untouched")

    def test_terminal_recovery_contends_with_zmx_lock_before_starting_agent(self):
        identifier = "11111111-2222-3333-4444-555555555555"
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": directory}):
            lock = host.resume_lock(identifier)
            try:
                with patch.object(host.os, "execvp") as execute:
                    with self.assertRaisesRegex(ValueError, "owns this conversation"):
                        host.resume_terminal("claude", identifier, directory)
                    execute.assert_not_called()
            finally:
                lock.close()

    def test_simultaneous_launchers_have_one_owner_and_crash_releases_stale_file(self):
        identifier = "11111111-2222-3333-4444-555555555555"
        with tempfile.TemporaryDirectory() as directory:
            environment = dict(os.environ, CLAUDE_CONFIG_DIR=directory)
            code = '''import sys
sys.path.insert(0, sys.argv[1])
import host
try:
    lock = host.resume_lock(sys.argv[2])
except ValueError:
    print("busy", flush=True)
except OSError:
    import os
    from pathlib import Path
    root = Path(os.environ['CLAUDE_CONFIG_DIR'])
    print('fixture directory exists: ' + str(root.exists()), file=sys.stderr)
    print('lock directory exists: ' + str((root / 'agt-writer-locks').exists()), file=sys.stderr)
    raise
else:
    print("owned", flush=True)
    sys.stdin.readline()
'''
            children = [subprocess.Popen([sys.executable, "-c", code, str(SCRIPTS), identifier],
                                         env=environment, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                         stderr=subprocess.PIPE) for _ in range(2)]
            try:
                verdicts = []
                for child in children:
                    readable, _, _ = select.select([child.stdout], [], [], 5)
                    self.assertTrue(readable, "lock contender did not answer")
                    verdict = child.stdout.readline().strip()
                    if not verdict:
                        self.fail("lock contender failed: " + child.communicate(timeout=5)[1].decode())
                    verdicts.append(verdict)
                self.assertCountEqual(verdicts, [b"owned", b"busy"])
                winner = children[verdicts.index(b"owned")]
                winner.kill()  # Only this disposable fixture process.
                winner.wait(timeout=5)
                path = Path(directory) / "agt-writer-locks" / (identifier + ".lock")
                inode = path.stat().st_ino
                with patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": directory}):
                    host.resume_lock(identifier).close()
                self.assertEqual(path.stat().st_ino, inode, "recovery must not unlink lock files")
            finally:
                for child in children:
                    if child.poll() is None:
                        child.kill()
                    child.communicate(timeout=5)

    def test_terminal_recovery_rejects_picker_and_invalid_identity_without_launch(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": directory}):
            with patch.object(host.os, "execvp") as execute:
                for value in ["", "--continue", "friendly-name", "../../escape"]:
                    with self.assertRaises(ValueError):
                        host.resume_terminal("claude", value, directory)
                execute.assert_not_called()

    def test_terminal_recovery_real_process_holds_lock_and_preserves_exit_status(self):
        self.check_terminal_recovery_process(kill_parent=False)

    def test_surviving_agent_retains_lock_after_parent_crash(self):
        self.check_terminal_recovery_process(kill_parent=True)

    def check_terminal_recovery_process(self, kill_parent):
        identifier = "11111111-2222-3333-4444-555555555555"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            project = root / "projects" / "fixture"
            project.mkdir(parents=True)
            (project / (identifier + ".jsonl")).write_text("fixture; must not be read")
            (root / "sessions").mkdir()
            binary = root / "claude"
            binary.write_text('#!/bin/sh\nprintf ready > "$CLAUDE_CONFIG_DIR/ready"\nread -r answer\nexit 23\n')
            binary.chmod(0o700)
            environment = dict(os.environ, CLAUDE_CONFIG_DIR=directory,
                               PATH=directory + os.pathsep + os.environ["PATH"])
            code = "import sys; sys.path.insert(0, sys.argv[1]); import host; host.resume_terminal('claude', sys.argv[2], sys.argv[3])"
            process = subprocess.Popen([sys.executable, "-c", code, str(SCRIPTS), identifier, directory],
                                       env=environment, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                       stderr=subprocess.PIPE)
            try:
                deadline = time.monotonic() + 5
                while not (root / "ready").exists() and time.monotonic() < deadline:
                    if process.poll() is not None:
                        self.fail("fixture agent exited before readiness")
                    time.sleep(.01)
                self.assertTrue((root / "ready").exists())
                if kill_parent:
                    process.kill()  # Disposable launcher; fake agent keeps running.
                    process.wait(timeout=5)
                with patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": directory}):
                    with self.assertRaisesRegex(ValueError, "owns this conversation"):
                        host.resume_lock(identifier)
                process.communicate(b"exit\n", timeout=5)
                self.assertEqual(process.returncode, -9 if kill_parent else 23)
                with patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": directory}):
                    host.resume_lock(identifier).close()
            finally:
                if process.poll() is None:
                    process.communicate(b"exit\n", timeout=5)

    def test_resume_identity_survives_restore_and_ssh_transport(self):
        from argparse import Namespace
        args = Namespace(host="host", user="sancta", name="resume", agent="claude", cwd="/tmp",
                         remote_bin="agt-zmx-host", resume="11111111-2222-3333-4444-555555555555")
        self.assertEqual(client.attach_argv(args)[-2:], ["--resume", args.resume])
        command = shlex.split(client.ssh_command(args, "/tmp/socket", 22222)[-1])
        self.assertEqual(command[-2:], ["--resume", args.resume])

    def test_codex_profile_preserves_owner_files_and_requires_normal_hook_trust(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "config.toml").write_text('# owner configuration\n')
            (root / "auth.json").write_text('test credential sentinel')
            identifier = host.codex_profile("codex-test", root)
            path = root / (identifier + ".config.toml")
            parsed = tomllib.loads(path.read_text())
            self.assertIn("Stop", parsed["hooks"])
            self.assertNotIn("PermissionRequest", parsed["hooks"])
            self.assertNotIn("dangerously", path.read_text())
            self.assertEqual(host.codex_profile("codex-test", root), identifier)
            self.assertEqual((root / "config.toml").read_text(), '# owner configuration\n')
            self.assertEqual((root / "auth.json").read_text(), 'test credential sentinel')
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            path.write_text('# owner edit\n')
            with self.assertRaises(ValueError):
                host.codex_profile("codex-test", root)
            self.assertEqual(path.read_text(), '# owner edit\n')

    def test_backend_starts_in_requested_directory_not_ssh_callers_directory(self):
        original = Path.cwd()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            requested = root / "project"
            requested.mkdir()
            try:
                with patch.dict(os.environ, {"AGT_ZMX_STATE": str(root / "state"), "PWD": "/root"}), \
                        patch.object(host.shutil, "which", return_value="/bin/tool"), \
                        patch.object(host.os, "execvpe") as execute:
                    host.attach("cwd-test", str(requested), "shell", stage_route("cwd-test", 22222))
                    self.assertEqual(Path.cwd(), requested.resolve())
                    self.assertEqual(execute.call_args[0][2]["PWD"], str(requested.resolve()))
            finally:
                os.chdir(original)

    def test_picker_lists_live_sessions_only(self):
        self.assertEqual(client.picker_items([
            {"name": "gone", "cwd": "/tmp", "agent": "shell", "alive": False},
            {"name": "work", "cwd": "/tmp/project", "agent": "codex", "alive": True},
        ]), [{"id": "work", "label": "work · codex", "subtitle": "/tmp/project"}])
        with self.assertRaises(ValueError):
            client.picker_items([{"name": "bad\nrow", "cwd": "/tmp", "agent": "shell", "alive": True}])

    def test_picker_cancellation_creates_no_pane(self):
        from argparse import Namespace
        args = Namespace(host="host", user="", remote_bin="agt-zmx-host")
        records = [{"name": "work", "cwd": "/tmp", "agent": "shell", "alive": True}]
        with patch.object(client.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, json.dumps(records))), \
                patch.object(client, "agterm", return_value=subprocess.CompletedProcess([], 2, '{"result":"cancelled"}')) as ctl:
            self.assertEqual(client.open_session(args, pick=True), 0)
            self.assertEqual(ctl.call_count, 1)
            self.assertEqual(ctl.call_args[0][0][0], "pick")

    def test_login_style_python_argv_cannot_corrupt_restore_executable(self):
        args = self.gui_args()
        with patch.object(client.sys, "executable", "/nonexistent/-/nix/store/python3"):
            command = client.attach_argv(args)
        self.assertEqual(command[0], str(Path(sys.exec_prefix) / "bin/python3"))
        self.assertTrue(os.access(command[0], os.X_OK))

    def test_restore_pin_preserves_remote_identity_and_uses_current_pane(self):
        from argparse import Namespace
        args = Namespace(host="root@host", user="sancta", remote_bin="/nix/store/pkg/bin/agt-zmx-host",
                         name="work", cwd="/tmp/with ' quote", agent="claude")
        reply = subprocess.CompletedProcess([], 0, '{"ok":true,"result":{"pane":"right"}}')
        with patch.object(client, "agterm", return_value=reply) as ctl:
            client.pin_restore(args, "new-session", "new-pane")
            command = ctl.call_args[0][0]
            self.assertEqual(command[:2], ["session", "restore"])
            self.assertEqual(shlex.split(command[2]), client.attach_argv(args))
            self.assertEqual(command[command.index("--target") + 1], "new-session")
            self.assertEqual(command[command.index("--pane-id") + 1], "new-pane")
            self.assertNotIn("--open", shlex.split(command[2]))
        with patch.object(client, "agterm", return_value=subprocess.CompletedProcess([], 0, '{"ok":true}')):
            with self.assertRaises(ValueError):
                client.pin_restore(args, "new-session", "new-pane")

    def test_missing_inventory_is_read_only(self):
        with tempfile.TemporaryDirectory() as directory:
            missing = Path(directory) / "not-created"
            with patch.dict(os.environ, {"AGT_ZMX_STATE": str(missing)}):
                self.assertEqual(host.inventory(), [])
                self.assertFalse(missing.exists())

    def test_foreign_commands_targets_and_bad_states_rejected(self):
        for bad in [None, [], {"status": "completed", "target": "other"},
                    {"cmd": "session.type", "status": "idle"}, {"status": []},
                    {"status": "healthy"}]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                client.status_request(bad, "fixed-session", "fixed-pane")
        self.assertEqual(client.status_request({"status": "blocked"}, "s", "p"),
                         {"cmd": "session.status", "target": "s",
                          "args": {"status": "blocked", "paneID": "p"}})

    def test_shell_metacharacters_cannot_be_session_names(self):
        for name in ["../old", "x;touch pwned", "", "-old", "a\nb"]:
            with self.assertRaises(ValueError):
                host.session_name(name)

    def test_claude_hooks_are_session_scoped_and_do_not_request_approval_bypass(self):
        hooks = host.hooks("trial")["hooks"]
        self.assertIn("PermissionRequest", hooks)
        self.assertIn("Stop", hooks)
        for entries in hooks.values():
            command = shlex.split(entries[0]["hooks"][0]["command"])
            self.assertEqual(command[2:4], ["status", "trial"])
            self.assertNotIn("--dangerously-skip-permissions", command)

    def test_routing_changes_on_reattach(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"AGT_ZMX_STATE": directory}):
            listeners = []
            try:
                for _ in range(2):
                    listener = socket.socket()
                    listener.bind(("127.0.0.1", 0))
                    listener.listen()
                    listener.settimeout(1)
                    listeners.append(listener)
                    host.write_json(Path(directory) / "agt-mvp-test.route", {"port": listener.getsockname()[1], "token": FIXTURE_TOKEN})
                    host.status("test", "active")
                    connection, _ = listener.accept()
                    with connection:
                        self.assertEqual(json.loads(connection.recv(256)), {"token": FIXTURE_TOKEN, "payload": {"status": "active"}})
                listeners[0].settimeout(0.05)
                with self.assertRaises(socket.timeout):
                    listeners[0].accept()
            finally:
                for listener in listeners:
                    listener.close()

    def test_detached_status_is_nonfatal(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"AGT_ZMX_STATE": directory}):
            host.status("detached", "completed")

    def test_remote_arguments_survive_ssh_shell_quoting(self):
        from argparse import Namespace
        args = Namespace(name="trial", cwd="/tmp/project with ' quotes", agent="shell",
                         user="sancta", host="root@sancta-choir-1", remote_bin="agt-zmx-host")
        command = client.ssh_command(args, "/tmp/relay.sock", 22222)
        remote = shlex.split(command[-1])
        self.assertEqual(remote[:4], ["runuser", "-u", "sancta", "--"])
        self.assertEqual(remote[7], args.cwd)
        self.assertIn("ControlPath=none", command)
        self.assertIn("ForwardAgent=no", command)

    def test_relay_forwards_only_fixed_target_over_real_sockets(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as directory:
            agterm = socket.socket(socket.AF_UNIX)
            agterm.bind(directory + "/app")
            agterm.listen()
            agterm.settimeout(2)
            received = []
            def receive():
                connection, _ = agterm.accept()
                with connection:
                    received.append(json.loads(connection.recv(4096)))
                    connection.sendall(b'{"ok":true}\n')
            receiver = threading.Thread(target=receive)
            receiver.start()
            with client.Relay(directory + "/relay", client.StatusHandler) as relay:
                relay.target, relay.pane_id, relay.agterm_socket = "session-a", "pane-b", directory + "/app"
                relay.token = FIXTURE_TOKEN
                runner = threading.Thread(target=relay.serve_forever)
                runner.start()
                try:
                    with socket.socket(socket.AF_UNIX) as sender:
                        sender.connect(directory + "/relay")
                        sender.sendall((json.dumps({"token": FIXTURE_TOKEN, "payload": {"status": "blocked"}}) + "\n").encode())
                    receiver.join(3)
                    self.assertEqual(received[0]["target"], "session-a")
                    self.assertEqual(received[0]["args"]["paneID"], "pane-b")
                finally:
                    relay.shutdown()
                    runner.join()
                    agterm.close()

    def test_question_roundtrip_over_real_relay(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as directory:
            with client.Relay(directory + "/relay", client.StatusHandler) as relay:
                relay.target, relay.pane_id = "session-a", "pane-b"
                relay.token = FIXTURE_TOKEN
                relay.ui = ui.Bridge("unused", relay.target, relay.pane_id)
                requests = []
                def call(request):
                    requests.append(request)
                    if request["cmd"] == "version":
                        return {"app": {"version": "0.31.0"}}
                    if request["cmd"] == "ask.open":
                        return {"id": "owned"}
                    return {"ask": {"result": "answered", "id": "continue"}}
                runner = threading.Thread(target=relay.serve_forever)
                runner.start()
                try:
                    with patch.object(relay.ui, "call", side_effect=call):
                        with socket.socket(socket.AF_UNIX) as sender:
                            sender.settimeout(3)
                            sender.connect(directory + "/relay")
                            sender.sendall(json.dumps({"token": FIXTURE_TOKEN, "payload": dict(ui="ask", title="Continue?", buttons=[
                                dict(id="continue", label="Continue")])}).encode() + b"\n")
                            self.assertEqual(json.loads(sender.recv(4096)),
                                             dict(result="answered", id="continue"))
                    opened = next(r for r in requests if r["cmd"] == "ask.open")
                    self.assertEqual((opened["target"], opened["args"]["paneID"]),
                                     ("session-a", "pane-b"))
                finally:
                    relay.shutdown()
                    runner.join()

    # ── `sessions open`: one live writer per conversation ───────────────

    def test_open_refuses_outside_zmx_writer_and_names_it(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            fixture.process(100, 1, "bash", ["-bash"], tty=34818)
            fixture.process(101, 100, ".claude-unwrapp", ["claude", "--resume", CONVERSATION], tty=34818)
            execute, error = fixture.open()
            self.assertRegex(str(error), r"writer outside zmx.*\n  pid 101 tty pts/2 started \d{4}-\d\d-\d\d \d\d:\d\d:\d\d\nhint: ")
            execute.assert_not_called()
            self.assertEqual(fixture.records(), ["agt-mvp-sancta-main-owned-20260928.json"])

    def test_open_refuses_bare_resume_in_conversation_cwd_and_metadata_writer(self):
        for argv, metadata in [(["claude", "--resume"], False), (["claude", "-c"], False),
                               (["claude", "--resume", "search words"], False), (["claude"], True)]:
            with self.subTest(argv=argv), tempfile.TemporaryDirectory() as directory:
                fixture = OpenFixture(directory)
                fixture.process(101, 1, "claude", argv)
                if metadata:
                    fixture.metadata(101)
                execute, error = fixture.open()
                self.assertIn("pid 101", str(error))
                execute.assert_not_called()

    def test_open_main_exits_one_with_one_line_hint_for_outside_writer(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            fixture.process(101, 1, "claude", ["claude", f"--resume={CONVERSATION}"])
            stderr, real = io.StringIO(), sessions.processes
            with patch.dict(os.environ, fixture.environment()), \
                    patch.object(sys, "argv", ["sessions", "open", "sancta"]), \
                    patch.object(sys, "stderr", stderr), \
                    patch.object(sessions, "resolve", return_value="sancta-main-owned-20260928"), \
                    patch.object(sessions, "processes", side_effect=lambda root=None: real(fixture.proc)), \
                    patch.object(host, "inventory", return_value=[]), \
                    patch.object(sessions, "backend_pids", return_value={}), \
                    patch.object(sessions.os, "chdir"), \
                    patch.object(sessions.os, "execvpe") as execute:
                with self.assertRaises(SystemExit) as raised:
                    sessions.main()
            self.assertEqual(raised.exception.code, 1)
            self.assertEqual(len([line for line in stderr.getvalue().splitlines() if line.startswith("hint:")]), 1)
            self.assertIn("pid 101", stderr.getvalue())
            execute.assert_not_called()

    def test_open_attaches_to_live_backend_hosting_the_writer(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            fixture.process(200, 1, "zmx", ["zmx", "attach", "agt-mvp-sancta-open-1"])
            fixture.process(201, 200, "bash", ["bash", "-ic", "x"])
            fixture.process(202, 201, "python3", ["python3", "sessions.py", "resume"])
            fixture.process(203, 202, ".claude-unwrapp", ["claude", "--resume", CONVERSATION])
            fixture.metadata(203)
            execute, error = fixture.open([live("sancta-open-1"), live("sancta-other", OTHER_CONVERSATION)],
                                          owners={201: "sancta-open-1"})
            self.assertIsNone(error)
            execute.assert_called_once()
            self.assertEqual(execute.call_args.args[1], ["zmx", "attach", "agt-mvp-sancta-open-1", "false"])
            self.assertEqual(execute.call_args.args[2]["ZMX_DIR"], str(fixture.state / "sockets"))
            self.assertEqual(len(fixture.records()), 1)  # nothing new recorded

    def test_open_attaches_to_live_backend_before_its_agent_appears(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            execute, error = fixture.open([live("sancta-open-1")])
            self.assertIsNone(error)
            self.assertEqual(execute.call_args.args[1], ["zmx", "attach", "agt-mvp-sancta-open-1", "false"])

    def test_open_refuses_writer_in_unrecorded_zmx_and_ambiguous_backends(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            fixture.process(200, 1, "zmx", ["zmx", "attach", "elsewhere"])
            fixture.process(201, 200, "claude", ["claude", "--resume", CONVERSATION])
            execute, error = fixture.open([live("sancta-open-1")])
            self.assertRegex(str(error), "pid 201 .*not a recorded live backend")
            execute.assert_not_called()
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            execute, error = fixture.open([live("sancta-a"), live("sancta-b")])
            self.assertRegex(str(error), "several live backends.*sancta-a, sancta-b")
            execute.assert_not_called()

    def test_open_starts_exactly_one_backend_via_guarded_resume_when_nothing_runs(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            # Negative arm: none of these is a writer for this conversation.
            fixture.process(101, 1, "claude", ["claude", "--resume", OTHER_CONVERSATION])
            fixture.process(102, 1, "claude", ["claude", "--resume"], cwd="/tmp")
            fixture.process(103, 1, "grep", ["grep", "--resume", CONVERSATION])
            fixture.process(104, 1, "claude", ["claude"])
            fixture.metadata(104, OTHER_CONVERSATION)
            execute, error = fixture.open([{**live("sancta-main-owned-20260928"), "alive": False}])
            self.assertIsNone(error)
            execute.assert_called_once()
            binary, argv, environment = execute.call_args.args
            name = next(record for record in fixture.records() if "-open-" in record)
            qualified = name.removesuffix(".json")
            self.assertRegex(qualified, r"^agt-mvp-sancta-open-\d{8}-\d{6}$")
            self.assertEqual(binary, "systemd-run")
            self.assertIn(f"--unit={qualified}.scope", argv)
            separator = argv.index("--")
            self.assertEqual(argv[separator + 1:separator + 4], ["zmx", "attach", qualified])
            self.assertEqual(argv[separator + 4], sys.executable)
            self.assertEqual(Path(argv[separator + 5]).name, "sessions.py")
            self.assertEqual(argv[separator + 6:], ["resume", "--cwd", str(fixture.home), "claude", CONVERSATION])
            self.assertEqual(environment["XDG_RUNTIME_DIR"], f"/run/user/{os.getuid()}")
            self.assertEqual(json.loads((fixture.state / name).read_text()),
                             {"cwd": str(fixture.home), "agent": "claude", "resume": CONVERSATION, "user_scope": True})
            self.assertEqual(len(fixture.records()), 2)

    def test_open_resume_failure_is_reported_once_and_starts_nothing(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            (fixture.config / "projects" / "p" / (CONVERSATION + ".jsonl")).unlink()
            execute, error = fixture.open()
            self.assertIn("transcript not found", str(error))
            execute.assert_not_called()
            self.assertEqual(len(fixture.records()), 1)
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            with patch.dict(os.environ, fixture.environment()):
                held = host.resume_lock(CONVERSATION)  # a cooperating launcher owns it
            try:
                execute, error = fixture.open()
            finally:
                held.close()
            self.assertIn("owns this conversation", str(error))
            execute.assert_not_called()
            self.assertEqual(len(fixture.records()), 1)
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            with patch.object(sessions.os, "execvpe", side_effect=OSError("systemd-run missing")) as execute, \
                    patch.dict(os.environ, fixture.environment()), \
                    patch.object(sessions, "resolve", return_value="sancta-main-owned-20260928"), \
                    patch.object(host, "inventory", return_value=[]), \
                    patch.object(sessions.os, "chdir"):
                with self.assertRaisesRegex(OSError, "systemd-run missing"):
                    sessions.open_conversation("sancta", proc_root=fixture.proc)
            self.assertEqual(execute.call_count, 1)  # no retry loop

    def test_open_second_opener_during_a_start_attaches_instead_of_starting(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            first, error = fixture.open()
            self.assertIsNone(error)
            self.assertEqual(first.call_args.args[0], "systemd-run")
            started = next(record for record in fixture.records() if "-open-" in record)
            name = started.removeprefix("agt-mvp-").removesuffix(".json")
            # The backend is not live yet on the first look, then it is.
            answers = iter([[], [], [live(name)]])
            second, error = fixture.open(lambda: next(answers, [live(name)]))
            self.assertIsNone(error)
            second.assert_called_once()
            self.assertEqual(second.call_args.args[1], ["zmx", "attach", "agt-mvp-" + name, "false"])
            self.assertEqual(len(fixture.records()), 2)  # still exactly one started

    def test_open_start_that_never_goes_live_is_not_restarted_within_the_window(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            fixture.open()
            with patch.object(sessions, "START_POLL", 0):
                execute, error = fixture.open()
            self.assertRegex(str(error), "start began under a minute ago.*starting nothing")
            execute.assert_not_called()
            self.assertEqual(len(fixture.records()), 2)

    def test_open_waits_for_opener_lock_and_gives_up_without_starting(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            with (fixture.state / f"open-{CONVERSATION}.lock").open("a") as other:
                fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with patch.object(sessions, "OPEN_WAIT", 0):
                    execute, error = fixture.open()
            self.assertIn("another opener", str(error))
            execute.assert_not_called()
            self.assertEqual(len(fixture.records()), 1)

    def test_open_requires_a_resumable_alias_record(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = OpenFixture(directory)
            (fixture.state / "agt-mvp-sancta-main-owned-20260928.json").unlink()
            execute, error = fixture.open()
            self.assertIn("no backend record", str(error))
            (fixture.state / "agt-mvp-sancta-main-owned-20260928.json").write_text(
                json.dumps({"cwd": "/", "agent": "shell"}))
            execute, error = fixture.open()
            self.assertIn("not a resumable Claude conversation", str(error))
            execute.assert_not_called()

    def test_open_reads_the_real_proc_table_and_zmx_list_format(self):
        table = sessions.processes()
        me = table[os.getpid()]
        self.assertEqual(me["ppid"], os.getppid())
        self.assertTrue(me["argv"])
        self.assertEqual(me["cwd"], os.getcwd())
        self.assertEqual(sessions.tty_name(34818), "pts/2")
        self.assertEqual(sessions.tty_name(0), "?")
        output = "  name=agt-mvp-sancta-open-1\tpid=201\tclients=0\tcreated=1\n  name=foreign\tpid=9\nno sessions found\n"
        with patch.object(sessions.subprocess, "check_output", return_value=output):
            self.assertEqual(sessions.backend_pids({}), {201: "sancta-open-1"})


@unittest.skipUnless(os.environ.get("AGT_ZMX_TEST_BINARY"), "set AGT_ZMX_TEST_BINARY for real PTY acceptance")
class LiveZmxTests(unittest.TestCase):
    def test_shell_pid_survives_client_loss_and_reattach(self):
        binary = os.environ["AGT_ZMX_TEST_BINARY"]
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="zmx-test-") as directory:
            root = Path(directory)
            (root / "bin").mkdir()
            (root / "bin/zmx").symlink_to(binary)
            environment = dict(os.environ, AGT_ZMX_STATE=str(root / "state"),
                               PATH=str(root / "bin") + os.pathsep + os.environ["PATH"],
                               ZMX_DIR=str(root / "state/sockets"), TERM="xterm-256color")
            environment.pop("ZMX_SESSION", None)
            environment.pop("ZMX_SESSION_PREFIX", None)
            argv = [sys.executable, str(SCRIPTS / "host.py"), "attach", "acceptance", directory,
                    "--agent", "shell", "--port", "22222"]
            processes, masters = [], []
            def start():
                with patch.dict(os.environ, environment):
                    stage_route("acceptance", 22222)
                master, slave = pty.openpty()
                process = subprocess.Popen(argv, env=environment, stdin=slave, stdout=slave, stderr=slave,
                                           start_new_session=True)
                os.close(slave)
                processes.append(process)
                masters.append(master)
                return master
            def wait_file(path, master):
                deadline = time.monotonic() + 8
                while time.monotonic() < deadline:
                    # The shell creates the file before it writes the line.
                    text = path.read_text() if path.exists() else ""
                    if text.endswith("\n"):
                        return text.strip()
                    if select.select([master], [], [], 0.1)[0]:
                        try:
                            os.read(master, 65536)
                        except OSError:
                            break
                self.fail("test shell did not write its PID")
            try:
                first = start()
                time.sleep(0.5)
                os.write(first, b'echo $$ > before.pid\r')
                before = wait_file(root / "before.pid", first)
                processes[0].terminate()
                processes[0].wait(timeout=5)
                second = start()
                time.sleep(0.5)
                os.write(second, b'echo $$ > after.pid\r')
                after = wait_file(root / "after.pid", second)
                self.assertEqual(before, after)
                # Different cwd with the same name must not hijack the live session.
                wrong = argv.copy()
                wrong[4] = "/tmp"
                rejected = subprocess.run(wrong, env=environment, capture_output=True, text=True, timeout=5)
                self.assertNotEqual(rejected.returncode, 0)
                self.assertIn("different directory or agent", rejected.stderr)
            finally:
                # This dedicated socket directory contains only this test's daemon.
                subprocess.run([binary, "kill", "agt-mvp-acceptance"], env=environment,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
                for process in processes:
                    if process.poll() is None:
                        process.terminate()
                        process.wait(timeout=5)
                for master in masters:
                    os.close(master)


if __name__ == "__main__":
    unittest.main()

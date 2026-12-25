"""Fixture-driven tests for the `sessions` rule of modules/services/soc-vigil-alarms.py.

The rule pages on every Tailscale-SSH session on choir that was not declared
beforehand through the diag account's `expect` verb. Its input is journald JSON
(`journalctl -o json`) for tailscaled.service and the `choir-diag` tag.

The tailscaled messages below copy the exact structure that Tailscale 1.104.7
wrote on choir on 2026-12-25 (read through diag), with names and addresses
replaced:
    ssh-session(sess-<UTC stamp>-<hex>): handling new SSH connection from <ts_user> (<ip>) to ssh-user "<user>"
    audit: SSH login: user=<user> uid=<n> from=<ip> ts_user=<ts_user> node=<fqdn>.
    ssh-session(sess-...): Session complete
Every arm is driven both ways.

Run: python3 tests/test_soc_sessions.py
"""
import importlib.util
import json
import os
import shutil
import tempfile
import unittest
import unittest.mock

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.environ.get(
    "SOC_VIGIL_ALARMS",
    os.path.join(HERE, "..", "modules", "services", "soc-vigil-alarms.py"),
)
_spec = importlib.util.spec_from_file_location("soc_vigil_alarms", SCRIPT)
sva = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sva)

DIAG_UID = "990"
T0 = 1798185600  # 2026-12-25T00:00:00Z
TS_USER = "owner@example"
NODE = "mac.example-tailnet.ts.net."
IP = "100.64.0.9"


def at(seconds):
    return str((T0 + seconds) * 1_000_000)


def ts(seconds, message):
    return {"__REALTIME_TIMESTAMP": at(seconds), "_SYSTEMD_UNIT": "tailscaled.service",
            "SYSLOG_IDENTIFIER": "tailscaled", "_UID": "0", "MESSAGE": message}


def session(seconds, user="root", sid=None, done_after=None, uid="0", ip=IP):
    sid = sid or f"sess-20261225T{seconds:06d}-{seconds:010x}"
    out = [
        ts(seconds, f'ssh-session({sid}): handling new SSH connection from {TS_USER} ({ip}) to ssh-user "{user}"'),
        ts(seconds, f'ssh-session({sid}): access granted to {TS_USER} as ssh-user "{user}"'),
        ts(seconds, f"audit: SSH login: user={user} uid={uid} from={ip} ts_user={TS_USER} node={NODE}"),
    ]
    if done_after is not None:
        out.append(ts(seconds + done_after, f"ssh-session({sid}): Session complete"))
    return out


def expect(seconds, minutes, reason="deploy", uid=DIAG_UID, ident="choir-diag", message=None):
    return {"__REALTIME_TIMESTAMP": at(seconds), "SYSLOG_IDENTIFIER": ident, "_UID": uid,
            "_COMM": "logger", "MESSAGE": message or f"expect {minutes} {reason}"}


def scan(*groups, now=None):
    entries = []
    for g in groups:
        entries += g if isinstance(g, list) else [g]
    entries.sort(key=lambda e: int(e["__REALTIME_TIMESTAMP"]))
    return sva.sessions_scan(entries, diag_uid=DIAG_UID, now=now or T0 + 86000)


class Undeclared(unittest.TestCase):
    def test_root_session_without_declaration_is_a_hit(self):
        r = scan(session(100))
        self.assertEqual(r["errors"], [])
        self.assertEqual(len(r["hits"]), 1)
        self.assertEqual(r["hits"][0]["user"], "root")
        self.assertEqual(r["hits"][0]["node"], NODE)
        self.assertEqual(r["hits"][0]["kind"], "undeclared-session")

    def test_any_account_counts_not_only_root(self):
        r = scan(session(100, user="newaccount", uid="1234"))
        self.assertEqual([h["user"] for h in r["hits"]], ["newaccount"])

    def test_no_session_no_hit(self):
        r = scan([ts(5, "magicsock: home is now derp-1 (nue)")])
        self.assertEqual((r["hits"], r["errors"], r["declared"]), ([], [], []))


class Declared(unittest.TestCase):
    def test_session_inside_declaration_is_quiet_but_reported(self):
        r = scan(expect(50, 30, "deploy"), session(100, done_after=40))
        self.assertEqual(r["hits"], [])
        self.assertEqual(len(r["declared"]), 1)
        d = r["declared"][0]
        self.assertEqual((d["reason"], d["user"], d["node"]), ("deploy", "root", NODE))
        self.assertEqual(d["end"], T0 + 140)

    def test_declaration_used_twice_reports_both_sessions(self):
        r = scan(expect(50, 30), session(100, done_after=5), session(200, done_after=5))
        self.assertEqual(r["hits"], [])
        self.assertEqual(len(r["declared"]), 2)

    def test_unused_declaration_reports_nothing(self):
        r = scan(expect(50, 30))
        self.assertEqual((r["hits"], r["declared"]), ([], []))

    def test_session_after_expiry_is_a_hit(self):
        r = scan(expect(50, 1), session(50 + 61))
        self.assertEqual(len(r["hits"]), 1)

    def test_session_before_declaration_is_a_hit(self):
        r = scan(session(40), expect(50, 30))
        self.assertEqual(len(r["hits"]), 1)


class DeclarationLimits(unittest.TestCase):
    def test_more_than_sixty_minutes_is_not_a_declaration(self):
        r = scan(expect(50, 61), session(100))
        self.assertEqual(len(r["hits"]), 1)

    def test_second_declaration_while_one_is_open_is_refused(self):
        r = scan(expect(50, 30, "a"), expect(60, 30, "b"))
        self.assertEqual([x["reason"] for x in r["refused"]], ["b"])

    def test_fourth_declaration_of_the_day_pages(self):
        r = scan(expect(0, 1), expect(100, 1), expect(200, 1), expect(300, 1), session(310))
        kinds = sorted(h["kind"] for h in r["hits"])
        self.assertEqual(kinds, ["over-limit-declaration", "undeclared-session"])

    def test_third_declaration_of_the_day_is_fine(self):
        r = scan(expect(0, 1), expect(100, 1), expect(200, 1), session(210))
        self.assertEqual(r["hits"], [])
        self.assertEqual(len(r["declared"]), 1)

    def test_declaration_from_another_account_is_ignored(self):
        r = scan(expect(50, 30, uid="1000"), session(100))
        self.assertEqual(len(r["hits"]), 1)

    def test_declaration_under_another_tag_is_ignored(self):
        r = scan(expect(50, 30, ident="logger"), session(100))
        self.assertEqual(len(r["hits"]), 1)

    def test_minutes_with_a_leading_zero_are_not_a_declaration(self):
        r = scan(expect(50, 30, message="expect 05 deploy"), session(100))
        self.assertEqual(len(r["hits"]), 1)

    def test_malformed_expect_is_ignored(self):
        r = scan(expect(50, 30, message="expect 30 two words"), session(100))
        self.assertEqual(len(r["hits"]), 1)


class FormatDrift(unittest.TestCase):
    def test_changed_audit_wording_is_an_evaluator_error(self):
        lines = session(100)
        lines[2] = ts(100, lines[2]["MESSAGE"].replace("SSH login", "SSH session"))
        r = scan(lines)
        self.assertTrue(r["errors"], "a changed audit line must not pass quietly")

    def test_connection_without_audit_line_is_an_evaluator_error(self):
        r = scan(session(100)[:2])
        self.assertTrue(r["errors"])

    def test_audit_line_without_connection_is_an_evaluator_error(self):
        r = scan(session(100)[2:])
        self.assertTrue(r["errors"])

    def test_unparseable_audit_line_is_an_evaluator_error(self):
        r = scan([ts(100, "audit: SSH login: something else entirely")])
        self.assertTrue(r["errors"])


KNOWN = (f"sancta:{NODE}:{TS_USER}",)


def scan_known(*groups):
    entries = []
    for g in groups:
        entries += g if isinstance(g, list) else [g]
    entries.sort(key=lambda e: int(e["__REALTIME_TIMESTAMP"]))
    return sva.sessions_scan(entries, diag_uid=DIAG_UID, now=T0 + 86000, known=KNOWN)


class KnownCase(unittest.TestCase):
    def test_known_account_node_and_identity_is_quiet_but_reported(self):
        r = scan_known(session(100, user="sancta", uid="993"))
        self.assertEqual(r["hits"], [])
        self.assertEqual([d["reason"] for d in r["declared"]], ["known"])

    def test_known_account_from_another_node_is_a_hit(self):
        lines = session(100, user="sancta", uid="993")
        lines[2] = ts(100, lines[2]["MESSAGE"].replace(NODE, "other.example-tailnet.ts.net."))
        self.assertEqual(len(scan_known(lines)["hits"]), 1)

    def test_known_case_never_covers_root(self):
        self.assertEqual(len(scan_known(session(100, user="root"))["hits"]), 1)


def journal_lines(*groups):
    out = []
    for g in groups:
        out += g if isinstance(g, list) else [g]
    return "".join(json.dumps(e) + "\n" for e in out)


class Runner(unittest.TestCase):
    """cmd_sessions end to end with a fake journalctl (a script that prints a fixture)."""

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.state = os.path.join(self.d, "state")
        os.mkdir(self.state)
        self.fixture = os.path.join(self.d, "journal.json")
        self.fake = os.path.join(self.d, "journalctl")
        self.args_log = os.path.join(self.d, "args")
        with open(self.fake, "w") as f:
            f.write(f"#!/bin/sh\nprintf '%s\\n' \"$@\" > {self.args_log}\n"
                    f"[ -e {self.d}/fail ] && {{ echo boom >&2; exit 1; }}\ncat {self.fixture}\n")
        os.chmod(self.fake, 0o755)
        self.write()

    def tearDown(self):
        shutil.rmtree(self.d)

    def write(self, *groups):
        with open(self.fixture, "w") as f:
            f.write(journal_lines(*groups))

    def run_at(self, seconds, *extra):
        argv = ["sessions", "--journalctl", self.fake, "--state-dir", self.state,
                "--diag-uid", DIAG_UID, "--hold", "900", "--now", str(T0 + seconds), *extra]
        return sva.main(argv)

    def declared_lines(self):
        path = os.path.join(self.state, "sessions-declared.jsonl")
        if not os.path.exists(path):
            return []
        return [json.loads(x) for x in open(path)]

    def test_first_run_takes_a_baseline_and_pages_nothing_old(self):
        self.write(session(100))
        self.assertEqual(self.run_at(200), 0)

    def test_new_undeclared_session_after_baseline_is_exit_1(self):
        self.assertEqual(self.run_at(200), 0)
        self.write(session(250))
        self.assertEqual(self.run_at(500), 1)

    def test_hit_is_held_then_clears(self):
        self.run_at(200)
        self.write(session(250))
        self.assertEqual(self.run_at(500), 1)
        self.assertEqual(self.run_at(800), 1)
        self.assertEqual(self.run_at(250 + 901), 0)

    def test_session_already_seen_does_not_hit_again(self):
        self.run_at(200)
        self.write(session(250))
        self.run_at(500)
        self.assertEqual(self.run_at(250 + 2000), 0)

    def test_journalctl_failure_is_exit_2(self):
        self.run_at(200)
        open(os.path.join(self.d, "fail"), "w").close()
        self.assertEqual(self.run_at(500), 2)

    def test_format_drift_is_exit_2(self):
        self.run_at(200)
        self.write(session(250)[:2])
        self.assertEqual(self.run_at(500), 2)

    def test_declared_session_is_exit_0_and_written_once(self):
        self.run_at(200)
        self.write(expect(240, 30, "deploy"), session(250, done_after=30))
        self.assertEqual(self.run_at(500), 0)
        self.assertEqual(self.run_at(800), 0)
        lines = self.declared_lines()
        self.assertEqual([(x["reason"], x["user"], x["end"]) for x in lines], [("deploy", "root", T0 + 280)])

    def test_known_case_flag(self):
        self.run_at(200)
        self.write(session(250, user="sancta", uid="993"))
        self.assertEqual(self.run_at(500, "--known", KNOWN[0]), 0)
        self.assertEqual([x["reason"] for x in self.declared_lines()], ["known"])

    def test_same_second_hit_found_late_pages(self):
        self.run_at(200)
        self.write(session(250, sid="sess-a"))
        self.run_at(251)
        self.write(session(250, sid="sess-a"), session(250, sid="sess-b", ip="100.64.0.10"))
        self.assertEqual(self.run_at(300), 1)
        judged = json.load(open(os.path.join(self.state, "sessions.judged")))
        self.assertEqual(sorted(judged), ["sess-a", "sess-b"])

    def test_over_limit_declaration_pages_through_the_runner(self):
        self.run_at(200)
        self.write(expect(300, 1), expect(400, 1), expect(500, 1), expect(600, 1))
        self.assertEqual(self.run_at(700), 1)

    def test_reads_only_tailscaled_and_choir_diag_with_a_lookback(self):
        self.run_at(200)
        args = open(self.args_log).read().split("\n")
        self.assertIn("_SYSTEMD_UNIT=tailscaled.service", args)
        self.assertIn("SYSLOG_IDENTIFIER=choir-diag", args)
        self.assertIn("+", args)
        since = [x for x in args if x.startswith("--since=@")]
        self.assertEqual(len(since), 1)
        self.assertLessEqual(int(since[0].split("@")[1]), T0 + 200 - 3600)


class StampAndUser(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.d)

    def stamp(self, code, status):
        env = {"EXIT_CODE": code, "EXIT_STATUS": status}
        with unittest.mock.patch.dict(os.environ, env):
            return sva.main(["sessions-stamp", "--state-dir", self.d])

    def mtime(self, name):
        return os.stat(os.path.join(self.d, name)).st_mtime

    def test_clean_run_greens_both(self):
        self.assertEqual(self.stamp("exited", "0"), 0)
        self.assertGreater(self.mtime("sessions-hits-clean"), 1)
        self.assertGreater(self.mtime("sessions-clean"), 1)

    def test_hit_reds_hits_and_greens_health(self):
        self.stamp("exited", "1")
        self.assertEqual(self.mtime("sessions-hits-clean"), 1)
        self.assertGreater(self.mtime("sessions-clean"), 1)

    def test_evaluator_error_leaves_health_to_go_stale(self):
        self.stamp("exited", "0")
        before = self.mtime("sessions-clean")
        os.utime(os.path.join(self.d, "sessions-clean"), (before - 3600, before - 3600))
        self.stamp("exited", "2")
        self.assertEqual(self.mtime("sessions-clean"), before - 3600)

    def test_missing_hit_stamp_is_repaired_red(self):
        self.stamp("killed", "TERM")
        self.assertEqual(self.mtime("sessions-hits-clean"), 1)

    def test_diag_user_resolves_to_its_uid(self):
        fake = type("P", (), {"pw_uid": 1002})()
        with unittest.mock.patch.object(sva.pwd, "getpwnam", return_value=fake):
            self.assertEqual(sva.resolve_diag_uid(None, "diag"), "1002")
        self.assertEqual(sva.resolve_diag_uid("990", None), "990")
        with self.assertRaises(RuntimeError):
            sva.resolve_diag_uid(None, None)


if __name__ == "__main__":
    unittest.main(verbosity=2)

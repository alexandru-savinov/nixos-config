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
import sys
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
T0 = 1798185600  # 2026-12-25T08:00:00Z
TS_USER = "owner@example"
NODE = "mac.example-tailnet.ts.net."
IP = "100.64.0.9"


def at(seconds):
    return str(int((T0 + seconds) * 1_000_000))


def ts(seconds, message, sender="0", transport="stdout"):
    # tailscaled itself writes to its stdout stream as root; journald stamps
    # _UID and _TRANSPORT from the sender, which no client can set.
    return {"__REALTIME_TIMESTAMP": at(seconds), "_SYSTEMD_UNIT": "tailscaled.service",
            "SYSLOG_IDENTIFIER": "tailscaled", "_UID": sender, "_TRANSPORT": transport, "MESSAGE": message}


def session(seconds, user="root", sid=None, done_after=None, uid="0", ip=IP, node=NODE,
            sender="0", transport="stdout"):
    sid = sid or f"sess-20261225T{seconds:06d}-{seconds:010x}"
    out = [
        ts(seconds, f'ssh-session({sid}): handling new SSH connection from {TS_USER} ({ip}) to ssh-user "{user}"',
           sender, transport),
        ts(seconds, f'ssh-session({sid}): access granted to {TS_USER} as ssh-user "{user}"', sender, transport),
        ts(seconds, f"audit: SSH login: user={user} uid={uid} from={ip} ts_user={TS_USER} node={node}",
           sender, transport),
    ]
    if done_after is not None:
        out.append(ts(seconds + done_after, f"ssh-session({sid}): Session complete", sender, transport))
    return out


def expect(seconds, minutes, reason="deploy", uid=DIAG_UID, ident="choir-diag", message=None):
    return {"__REALTIME_TIMESTAMP": at(seconds), "SYSLOG_IDENTIFIER": ident, "_UID": uid,
            "_COMM": "logger", "MESSAGE": message or f"expect {minutes} {reason}"}


DECLARER = f"{NODE}:{TS_USER}"  # the node and identity a declaration may cover


def scan(*groups, now=None, declarer=(DECLARER,)):
    entries = []
    for g in groups:
        entries += g if isinstance(g, list) else [g]
    entries.sort(key=lambda e: int(e["__REALTIME_TIMESTAMP"]))
    return sva.sessions_scan(entries, diag_uid=DIAG_UID, now=now or T0 + 86000, declarer=declarer)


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

    def test_a_line_end_after_a_good_declaration_is_malformed(self):
        r = scan(expect(50, 30, message="expect 30 deploy\n"), session(100))
        self.assertEqual((len(r["hits"]), r["declared"], len(r["refused"])), (1, [], 1))


class TrustedSender(unittest.TestCase):
    """Only tailscaled's own stdout stream, sent as root, is read as tailscaled."""

    def test_session_lines_logged_by_a_non_root_process_in_the_unit_are_ignored(self):
        r = scan(session(100, sender="1000", transport="syslog"))
        self.assertEqual((r["hits"], r["errors"], r["declared"]), ([], [], []))

    def test_session_lines_logged_through_syslog_by_root_are_ignored(self):
        r = scan(session(100, sender="0", transport="syslog"))
        self.assertEqual((r["hits"], r["errors"]), ([], []))

    def test_unreadable_lines_from_an_untrusted_sender_are_not_errors(self):
        r = scan([ts(100, None, sender="1000", transport="syslog"),
                  ts(101, "audit: SSH login: garbage", sender="1000", transport="journal")])
        self.assertEqual(r["errors"], [])

    def test_genuine_lines_still_count(self):
        self.assertEqual(len(scan(session(100))["hits"]), 1)


class DeclarationScope(unittest.TestCase):
    def test_declaration_does_not_cover_a_session_from_another_node(self):
        r = scan(expect(50, 30), session(100, node="other.example-tailnet.ts.net."))
        self.assertEqual(len(r["hits"]), 1)

    def test_declaration_covers_nothing_without_a_declarer(self):
        r = scan(expect(50, 30), session(100), declarer=())
        self.assertEqual(len(r["hits"]), 1)


class FormatDrift(unittest.TestCase):
    def test_null_or_array_message_from_tailscaled_is_an_error(self):
        for value in (None, [104, 105]):
            r = scan([ts(100, value)])
            self.assertTrue(r["errors"], value)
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


AUDIT_FORMAT = "audit: SSH login: user=%s uid=%s from=%s ts_user=%s node=%s"
CONN_FORMAT = 'ssh-session(%s): handling new SSH connection from %s (%s) to ssh-user %q'


def notice(seconds, fmt=AUDIT_FORMAT, dropped=None):
    """tailscaled's own notice about dropped lines, without or with a count."""
    text = '[RATELIMIT] format("%s")' % fmt.replace('"', '\\"')
    return [ts(seconds, text if dropped is None else f"{text} ({dropped} dropped)")]


def without(lines, part):
    return [e for e in lines if part not in e["MESSAGE"]]


def partly_logged(user="root", start=0):
    """One whole login, then three logins of which two lost their audit line."""
    return (session(start, sid="kept", user=user) + notice(start + 1)
            + without(session(start + 10, sid="lost1", user=user), "audit:")
            + without(session(start + 10, sid="lost2", user=user), "audit:")
            + notice(start + 11, dropped=2) + session(start + 11, sid="after", user=user))


def uncertain(r):
    return [e for e in r["errors"] if e.get("uncertain")]


class RateLimited(unittest.TestCase):
    """tailscaled can drop its own lines. What is left must never be
    completed by a guess: a login is judged by its own lines or is an error."""

    def test_dropped_lines_are_an_error_with_the_count(self):
        r = scan(partly_logged())
        self.assertTrue(any("rate limit" in e["msg"] and "2 dropped" in e["msg"] for e in r["errors"]), r["errors"])
        self.assertFalse(any("unreadable" in e["msg"] for e in r["errors"]), r["errors"])

    def test_no_login_borrows_an_audit_line(self):
        r = scan(partly_logged())
        named = {x["sid"] for x in r["hits"] + r["declared"]}
        self.assertEqual(named, {"kept"}, "the login before the gap is certain, the three around it are not")
        self.assertEqual(len(uncertain(r)), 3)

    def test_an_uncertain_login_that_is_not_root_is_an_error_too(self):
        u = uncertain(scan(partly_logged(user="alice")))
        self.assertEqual([e["root"] for e in u], [False] * 3)
        self.assertEqual([e["root"] for e in uncertain(scan(partly_logged()))], [True] * 3)

    def test_a_declaration_does_not_quiet_uncertain_logins(self):
        r = scan([expect(-5, 30)], partly_logged())
        self.assertEqual({d["sid"] for d in r["declared"]}, {"kept"})
        self.assertEqual(len(uncertain(r)), 3)

    def test_a_later_whole_login_that_carries_the_count_is_judged(self):
        # The count comes with the next login, which can be hours later. Its
        # own two lines are complete, so it is a normal hit.
        r = scan(notice(1), notice(7200, dropped=4), session(7200, sid="later"))
        self.assertEqual([h["sid"] for h in r["hits"]], ["later"])
        self.assertEqual(uncertain(r), [])
        self.assertTrue(any("4 dropped" in e["msg"] for e in r["errors"]))

    def test_dropped_connection_lines_leave_audit_lines_uncertain(self):
        r = scan(notice(0, CONN_FORMAT), without(session(1, sid="x"), "handling new"), notice(2, CONN_FORMAT, 1))
        self.assertEqual(r["hits"], [])
        self.assertEqual(len(uncertain(r)), 1)

    def test_equal_counts_prove_nothing_while_both_formats_are_dropped(self):
        # One login lost its audit line, another its connection line: one of
        # each is left and they must not be joined.
        lines = (without(session(1, sid="a"), "audit:"), without(session(1, sid="b"), "handling new"))
        r = scan(notice(0), notice(0, CONN_FORMAT), *lines, notice(2, dropped=1), notice(2, CONN_FORMAT, 1))
        self.assertEqual(r["hits"], [])
        self.assertTrue(uncertain(r))
        # The same while neither format has been logged again yet, and when
        # the start of the dropping lies before what was read.
        for part in ((notice(0), notice(0, CONN_FORMAT), *lines),
                     (*lines, notice(2, dropped=1), notice(2, CONN_FORMAT, 1))):
            r = scan(*part)
            self.assertEqual(r["hits"], [])
            self.assertTrue(uncertain(r))

    def test_audit_lines_that_disagree_are_not_assigned(self):
        r = scan(session(0, sid="a"), session(0, sid="b", node="other.example-tailnet.ts.net."))
        self.assertEqual(r["hits"], [])
        self.assertEqual(len(uncertain(r)), 2)

    def test_two_whole_logins_together_are_both_judged(self):
        r = scan(session(0, sid="a"), session(0, sid="b"))
        self.assertEqual({h["sid"] for h in r["hits"]}, {"a", "b"})
        self.assertEqual(r["errors"], [])

    def test_a_notice_before_anything_is_lost_is_no_error(self):
        # The notice without a count comes before anything is lost.
        r = scan(session(0, sid="a"), session(1, sid="b"), notice(1))
        self.assertEqual(r["errors"], [])
        self.assertEqual(len(r["hits"]), 2)

    def test_whole_logins_in_a_row_longer_than_the_pairing_window_are_all_judged(self):
        r = scan(*[session(i, sid=f"s{i}") for i in range(5)], notice(4))
        self.assertEqual(r["errors"], [])
        self.assertEqual([h["sid"] for h in r["hits"]], [f"s{i}" for i in range(5)])

    def test_every_login_needs_an_audit_line_within_the_pairing_window(self):
        for user, uid, opened in (("root", "0", [expect(-5, 30)]), ("sancta", "993", [])):
            first, second = session(0, sid="a", user=user, uid=uid), session(3, sid="b", user=user, uid=uid)
            lines = first[:1] + [{**second[0], "__REALTIME_TIMESTAMP": at(1.5)}] + second[2:] * 2
            r = scan_known(opened, lines)
            self.assertEqual((r["hits"], r["declared"]), ([], []), user)
            self.assertEqual(len(uncertain(r)), 2, user)

    def test_audit_lines_a_little_later_than_their_logins_still_pair(self):
        a, b = session(0, sid="a"), session(1, sid="b")
        r = scan(a[:1], b[:1], [{**a[2], "__REALTIME_TIMESTAMP": at(1.5)}, {**b[2], "__REALTIME_TIMESTAMP": at(3)}])
        self.assertEqual(r["errors"], [])
        self.assertEqual([h["sid"] for h in r["hits"]], ["a", "b"])

    def test_connection_lines_that_may_be_dropped_are_an_error_at_once(self):
        # Without its connection line a login whose audit line is dropped too
        # would leave no trace at all.
        self.assertTrue(any("rate limit" in e["msg"] for e in scan(notice(0, CONN_FORMAT))["errors"]))

    def test_another_format_changes_nothing(self):
        r = scan(session(0, sid="a"), notice(1, "netcheck: %s"), notice(2, "netcheck: %s", 9))
        self.assertEqual(r["errors"], [])
        self.assertEqual([h["sid"] for h in r["hits"]], ["a"])

    def test_a_notice_from_another_sender_is_ignored(self):
        line = notice(0, dropped=3)[0]
        self.assertEqual(scan([{**line, "_UID": "1002"}])["errors"], [])
        self.assertTrue(scan([line])["errors"])

    def test_a_notice_in_a_changed_wording_is_an_error(self):
        self.assertTrue(scan([ts(0, "[RATELIMIT] audit: SSH login suppressed 3 times")])["errors"])


def scan_known(*groups):
    entries = []
    for g in groups:
        entries += g if isinstance(g, list) else [g]
    entries.sort(key=lambda e: int(e["__REALTIME_TIMESTAMP"]))
    return sva.sessions_scan(entries, diag_uid=DIAG_UID, now=T0 + 86000, known=KNOWN, declarer=(DECLARER,))


class KnownCase(unittest.TestCase):
    def test_known_account_node_and_identity_is_quiet_but_reported(self):
        r = scan_known(session(100, user="sancta", uid="993"))
        self.assertEqual(r["hits"], [])
        self.assertEqual([(d["reason"], d["known"]) for d in r["declared"]], [("known", True)])

    def test_a_declaration_named_known_is_marked_declared_not_known(self):
        r = scan_known(expect(50, 30, "known"), session(100))
        self.assertEqual(r["hits"], [])
        self.assertEqual([(d["reason"], d["known"], d["user"]) for d in r["declared"]], [("known", False, "root")])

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


FAKE_FILTER = (
    "import json,sys\n"
    "since=[int(a.split(\"@\")[1]) for a in sys.argv[2:] if a.startswith(\"--since=@\")]\n"
    "for line in open(sys.argv[1]):\n"
    "    try: t=int(json.loads(line)[\"__REALTIME_TIMESTAMP\"])\n"
    "    except Exception: t=None\n"
    "    if t is None or not since or t>=since[0]*1000000: sys.stdout.write(line)\n"
)


class Runner(unittest.TestCase):
    """cmd_sessions end to end with a fake journalctl (a script that prints a fixture)."""

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.state = os.path.join(self.d, "state")
        os.mkdir(self.state)
        self.fixture = os.path.join(self.d, "journal.json")
        self.fake = os.path.join(self.d, "journalctl")
        self.args_log = os.path.join(self.d, "args")
        # Like journalctl, the fake honours --since=@<epoch>: entries older
        # than the read window are not returned.
        with open(self.fake, "w") as f:
            f.write(f"#!/bin/sh\n[ -e {self.d}/fail ] && {{ echo boom >&2; exit 1; }}\n"
                    # The second question, does the journal reach back: yes, unless told otherwise.
                    f"case \"$*\" in *--until=*) [ -e {self.d}/short ] || echo '{{}}'; exit 0;; esac\n"
                    f"printf '%s\\n' \"$@\" > {self.args_log}\n"
                    f"exec {sys.executable} -c '{FAKE_FILTER}' {self.fixture} \"$@\"\n")
        os.chmod(self.fake, 0o755)
        self.write()

    def tearDown(self):
        shutil.rmtree(self.d)

    def write(self, *groups):
        with open(self.fixture, "w") as f:
            f.write(journal_lines(*groups))

    def run_at(self, seconds, *extra, stop=True):
        """One run. With stop the runs since the last one shown here, and their
        stop steps, went by without anything new: the last one 300 s ago."""
        if stop and os.path.exists(os.path.join(self.state, "sessions.checkpoint")):
            self.put("sessions.last-shown", f"{T0 + seconds - 300}\n".encode())
        argv = ["sessions", "--journalctl", self.fake, "--state-dir", self.state,
                "--diag-uid", DIAG_UID, "--hold", "900", "--now", str(T0 + seconds), *extra]
        return sva.main(argv)

    def put(self, name, data):
        with open(os.path.join(self.state, name), "wb") as f:
            f.write(data)

    def declared_lines(self):
        path = os.path.join(self.state, "sessions-declared.jsonl")
        if not os.path.exists(path):
            return []
        return [json.loads(x) for x in open(path)]

    def test_incomplete_lines_on_both_sides_of_the_checkpoint_are_an_error(self):
        # The run that judges a line reports it, whichever side has more lines.
        audit, conn = session(199)[2:], session(201, sid="x")[:1]
        conns, late = session(199, sid="y")[:1] + session(199, sid="z")[:1], session(201)[2:]
        for before, after in ((audit * 2, conn), (conns, late)):
            with self.subTest(before=len(before), after=len(after)):
                self.tearDown()
                self.setUp()
                self.assertEqual(self.run_at(200), 0)
                self.write(before, after)
                self.assertEqual(self.run_at(500), 2)

    def test_an_unusable_checkpoint_is_an_error_and_the_last_day_is_judged(self):
        for text in ("", "\n", "soon\n", "inf\n", f"{T0 + 10**6}\n", f"{T0 + 501}\n",
                     f"{T0 + 500}.5\n", f"{T0 + 300}.0\n", f"+{T0 + 300}\n", "-1\n", "1_0\n", "\u0661\n"):
            with self.subTest(text=text):
                self.tearDown()
                self.setUp()
                self.run_at(200)
                path = os.path.join(self.state, "sessions.checkpoint")
                with open(path, "w") as f:
                    f.write(text)
                self.write(session(250))
                self.assertEqual(self.run_at(500), 3)
                self.assertEqual(open(path).read().strip(), str(T0 + 378))
                self.assertEqual(self.run_at(500 + 901), 0, "it recovers by itself")

    def test_a_checkpoint_that_is_no_text_or_gone_is_treated_the_same(self):
        for data in (b"\xff\xfe\x00", None):
            with self.subTest(data=data):
                self.tearDown()
                self.setUp()
                self.run_at(200)
                path = os.path.join(self.state, "sessions.checkpoint")
                os.remove(path)
                if data is not None:
                    with open(path, "wb") as f:
                        f.write(data)
                self.write(session(250))
                self.assertEqual(self.run_at(500), 3)
                self.assertEqual(open(path).read().strip(), str(T0 + 378))
                self.assertEqual(self.run_at(500 + 901), 0, "it recovers by itself")

    def test_any_file_left_by_an_earlier_run_means_the_checkpoint_was_lost(self):
        for name in ("sessions.known-day", "sessions.last-hit", "sessions.last-error",
                     "sessions.last-declared", "sessions-declared.jsonl", "sessions-known-daily.jsonl"):
            with self.subTest(name=name):
                self.tearDown()
                self.setUp()
                with open(os.path.join(self.state, name), "w") as f:
                    f.write("" if name.endswith("jsonl") else f"{T0 - 86400}\n")
                self.write(session(250))
                self.assertEqual(self.run_at(500), 3)
                self.assertEqual(self.run_at(500 + 901), 0, "it recovers by itself")

    def test_a_first_run_that_cannot_write_its_checkpoint_skips_nothing(self):
        # Only the error is on disk then. The next run cannot tell this from a
        # lost checkpoint, so it says so and judges the last day.
        write = sva._write_durably

        def refuse(path, text):
            if path.endswith("sessions.checkpoint"):
                raise OSError("no space")
            write(path, text)
        with unittest.mock.patch.object(sva, "_write_durably", refuse):
            self.assertEqual(self.run_at(200), 6)
        self.assertEqual(os.listdir(self.state), ["sessions.last-error"])
        self.write(session(250))
        self.assertEqual(self.run_at(500), 3)
        self.assertEqual(self.run_at(500 + 901), 0, "it recovers by itself")

    def test_a_first_run_that_stops_early_is_still_the_first_run(self):
        # It stops after each of its two first writes: the next run must not
        # take what is there for a lost checkpoint and judge the old session.
        write = sva._write_durably
        for stop in ("after one file", "after both files"):
            with self.subTest(stop=stop):
                self.tearDown()
                self.setUp()
                written = []

                def once(path, text):
                    if written and stop == "after one file" and not path.endswith("last-error"):
                        raise OSError("stopped")
                    written.append(os.path.basename(path))
                    write(path, text)
                self.write(session(100))
                with unittest.mock.patch.object(sva, "_write_durably", once), \
                        unittest.mock.patch.object(sva, "_engine", side_effect=RuntimeError("stopped")):
                    self.assertEqual(self.run_at(200), 6)
                self.write(session(100), session(250))
                with unittest.mock.patch.object(sva, "_log") as log:
                    self.run_at(500)
                logged = [c.args[0] for c in log.call_args_list]
                self.assertEqual(len([x for x in logged if x.startswith("ALARM session ")]), 1, logged)
                self.assertFalse([x for x in logged if "last day" in x], logged)

    def test_first_run_takes_a_baseline_and_pages_nothing_old(self):
        self.write(session(100))
        self.assertEqual(self.run_at(200), 0)

    def test_new_undeclared_session_after_baseline_is_exit_1(self):
        self.assertEqual(self.run_at(200), 0)
        self.write(session(250))
        self.assertEqual(self.run_at(500), 1)

    def test_hit_is_held_from_first_sight_then_clears(self):
        self.run_at(200)
        self.write(session(250))
        self.assertEqual(self.run_at(500), 1)
        self.assertEqual(self.run_at(800), 1)
        self.assertEqual(self.run_at(500 + 899), 1)
        self.assertEqual(self.run_at(500 + 901), 0)

    def test_session_first_judged_after_the_hold_still_pages(self):
        self.run_at(200)
        self.write(session(250))
        self.assertEqual(self.run_at(250 + 2000), 1)

    def test_session_inside_the_settle_time_is_judged_on_the_next_run(self):
        self.run_at(200)
        self.write(session(450))
        self.assertEqual(self.run_at(500), 0)
        self.assertEqual(self.run_at(800), 1)

    def test_connection_inside_the_settle_time_waits_for_its_audit_line(self):
        self.run_at(200)
        self.write(session(450)[:2])
        self.assertEqual(self.run_at(500), 0)

    def test_session_already_seen_does_not_hit_again(self):
        self.run_at(200)
        self.write(session(250))
        self.run_at(500)
        self.assertEqual(self.run_at(250 + 2000), 0)

    def test_a_journal_that_does_not_reach_back_is_an_error(self):
        open(os.path.join(self.d, "short"), "w").close()  # the fake answers the --until question with nothing
        with unittest.mock.patch.object(sva, "_log") as log:
            self.assertEqual(self.run_at(200), 2)
        self.assertTrue([c for c in log.call_args_list if "does not reach back" in c.args[0]])
        os.remove(os.path.join(self.d, "short"))
        self.assertEqual(self.run_at(200 + 901), 0, "it recovers by itself")

    def shown_at(self, seconds, *extra):
        """One run and its stop step: (exit code, paging red, health red, note red)."""
        code = self.run_at(seconds, "--declarer", DECLARER, *extra, stop=False)
        with unittest.mock.patch.dict(os.environ, {"EXIT_CODE": "exited", "EXIT_STATUS": str(code)}):
            sva.main(["sessions-stamp", "--state-dir", self.state, "--now", str(T0 + seconds)])
        return (code, *(os.stat(os.path.join(self.state, n)).st_mtime == 1
                        for n in ("sessions-hits-clean", "sessions-clean", "sessions-declared-clean")))

    def clean_at(self, start, end):
        """Runs every five minutes, as the timer starts them: green at the end."""
        for seconds in range(start, end, 300):
            self.shown_at(seconds)
        self.assertEqual(self.shown_at(end), (0, False, False, False), "it recovers by itself")

    def broken(self, name):
        """A directory where a file should be: neither readable nor replaceable."""
        path = os.path.join(self.state, name)
        if os.path.exists(path):
            os.replace(path, path + ".old")
        os.mkdir(path)
        return path

    def test_a_long_chain_is_told_as_soon_as_it_is_seen(self):
        lines = [without(session(x, sid=f"c{x}"), "audit:") for x in range(91, 181, 2)]
        lines += [session(x)[2:] for x in range(181, 700, 2)]
        for end, code in ((271, 0), (273, 2)):  # 180 s and 182 s after the first line
            with self.subTest(end=end):
                self.tearDown()
                self.setUp()
                self.run_at(0)
                self.write(*[g for g in lines if int(g[0]["__REALTIME_TIMESTAMP"]) <= (T0 + end) * 1_000_000])
                self.assertEqual(self.run_at(end), code)

    def test_whole_logins_in_a_row_are_judged_up_to_three_minutes(self):
        for seconds, code in ((180, 1), (181, 2)):
            with self.subTest(seconds=seconds):
                self.tearDown()
                self.setUp()
                self.run_at(0)
                self.write(*(session(100 + x) for x in range(0, seconds, 2)), session(100 + seconds))
                self.assertEqual(self.run_at(600), code)

    def test_an_unshown_signal_starts_again_after_an_interrupted_run(self):
        for name, lines, place in (("last-hit", [session(300)], 1), ("last-error", [ts(300, None)], 2),
                                   ("last-declared", [expect(290, 5), session(300)], 3)):
            for refused in (0, 1, 3):  # runs that cannot store the new start
                with self.subTest(name=name, refused=refused):
                    self.tearDown()
                    self.setUp()
                    self.assertEqual(self.shown_at(200), (0, False, False, False))
                    self.write(*lines)
                    self.run_at(500, "--declarer", DECLARER)  # interrupted: no stop step
                    if refused:
                        path = self.broken(f"sessions.{name}.tmp")
                        for i in range(refused):
                            seen = self.shown_at(1500 + 300 * i)
                            self.assertTrue(seen[0] & 4 and seen[2], seen)
                        os.rmdir(path)
                    end = 1500 + 300 * refused
                    self.assertTrue(self.shown_at(end)[place])
                    self.assertTrue(self.shown_at(end + 300)[place])
                    self.clean_at(end + 600, end + 1500)

    def test_a_broken_state_file_does_not_stop_the_judging(self):
        for name in ("checkpoint", "last-hit", "last-error", "last-declared", "last-shown", "known-day", "declarations"):
            with self.subTest(name=name):
                self.tearDown()
                self.setUp()
                self.shown_at(200)
                path = self.broken(f"sessions.{name}")
                self.write(session(300))
                with unittest.mock.patch.object(sva, "_log") as log:
                    code, page, health, _ = self.shown_at(500)
                self.assertTrue([c for c in log.call_args_list if c.args[0].startswith("ALARM session ")])
                self.assertTrue(page and code & 1)
                self.assertTrue(health)
                os.rmdir(path)
                if name == "declarations":  # a line may be lost: told until the next day
                    self.assertEqual(self.shown_at(2300)[:3], (3, True, True))
                    self.shown_at(17 * 3600 + 400)
                    self.clean_at(17 * 3600 + 700, 17 * 3600 + 2200)
                else:
                    self.clean_at(800, 2300)

    def test_a_hit_whose_time_cannot_be_stored_is_red_at_once(self):
        self.shown_at(200)
        path = self.broken("sessions.last-hit.tmp")
        self.write(session(300))
        for seconds in (500, 800):
            self.assertEqual(self.shown_at(seconds)[:3], (7, True, True))
        os.rmdir(path)
        self.assertTrue(self.shown_at(1100)[1])
        self.clean_at(1400, 2000)

    def test_a_refused_declaration_blocks_the_next_for_its_own_time(self):
        # 10:00 for 30 min; 10:20 for 60 min is refused; 11:10 falls inside that; 11:21 does not.
        lines = [expect(7200, 30), expect(8400, 60), expect(11400, 5), expect(12060, 5)]
        for login, hit in ((11460, True), (12120, False)):
            with self.subTest(login=login):
                self.tearDown()
                self.setUp()
                self.shown_at(7000)
                self.write(*lines, session(login))
                self.assertEqual(self.shown_at(login + 200), (int(hit), hit, False, not hit))

    def test_a_declaration_counts_although_the_journal_no_longer_has_it(self):
        lines = [expect(300, 1), expect(400, 1), expect(500, 1), expect(3600, 5)]
        self.shown_at(200)
        self.write(*lines[:3])
        self.shown_at(800)
        self.write(lines[3], session(3660))
        self.assertTrue(self.shown_at(3900)[1], "the fourth of the day")

    def test_a_kept_declaration_covers_no_session_and_blocks_the_next(self):
        for own in ([], [expect(290, 5)]):  # with and without a later one in the journal
            with self.subTest(own=len(own)):
                self.tearDown()
                self.setUp()
                self.shown_at(200)
                with open(os.path.join(self.state, "sessions.declarations"), "w") as f:
                    f.write(f"declarations 1\n{at(190)} expect 60 x\n")
                self.write(*own, session(300))
                self.assertEqual(self.shown_at(500), (1, True, False, False))

    def test_a_wrong_kept_declaration_never_makes_the_rule_milder(self):
        lines = [expect(300, 10), expect(1500, 1), expect(2100, 1), expect(4100, 5), session(4160)]
        for kept in ((), (expect(300, 60),), (expect(250, 60),), (expect(1000, 10), expect(2050, 1))):
            with self.subTest(kept=len(kept)):
                self.tearDown()
                self.setUp()
                self.shown_at(200)
                with open(os.path.join(self.state, "sessions.declarations"), "w") as f:
                    f.write(f"declarations {len(kept)}\n"
                            + "".join(f"{e['__REALTIME_TIMESTAMP']} {e['MESSAGE']}\n" for e in kept))
                self.write(*lines)
                with unittest.mock.patch.object(sva, "_log") as log:
                    self.assertEqual(self.shown_at(4400)[1:], (True, False, False))
                told = "".join(c.args[0] for c in log.call_args_list if c.args[0].startswith("ALARM session "))
                self.assertEqual(told.count("over-limit-declaration"), 1, "the fourth of the day")
                self.assertEqual(told.count("undeclared-session"), 1)

    def test_a_damaged_file_is_an_error_also_when_the_run_is_interrupted(self):
        write = sva._write_durably

        class Stopped(BaseException):
            pass
        for name in ("sessions.declarations", "sessions.known-day", "sessions.checkpoint"):
            for allowed in range(5):
                with self.subTest(name=name, allowed=allowed):
                    self.tearDown()
                    self.setUp()
                    self.shown_at(200)
                    with open(os.path.join(self.state, name), "w") as f:
                        f.write("x")
                    left = [allowed]

                    def stop(path, text):
                        if not left[0]:
                            raise Stopped
                        left[0] -= 1
                        write(path, text)
                    with unittest.mock.patch.object(sva, "_write_durably", stop):
                        try:
                            self.run_at(500, "--declarer", DECLARER)
                        except Stopped:
                            pass
                    self.assertTrue(self.shown_at(800)[2])
                    self.assertTrue(self.shown_at(1100)[2])

    def test_damaged_kept_declarations_are_an_error_and_recover(self):
        for data in (b"", b"declarations 1\nrubbish\n", b"\xff", b"declarations 1\n99999999999999999 expect 5 x\n",
                     b"declarations 1\n5 expect 5 x", b"declarations 2\n5 expect 5 x\n", b"9" * 1_500_000):
            with self.subTest(data=data):
                self.tearDown()
                self.setUp()
                self.shown_at(200)
                with open(os.path.join(self.state, "sessions.declarations"), "wb") as f:
                    f.write(data)
                self.write(expect(290, 5), session(300))
                self.assertEqual(self.shown_at(500), (2, False, True, True))
                for seconds in (800, 1100, 1400):
                    self.shown_at(seconds)
                self.assertEqual(self.shown_at(1700), (2, False, True, False), "a line may be lost: told while it could count")
                self.shown_at(17 * 3600 + 400)  # 01:06 of the next day
                self.clean_at(17 * 3600 + 700, 17 * 3600 + 2200)

    def test_a_journalctl_without_an_answer_is_an_error_and_hits_still_page(self):
        self.assertLessEqual(2 * sva.SESSIONS_ASK_LIMIT, 100, "the unit's start limit is 120 s")
        self.run_at(200)
        self.write(session(300))
        with open(self.fake) as f:
            whole = f.read()
        head, rest = whole.split("\n", 1)
        for question, code in (("*--since=*", 6), ("*--until=*", 3)):
            with open(self.fake, "w") as f:
                f.write(f"{head}\ncase \"$*\" in {question}) exec sleep 30;; esac\n{rest}")
            with unittest.mock.patch.object(sva, "SESSIONS_ASK_LIMIT", 1):
                self.assertEqual(self.run_at(500), code)

    def test_checkpoint_and_day_marker_lost_together_count_yesterday_again(self):
        midnight = 16 * 3600
        self.write(session(midnight - 5000, user=KNOWN[0].split(":")[0], uid="1000"))
        self.run_at(midnight - 900, "--known", KNOWN[0])
        for name in ("sessions.checkpoint", "sessions.known-day"):
            os.replace(os.path.join(self.state, name), os.path.join(self.state, name + ".old"))
        self.run_at(midnight + 300, "--known", KNOWN[0])
        self.assertEqual([(x["day"], x["counts"]) for x in self.daily()], [("2026-12-25", {KNOWN[0]: 1})])

    def test_journalctl_failure_is_an_error_without_a_verdict(self):
        self.run_at(200)
        open(os.path.join(self.d, "fail"), "w").close()
        self.assertEqual(self.run_at(500), 6)

    def test_a_failed_question_does_not_clear_a_hit_that_is_owed(self):
        self.shown_at(200)
        self.write(session(300))
        real = sva._write_durably

        def refuse(path, text):
            if path.endswith("last-hit"):
                raise OSError("no space")
            real(path, text)
        with unittest.mock.patch.object(sva, "_write_durably", refuse):
            self.assertEqual(self.shown_at(500)[:3], (7, True, True))
        self.assertTrue(os.path.exists(os.path.join(self.state, "sessions.last-error")), "told for its whole hold")
        fail = os.path.join(self.d, "fail")
        open(fail, "w").close()
        self.assertEqual(self.shown_at(800)[:3], (6, True, True))
        os.replace(fail, fail + ".old")
        self.assertEqual(self.shown_at(1100)[1], True)

    def test_a_hit_is_owed_while_no_stop_step_is_on_record(self):
        real = sva._write_durably

        def no_record(path, text):
            if path.endswith("last-shown"):
                raise OSError("no space")
            real(path, text)

        def killed(path, text):
            real(path, text)
            if path.endswith("checkpoint"):
                raise KeyboardInterrupt
        with unittest.mock.patch.object(sva, "_write_durably", no_record):
            self.shown_at(200)
        self.write(session(300))
        with unittest.mock.patch.object(sva, "_write_durably", killed), self.assertRaises(KeyboardInterrupt):
            self.run_at(500, "--declarer", DECLARER, stop=False)
        self.assertEqual(self.shown_at(1500)[:2], (1, True))
        self.clean_at(1800, 2700)

    def test_a_damaged_stamp_that_is_repaired_is_told(self):
        for name in ("last-hit", "last-error", "last-declared", "last-shown"):
            for data in (b"\xff\n", b"soon\n"):
                with self.subTest(name=name, data=data):
                    self.tearDown()
                    self.setUp()
                    self.shown_at(200)
                    self.put(f"sessions.{name}", data)
                    with unittest.mock.patch.object(sva, "_log") as log:
                        self.assertTrue(self.shown_at(500)[2])
                    self.assertTrue([c for c in log.call_args_list if f"sessions.{name} was damaged" in c.args[0]])
                    self.clean_at(800, 1700)

    def test_damage_costs_no_good_kept_declaration(self):
        three = b"".join(b"%d expect 1 w%d\n" % ((T0 + x) * 1_000_000, x) for x in (210, 300, 400))
        for data in (b"declarations 3\n" + three + b"\xff\n", b"declarations 4\n" + three[:-1],
                     b"declarations 3\n\xff\n" + three, b"\xff\n" + three):
            with self.subTest(data=data):
                self.tearDown()
                self.setUp()
                self.shown_at(200)
                self.put("sessions.declarations", data)
                self.assertEqual(self.shown_at(800)[:3], (2, False, True))
                self.shown_at(2000)
                self.write(expect(2100, 5), session(2110))
                self.assertEqual(self.shown_at(2300)[:3], (3, True, True))

    def test_a_kept_list_that_had_to_drop_a_line_is_an_error_until_its_day_is_over(self):
        with unittest.mock.patch.object(sva, "KEPT_LINES", 5):
            self.shown_at(200)
            five = [expect(201 + x, 1) for x in range(5)]
            self.write(*five)
            self.assertEqual(self.shown_at(500)[0], 0)
            self.write(*five, expect(510, 60))
            self.assertEqual(self.shown_at(800)[:3], (2, False, True))
            self.write()
            for seconds in range(1100, 4000, 300):
                self.assertTrue(self.shown_at(seconds)[2])
            self.shown_at(17 * 3600 + 400)
            self.clean_at(17 * 3600 + 700, 17 * 3600 + 2200)

    def test_kept_declarations_that_cannot_be_read_are_not_replaced(self):
        self.shown_at(200)
        self.write(*[expect(x, 1) for x in (210, 300, 400)])
        self.shown_at(600)
        self.write()
        path = os.path.join(self.state, "sessions.declarations")
        real = open

        def refuse(name, *more, **named):
            if name == path:
                raise OSError("input/output error")
            return real(name, *more, **named)
        with unittest.mock.patch("builtins.open", refuse):
            self.assertEqual(self.shown_at(900)[:3], (2, False, True))
        for seconds in range(1200, 2400, 300):
            self.assertEqual(self.shown_at(seconds)[:3], (2, False, True), "a line may be lost: told while it could count")
        self.write(expect(2200, 5), session(2210))
        self.assertEqual(self.shown_at(2400)[:3], (3, True, True))

    def test_declarations_read_while_the_list_was_unusable_are_told_as_lost(self):
        for form in ("sessions.declarations", "sessions.declarations.tmp"):
            with self.subTest(form=form):
                self.tearDown()
                self.setUp()
                self.shown_at(200)
                path = self.broken(form)
                self.write(*[expect(x, 1) for x in (210, 300, 400)])
                self.assertTrue(self.shown_at(600)[2])
                self.write()
                os.rmdir(path)
                for seconds in range(900, 3000, 300):
                    self.assertEqual(self.shown_at(seconds)[:3], (2, False, True))
                self.shown_at(17 * 3600 + 400)
                self.clean_at(17 * 3600 + 700, 17 * 3600 + 2200)

    def test_a_stop_step_that_cannot_be_recorded_is_told(self):
        for before in (False, True):
            with self.subTest(before=before):
                self.tearDown()
                self.setUp()
                self.shown_at(200)
                path = os.path.join(self.state, "sessions.last-shown")
                if not before:
                    os.remove(path)
                os.mkdir(path + ".tmp")
                self.write(session(300))
                for seconds in range(500, 3500, 300):
                    _, page, health, _ = self.shown_at(seconds)
                    self.assertTrue(page)
                    self.assertTrue(health or seconds < 800)
                os.rmdir(path + ".tmp")
                self.clean_at(3500, 5000)

    def test_an_old_hit_does_not_page_again_without_a_record_of_the_stop_step(self):
        for data in (None, b"soon\n"):
            with self.subTest(data=data):
                self.tearDown()
                self.setUp()
                self.shown_at(200)
                self.put("sessions.last-hit", f"{T0 - 2 * 86400}\n".encode())
                path = os.path.join(self.state, "sessions.last-shown")
                os.remove(path)
                if data:
                    self.put("sessions.last-shown", data)
                self.assertFalse(self.shown_at(500)[1])

    def test_a_log_line_without_a_usable_time_hides_nothing(self):
        self.shown_at(200)
        broken = [{**expect(300, 5), "__REALTIME_TIMESTAMP": "soon"}, {**session(300)[0], "__REALTIME_TIMESTAMP": "soon"}]
        self.write(broken, session(310))
        self.assertEqual(self.shown_at(500)[:3], (3, True, True))

    def test_a_malformed_declaration_is_told_once(self):
        self.run_at(200)
        self.write(expect(300, 5, message="expect 5 two words"))
        told = []
        for seconds in (500, 800, 1100):
            with unittest.mock.patch.object(sva, "_log") as log:
                self.run_at(seconds)
            told += [c.args[0] for c in log.call_args_list if "not in the exact form" in c.args[0]]
        self.assertEqual(len(told), 1, told)

    def test_skipped_daily_counts_are_named(self):
        known = ("--known", KNOWN[0])
        self.run_at(200, *known)
        with unittest.mock.patch.object(sva, "_log") as log:
            self.run_at(3 * 86400 + 3600, *known)
        days = [c.args[0] for c in log.call_args_list if "no daily count" in c.args[0]]
        self.assertEqual(len(days), 1)
        self.assertRegex(days[0], r"for 2026-12-2\d to 2026-12-2\d$")

    def test_format_drift_is_exit_2(self):
        self.run_at(200)
        self.write(session(250)[:2])
        self.assertEqual(self.run_at(500), 2)

    def test_hit_still_pages_while_a_line_is_unreadable(self):
        self.run_at(200)
        self.write(ts(240, None), session(250))
        self.assertEqual(self.run_at(500), 3)
        self.assertTrue(os.path.exists(os.path.join(self.state, "sessions.last-hit")))

    def test_unreadable_line_is_held_then_the_rule_recovers_by_itself(self):
        self.run_at(200)
        self.write(ts(240, [1, 2]))
        self.assertEqual(self.run_at(500), 2)
        self.assertEqual(self.run_at(800), 2)
        self.assertEqual(self.run_at(500 + 901), 0)
        self.write(ts(240, [1, 2]), session(1500))
        self.assertEqual(self.run_at(1800), 1)

    def test_checkpoint_moves_on_while_a_line_is_unreadable(self):
        self.run_at(200)
        self.write(ts(240, None))
        self.run_at(500)
        self.assertEqual(open(os.path.join(self.state, "sessions.checkpoint")).read().strip(), str(T0 + 378))

    def test_line_that_is_not_json_is_an_error_and_hits_still_page(self):
        self.run_at(200)
        with open(self.fixture, "w") as f:
            f.write("not json\n" + journal_lines(session(250)))
        self.assertEqual(self.run_at(500), 3)

    def test_read_window_is_bounded_after_a_long_outage(self):
        self.run_at(200)
        now = T0 + 200 + 5 * 86400
        self.assertEqual(self.run_at(200 + 5 * 86400), 2)  # the unjudged days are reported
        since = [x for x in open(self.args_log).read().split("\n") if x.startswith("--since=@")]
        self.assertGreaterEqual(int(since[0].split("@")[1]), now - 2 * 86400 - 3600)

    def test_journalctl_failure_is_held_like_any_error(self):
        self.run_at(200)
        open(os.path.join(self.d, "fail"), "w").close()
        self.assertEqual(self.run_at(500), 6)
        os.remove(os.path.join(self.d, "fail"))
        self.assertEqual(self.run_at(800), 2)
        self.assertEqual(self.run_at(500 + 901), 0)

    def test_lines_from_a_session_process_change_nothing(self):
        self.run_at(200)
        self.write(session(250, sender="1000", transport="syslog"),
                   ts(260, None, sender="1000", transport="syslog"))
        self.assertEqual(self.run_at(500), 0)

    def test_declared_session_is_exit_0_and_written_once(self):
        self.run_at(200)
        self.write(expect(240, 30, "deploy"), session(250, done_after=30))
        self.assertEqual(self.run_at(500, "--declarer", DECLARER), 0)
        self.assertEqual(self.run_at(800, "--declarer", DECLARER), 0)
        lines = self.declared_lines()
        self.assertEqual([(x["reason"], x["user"], x["end"]) for x in lines], [("deploy", "root", T0 + 280)])

    def test_known_case_flag(self):
        self.run_at(200)
        self.write(session(250, user="sancta", uid="993"))
        self.assertEqual(self.run_at(500, "--known", KNOWN[0]), 0)
        self.assertEqual([x["reason"] for x in self.declared_lines()], ["known"])

    def test_two_sessions_in_one_second_both_page_once(self):
        self.run_at(200)
        self.write(session(250, sid="sess-a"), session(250, sid="sess-b", ip="100.64.0.10"))
        with unittest.mock.patch.object(sva, "_log") as log:
            self.assertEqual(self.run_at(500), 1)
            self.run_at(800)
        alarms = [c.args[0] for c in log.call_args_list if c.args[0].startswith("ALARM session ")]
        self.assertEqual(len(alarms), 2)

    def stamp_at(self, now):
        with unittest.mock.patch.dict(os.environ, {"EXIT_CODE": "exited", "EXIT_STATUS": "0"}):
            sva.main(["sessions-stamp", "--state-dir", self.state, "--hold", "900", "--now", str(T0 + now)])
        return os.stat(os.path.join(self.state, "sessions-declared-clean")).st_mtime == 1

    def daily(self):
        path = os.path.join(self.state, "sessions-known-daily.jsonl")
        return [json.loads(x) for x in open(path)] if os.path.exists(path) else []

    def test_known_logins_are_counted_once_per_day_after_midnight(self):
        midnight = 16 * 3600  # T0 is 08:00Z
        phone = "sancta:phone.example-tailnet.ts.net.:owner@example"
        known = ["--known", KNOWN[0], "--known", phone]
        self.run_at(200, *known)
        lines = [session(1000, user="sancta", uid="993"), session(5000, user="sancta", uid="993")]
        p = session(9000, user="sancta", uid="993")
        p[2] = ts(9000, p[2]["MESSAGE"].replace(NODE, "phone.example-tailnet.ts.net."))
        self.write(*lines, p)
        self.run_at(10000, *known)
        self.assertEqual(self.daily(), [])  # not before the day is over
        self.run_at(midnight + 300, *known)
        self.run_at(midnight + 600, *known)
        self.assertEqual(self.daily(), [{"day": "2026-12-25", "counts": {KNOWN[0]: 2, phone: 1},
                                          "first": {KNOWN[0]: T0 + 1000, phone: T0 + 9000},
                                          "last": {KNOWN[0]: T0 + 5000, phone: T0 + 9000}}])

    def test_a_day_without_known_logins_writes_a_line_with_zeros(self):
        # Mythos r1 on #792: no line must never mean zero logins, so a dead
        # count or a failed read is told apart from a quiet day.
        phone = "sancta:phone.example-tailnet.ts.net.:owner@example"
        self.run_at(200, "--known", KNOWN[0], "--known", phone)
        self.run_at(16 * 3600 + 300, "--known", KNOWN[0], "--known", phone)
        self.assertEqual(self.daily(), [{"day": "2026-12-25", "counts": {KNOWN[0]: 0, phone: 0},
                                          "first": {KNOWN[0]: None, phone: None},
                                          "last": {KNOWN[0]: None, phone: None}}])

    def test_each_day_gets_exactly_one_line(self):
        day = 86400
        self.run_at(200, "--known", KNOWN[0])
        for now in (16 * 3600 + 300, 16 * 3600 + 600, 16 * 3600 + day + 300, 16 * 3600 + day + 600):
            self.run_at(now, "--known", KNOWN[0])
        self.assertEqual([x["day"] for x in self.daily()], ["2026-12-25", "2026-12-26"])

    def test_a_missing_day_marker_with_a_checkpoint_restarts_the_count(self):
        # Mythos r1 B2: with a checkpoint present (a deploy over #790) and no
        # sessions.known-day, the next day's first run writes the count.
        midnight = 16 * 3600
        self.run_at(200, "--known", KNOWN[0])
        os.remove(os.path.join(self.state, "sessions.known-day"))
        self.write(session(1000, user="sancta", uid="993"))
        self.run_at(1300, "--known", KNOWN[0])
        self.assertTrue(os.path.exists(os.path.join(self.state, "sessions.known-day")))
        self.run_at(midnight + 300, "--known", KNOWN[0])
        self.assertEqual([(x["day"], x["counts"]) for x in self.daily()], [
            ("2026-12-24", {KNOWN[0]: 0}),  # a lost marker: yesterday is counted (again), and an error says so
            ("2026-12-25", {KNOWN[0]: 1})])

    def test_the_day_is_summarised_only_after_the_settle_time(self):
        midnight = 16 * 3600
        self.run_at(200, "--known", KNOWN[0])
        self.write(session(midnight - 30, user="sancta", uid="993"))
        self.run_at(midnight + 60, "--known", KNOWN[0])  # settle is 120 s
        self.assertEqual(self.daily(), [])
        self.run_at(midnight + 300, "--known", KNOWN[0])
        self.assertEqual([(x["day"], x["counts"]) for x in self.daily()], [("2026-12-25", {KNOWN[0]: 1})])

    def test_a_failing_summary_does_not_delay_the_hit_or_the_checkpoint(self):
        # Mythos r1 follow-up: the summary runs after the checkpoint write, so
        # a failure there cannot hold back a hit found in the same run.
        midnight = 16 * 3600
        self.run_at(200, "--known", KNOWN[0])
        os.mkdir(os.path.join(self.state, "sessions-known-daily.jsonl"))  # appending to it fails
        self.write(session(midnight + 100))
        with unittest.mock.patch.object(sva, "_log") as log:
            self.assertEqual(self.run_at(midnight + 300, "--known", KNOWN[0]), 7)
        self.assertTrue(os.path.exists(os.path.join(self.state, "sessions.last-hit")))
        self.assertEqual(open(os.path.join(self.state, "sessions.checkpoint")).read().strip(),
                         str(T0 + midnight + 300 - 122))
        alarms = [c.args[0] for c in log.call_args_list if c.args[0].startswith("ALARM session ")]
        self.assertEqual(len(alarms), 1)

    def test_a_late_first_run_after_midnight_still_counts_the_whole_day(self):
        midnight = 16 * 3600
        self.run_at(200, "--known", KNOWN[0])
        self.write(session(1000, user="sancta", uid="993"))
        self.run_at(1300, "--known", KNOWN[0])
        self.run_at(midnight + 5400, "--known", KNOWN[0])  # 01:30, after an outage
        self.assertEqual([(x["day"], x["counts"]) for x in self.daily()], [("2026-12-25", {KNOWN[0]: 1})])

    def test_known_session_does_not_red_the_note_stamp(self):
        self.run_at(200)
        self.write(session(250, user="sancta", uid="993"))
        self.assertEqual(self.run_at(500, "--known", KNOWN[0]), 0)
        self.assertEqual([x["reason"] for x in self.declared_lines()], ["known"])
        self.assertFalse(self.stamp_at(500))

    def test_declared_root_session_after_a_known_one_reds_the_note_on_its_own(self):
        self.run_at(200)
        self.write(session(250, user="sancta", uid="993"))
        self.run_at(500, "--known", KNOWN[0], "--declarer", DECLARER)
        self.assertFalse(self.stamp_at(500))
        self.write(session(250, user="sancta", uid="993"), expect(800, 30, "deploy"), session(850))
        self.run_at(1100, "--known", KNOWN[0], "--declarer", DECLARER)
        self.assertTrue(self.stamp_at(1100))

    def test_declaration_reason_known_does_not_quiet_a_declared_root_session(self):
        # Mythos r1 B1: `expect 30 known` is a legal declaration. A root
        # session it covers is declared, not known: it reds the note stamp
        # and is not counted as a known login.
        self.run_at(200, "--known", KNOWN[0], "--declarer", DECLARER)
        self.write(expect(240, 30, "known"), session(250))
        self.assertEqual(self.run_at(500, "--known", KNOWN[0], "--declarer", DECLARER), 0)
        self.assertEqual([(x["reason"], x["known"], x["user"]) for x in self.declared_lines()],
                         [("known", False, "root")])
        self.assertTrue(self.stamp_at(500))
        self.run_at(16 * 3600 + 300, "--known", KNOWN[0], "--declarer", DECLARER)
        self.assertEqual([x["counts"] for x in self.daily()], [{KNOWN[0]: 0}])

    def test_declared_session_reds_the_note_stamp_for_the_hold(self):
        self.run_at(200)
        self.write(expect(240, 30, "deploy"), session(250))
        self.assertEqual(self.run_at(500, "--declarer", DECLARER), 0)
        note = os.path.join(self.state, "sessions-declared-clean")
        for now, red in ((500, True), (500 + 901, False)):
            with unittest.mock.patch.dict(os.environ, {"EXIT_CODE": "exited", "EXIT_STATUS": "0"}):
                sva.main(["sessions-stamp", "--state-dir", self.state, "--hold", "900", "--now", str(T0 + now)])
            self.assertEqual(os.stat(note).st_mtime == 1, red, now)

    def test_fourth_declaration_before_midnight_covers_nothing_after_midnight(self):
        # Three accepted declarations on day D, a fourth (refused, it pages) at
        # 23:59 for 60 minutes. After midnight it must still count as the
        # fourth of day D, so an undeclared session at 00:40 pages.
        midnight = 16 * 3600  # T0 is 08:00Z
        self.run_at(200)
        decls = [expect(300, 1), expect(3600, 1), expect(7200, 1), expect(midnight - 60, 60)]
        self.write(*decls)
        self.assertEqual(self.run_at(midnight - 60 + 300, "--declarer", DECLARER), 1)
        self.write(*decls, session(midnight + 2400))
        with unittest.mock.patch.object(sva, "_log") as log:
            self.assertEqual(self.run_at(midnight + 2400 + 300, "--declarer", DECLARER), 1)
        alarms = [c.args[0] for c in log.call_args_list if c.args[0].startswith("ALARM session ")]
        self.assertEqual(len(alarms), 1)
        self.assertIn("undeclared-session", alarms[0])

    def test_over_limit_declaration_pages_through_the_runner(self):
        self.run_at(200)
        self.write(expect(300, 1), expect(400, 1), expect(500, 1), expect(600, 1))
        self.assertEqual(self.run_at(800), 1)

    def test_reads_only_tailscaled_and_choir_diag_with_a_lookback(self):
        self.run_at(200)
        args = open(self.args_log).read().split("\n")
        self.assertIn("_SYSTEMD_UNIT=tailscaled.service", args)
        self.assertIn("SYSLOG_IDENTIFIER=choir-diag", args)
        self.assertIn("+", args)
        since = [x for x in args if x.startswith("--since=@")]
        self.assertEqual(len(since), 1)
        self.assertLessEqual(int(since[0].split("@")[1]), T0 + 200 - 3600)


class RateLimitedRunner(Runner):
    """What the owner's log says about incomplete lines, through cmd_sessions."""

    def logged(self, seconds):
        with unittest.mock.patch.object(sva, "_log") as log:
            code = self.run_at(seconds)
        return code, [c.args[0] for c in log.call_args_list]

    def test_one_line_counts_the_logins_and_names_nobody(self):
        self.run_at(0)
        self.write(without(session(100, sid="lost1"), "audit:"), without(session(100, sid="lost2"), "audit:"),
                   notice(101, dropped=2), session(101, sid="after"))
        code, lines = self.logged(400)
        self.assertEqual(code, 2, "an error and no hit")
        told = [x for x in lines if "cannot be named" in x]
        self.assertEqual(len(told), 1, lines)
        self.assertIn("3 login(s) cannot be named (root? yes)", told[0])
        for word in (NODE.rstrip("."), IP, TS_USER, "lost1", "after"):
            self.assertFalse([x for x in lines if word in x], word)

    def test_a_login_that_is_not_root_says_so(self):
        self.run_at(0)
        self.write(without(session(100, sid="lost1", user="alice"), "audit:"))
        code, lines = self.logged(400)
        self.assertEqual(code, 2)
        self.assertTrue([x for x in lines if "1 login(s) cannot be named (root? no)" in x], lines)

    def test_a_whole_login_outside_the_gap_still_pages(self):
        self.run_at(0)
        self.write(partly_logged(start=100), session(200, sid="alone"))
        code, lines = self.logged(500)
        self.assertEqual(code, 3)
        hits = [x for x in lines if x.startswith("ALARM session")]
        self.assertEqual(len(hits), 2, "the login before the gap and the one long after it")

    def uncertain_for(self, notice_at):
        """Seconds from two notices without a closing line to the first run that
        judges a whole login again."""
        self.tearDown()
        self.setUp()
        self.run_at(notice_at - 300)
        lines = [notice(notice_at), notice(notice_at, CONN_FORMAT)]
        for now in range(notice_at + 300, notice_at + 3 * 86400, 300):
            login = session(now - 150, sid=f"s{now}")
            self.write(*lines, login)
            with unittest.mock.patch.object(sva, "_log") as log:
                self.run_at(now)
            if any(c.args[0].startswith("ALARM session ") for c in log.call_args_list):
                return now - notice_at
        return None

    def test_open_notices_end_with_the_read_window(self):
        # They count only while they are read. The read starts at 23:00Z: one
        # hour before the UTC day of the hour before the judged interval.
        eleven_pm = 15 * 3600  # T0 is 08:00Z
        longest, shortest = self.uncertain_for(eleven_pm), self.uncertain_for(eleven_pm - 300)
        self.assertLessEqual(longest, 26 * 3600 + 600 + 300)  # reads 3 minutes further back; runs come every 5
        self.assertLessEqual(shortest, 2 * 3600 + 1200)


class PagingTiming(Runner):
    """The real numbers: soc-alarm-sessions and vigil both run on
    OnUnitActiveSec=5min (period 300 s plus up to 30 s timer accuracy and run
    time), and both sessions contracts are age checks with prag 15m. A stamp
    pages when vigil samples it red (mtime 1) or older than 900 s. A single
    event must be seen red by at least two consecutive vigil samples, so one
    late sample cannot hide it and the Pi row (picat_dupa 2) still holds."""

    HOLD = 900
    PRAG = 900

    def simulate(self, event, run_period, sample_period, phase):
        stamps = {}  # name -> (healthy, virtual mtime)
        clock = {"now": 0.0}

        def fake_signal(path, healthy):
            open(path, "a").close()  # the stamp exists, as after a real write
            stamps[os.path.basename(path)] = (healthy, clock["now"])

        runs = [T0 + 200 + k * run_period for k in range(40)]
        with unittest.mock.patch.object(sva, "write_signal", fake_signal), \
                unittest.mock.patch.object(sva, "_log"):
            for i, r in enumerate(runs):
                if i == 2:
                    event(r)
                clock["now"] = r
                code = self.run_at(r - T0)
                with unittest.mock.patch.dict(os.environ, {"EXIT_CODE": "exited", "EXIT_STATUS": str(code)}):
                    sva.main(["sessions-stamp", "--state-dir", self.state, "--hold", str(self.HOLD),
                              "--now", str(r)])
                stamps[f"at-{r}"] = dict(stamps)
        samples = [runs[1] + phase + k * sample_period for k in range(30)]

        def red(name, s):
            last = [r for r in runs if r <= s]
            snap = stamps[f"at-{last[-1]}"]
            healthy, mtime = snap[name]
            return not healthy or s - mtime >= self.PRAG
        return samples, red

    def assert_two_red_samples(self, name, event):
        for run_period in (300, 330):
            for sample_period in (300, 330):
                for phase in range(0, 330, 15):
                    with self.subTest(name=name, run=run_period, sample=sample_period, phase=phase):
                        self.tearDown()
                        self.setUp()
                        samples, red = self.simulate(event, run_period, sample_period, phase)
                        seen = [red(name, s) for s in samples]
                        best = run = 0
                        for x in seen:
                            run = run + 1 if x else 0
                            best = max(best, run)
                        self.assertGreaterEqual(best, 2, seen)

    def test_one_unreadable_line_is_sampled_red_twice(self):
        def event(r):
            self.write(ts(r - T0 - 150, None))
        self.assert_two_red_samples("sessions-clean", event)

    def test_one_undeclared_session_is_sampled_red_twice(self):
        def event(r):
            self.write(session(r - T0 - 150))
        self.assert_two_red_samples("sessions-hits-clean", event)

    def test_hit_stamp_never_goes_stale_during_an_error_hold(self):
        # An error alone must not also look like an undeclared session.
        def event(r):
            self.write(ts(r - T0 - 150, None))
        for run_period in (300, 330):
            for phase in range(0, 330, 30):
                with self.subTest(run=run_period, phase=phase):
                    self.tearDown()
                    self.setUp()
                    samples, red = self.simulate(event, run_period, 300, phase)
                    self.assertEqual([s for s in samples if red("sessions-hits-clean", s)], [])

    def test_an_evaluator_crash_is_held_like_an_error(self):
        self.run_at(200)
        with unittest.mock.patch.object(sva, "resolve_diag_uid", side_effect=RuntimeError("no diag")):
            self.assertEqual(self.run_at(500), 6)  # bit 4: the run did not complete
        self.assertEqual(self.run_at(800), 2)
        self.assertEqual(self.run_at(500 + 901), 0)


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

    def test_hit_and_error_reds_both(self):
        self.stamp("exited", "0")
        before = self.mtime("sessions-clean")
        os.utime(os.path.join(self.d, "sessions-clean"), (before - 3600, before - 3600))
        self.stamp("exited", "3")
        self.assertEqual(self.mtime("sessions-hits-clean"), 1)
        self.assertEqual(self.mtime("sessions-clean"), 1)

    def test_hit_reds_hits_and_greens_health(self):
        self.stamp("exited", "1")
        self.assertEqual(self.mtime("sessions-hits-clean"), 1)
        self.assertGreater(self.mtime("sessions-clean"), 1)

    def test_error_alone_greens_the_hit_stamp(self):
        self.stamp("exited", "1")
        self.stamp("exited", "2")
        self.assertGreater(self.mtime("sessions-hits-clean"), 1)

    def test_a_crash_leaves_the_hit_stamp_unchanged(self):
        self.stamp("exited", "1")
        self.stamp("exited", "6")
        self.assertEqual(self.mtime("sessions-hits-clean"), 1)
        self.assertEqual(self.mtime("sessions-clean"), 1)

    def test_evaluator_error_reds_health_at_once(self):
        self.stamp("exited", "0")
        self.stamp("exited", "2")
        self.assertEqual(self.mtime("sessions-clean"), 1)

    def test_a_kill_leaves_health_to_go_stale(self):
        self.stamp("exited", "0")
        before = self.mtime("sessions-clean")
        os.utime(os.path.join(self.d, "sessions-clean"), (before - 3600, before - 3600))
        self.stamp("killed", "TERM")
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

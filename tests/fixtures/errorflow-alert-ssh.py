"""Exercise only the loopback SSH listeners and generated keys in the NixOS VM."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager, suppress
import logging
import os
from pathlib import Path
import signal
import socket
import subprocess
import threading
import time

import paramiko


RELAY_UNIT = "errorflow-alert-sshd.service"
CGROUP = Path("/sys/fs/cgroup/system.slice") / RELAY_UNIT
CEILING = 32
RECOVERY_TIMEOUT = 45  # Allow the relay's 30-second accumulated penalty to expire.
HOST = "127.0.0.1"
PORT = 2223
SOURCE = "100.64.0.9"


class Keepalives(logging.Handler):
    def __init__(self):
        super().__init__()
        self.replies = 0
        self.channel_replies = 0

    def emit(self, record):
        message = record.getMessage()
        if message == '[chan 0] Unhandled channel request "keepalive@openssh.com"':
            self.channel_replies += 1
            self.replies += 1
        elif message == 'Rejecting "keepalive@openssh.com" global request from server.':
            self.replies += 1


@contextmanager
def relay_connection(open_session, log_channel="paramiko.transport"):
    with socket.create_connection((HOST, PORT), timeout=4, source_address=(SOURCE, 0)) as sock:
        with paramiko.SSHClient() as client:
            client.set_log_channel(log_channel)
            client.load_host_keys("/tmp/pins")
            client.connect(
                HOST, port=PORT, sock=sock, username="errorflow-alert",
                key_filename="/tmp/relay-key", allow_agent=False, look_for_keys=False,
                banner_timeout=4, auth_timeout=4,
            )
            transport = client.get_transport()
            assert transport.is_authenticated()
            if open_session:
                with transport.open_session(timeout=4) as channel:
                    assert channel.active and not channel.closed
                    yield transport
            else:
                yield transport


def reconnect(stop, open_session):
    log = logging.getLogger("paramiko.fixture.reconnect")
    last_attempt = None
    while not stop.is_set():
        last_attempt = time.monotonic()
        try:
            with relay_connection(open_session, log.name) as transport:
                while transport.is_active() and not stop.wait(0.1):
                    pass
        except (EOFError, OSError, paramiko.SSHException):
            # The service may refuse connections while it has no free tasks.
            pass
        stop.wait(0.25)
    return last_attempt


def owner_login():
    result = subprocess.run(
        ["ssh", "-F", "/dev/null", "-nT", "-b", SOURCE, "-p", "2222",
         "-i", "/tmp/owner-key", "-oBatchMode=yes", "-oIdentitiesOnly=yes",
         "-oStrictHostKeyChecking=yes", "-oUserKnownHostsFile=/tmp/pins",
         "-oGlobalKnownHostsFile=/dev/null", "-oConnectTimeout=3", f"alexandru@{HOST}", "id -un"],
        check=True, capture_output=True, text=True, timeout=6,
    )
    assert result.stdout.strip() == "alexandru", result.stdout


def track_keepalives(name):
    logger = logging.getLogger(f"paramiko.fixture.{name}")
    logger.setLevel(logging.DEBUG)
    keepalives = Keepalives()
    logger.addHandler(keepalives)
    return logger.name, keepalives


def pause_submitter(stack, paused, started):
    while time.monotonic() < started + 4:
        children = subprocess.run(
            ["pgrep", "-u", "errorflow-alert", "-f", "/bin/errorflow-alert-submit$"],
            capture_output=True, text=True, check=False,
        ).stdout.split()
        new_children = set(map(int, children)) - paused
        if new_children:
            (pid,) = new_children
            os.kill(pid, signal.SIGSTOP)

            def kill_submitter():
                with suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)

            stack.callback(kill_submitter)
            cgroup = CGROUP.relative_to("/sys/fs/cgroup")
            assert Path(f"/proc/{pid}/cgroup").read_text().strip() == f"0::/{cgroup}"
            paused.add(pid)
            return
        time.sleep(0.1)
    raise AssertionError("forced command did not start a new submitter")


def rejected_forks():
    return int(dict(line.split() for line in (CGROUP / "pids.events").read_text().splitlines())["max"])


def relay_diagnostics():
    counters = {}
    for name in ("pids.current", "pids.peak", "pids.events", "memory.peak", "memory.events", "memory.swap.events"):
        try:
            counters[name] = (CGROUP / name).read_text().split()
        except OSError as exc:
            counters[name] = str(exc)
    try:
        service = subprocess.check_output(
            ["systemctl", "show", "-p", "MainPID,NRestarts,Result", RELAY_UNIT],
            text=True, timeout=5,
        ).splitlines()
    except (OSError, subprocess.SubprocessError) as exc:
        service = str(exc)
    try:
        journal = subprocess.check_output(
            ["journalctl", "-b", "-u", RELAY_UNIT, "--no-pager", "-o", "short-monotonic"],
            text=True, timeout=5,
        )
        penalties = [line for line in journal.splitlines() if "penalt" in line.lower()][-20:]
    except (OSError, subprocess.SubprocessError) as exc:
        penalties = str(exc)
    return f"cgroup={counters}, sshd={service}, sshd penalty journal={penalties}"


def check_recovery():
    deadline = time.monotonic() + RECOVERY_TIMEOUT
    for open_session in (False, True):
        last_error = None
        while time.monotonic() < deadline:
            try:
                with relay_connection(open_session):
                    if time.monotonic() < deadline:
                        break
            except (EOFError, OSError, paramiko.SSHException) as exc:
                last_error = exc
                time.sleep(0.25)
        else:
            raise AssertionError(
                f"relay did not recover within {RECOVERY_TIMEOUT}s (session channel={open_session}, "
                f"last error={last_error!r}, {relay_diagnostics()})"
            )
    while time.monotonic() < deadline:
        if int((CGROUP / "pids.current").read_text()) < CEILING:
            return
        time.sleep(0.1)
    raise AssertionError(
        f"relay tasks did not drop below {CEILING} within {RECOVERY_TIMEOUT}s ({relay_diagnostics()})"
    )


def check_running_session_timeout(transport, channel, keepalives, started):
    while not channel.closed and time.monotonic() < started + 27:
        time.sleep(0.1)
    assert channel.closed and transport.is_active(), "idle exec channel did not close independently"
    assert time.monotonic() - started >= 18, "idle exec channel closed before its configured timeout"
    assert keepalives.channel_replies, "idle exec channel did not answer a channel keepalive"


def main():
    assert (CGROUP / "pids.max").read_text().strip() == str(CEILING)
    assert (CGROUP / "memory.max").read_text().strip() == str(128 * 1024 * 1024)
    # During the test the relay can refuse admission as its own cgroup fills.
    logging.getLogger("paramiko.fixture.reconnect").setLevel(logging.CRITICAL)
    with ExitStack() as stack:
        # Keep the real submitters idle past their 12-second socket deadline.
        sender = ["systemctl", "kill", "--kill-whom=main", "errorflow-alert-send.service"]
        subprocess.run([*sender, "--signal=STOP"], check=True)
        stack.callback(subprocess.run, [*sender, "--signal=CONT"], check=True)
        active = []
        paused = set()
        for index in range(2):
            log_channel, keepalives = track_keepalives(f"active.{index}")
            transport = stack.enter_context(relay_connection(False, log_channel))
            channel = stack.enter_context(transport.open_session(timeout=4))
            channel.exec_command("I-relay-probe tool relay:probe")
            exec_started = time.monotonic()
            pause_submitter(stack, paused, exec_started)
            active.append((transport, channel, keepalives, exec_started))
        initial = []
        for index in range(6):
            log_channel, keepalives = track_keepalives(f"initial.{index}")
            # Half have accepted session channels waiting for a shell or exec request.
            transport = stack.enter_context(relay_connection(index % 2 == 1, log_channel))
            initial.append((transport, keepalives))
        assert all(transport.is_active() for transport, _ in initial)
        assert int((CGROUP / "pids.current").read_text()) >= 1 + len(initial) + len(active)
        baseline_rejections = rejected_forks()
        started = time.monotonic()
        saw_overlap = False
        initial_closed = None
        with ThreadPoolExecutor(max_workers=20 + len(active)) as workers:
            stop = threading.Event()
            timeouts = [workers.submit(check_running_session_timeout, *session) for session in active]
            runs = [workers.submit(reconnect, stop, index % 2 == 1) for index in range(20)]
            try:
                while time.monotonic() < started + 38:
                    owner_login()
                    assert 1 <= int((CGROUP / "pids.current").read_text()) <= CEILING
                    if initial_closed is None and not any(transport.is_active() for transport, _ in initial):
                        initial_closed = time.monotonic()
                    saw_overlap |= (
                        all(transport.is_active() for transport, _ in initial)
                        and all(
                            transport.is_active() and not channel.closed and keepalives.channel_replies
                            for transport, channel, keepalives, _ in active
                        )
                        and rejected_forks() > baseline_rejections
                    )
                    time.sleep(2)
                assert saw_overlap, "owner login did not overlap both unused cohorts, active channels and rejected forks"
                for timeout in timeouts:
                    timeout.result()
                for transport, keepalives in initial:
                    assert not transport.is_active(), "initial connection outlived its unused timeout"
                    assert keepalives.replies >= 1, "initial connection did not answer a server keepalive"
                if initial_closed is None:
                    initial_closed = time.monotonic()
                assert int((CGROUP / "pids.peak").read_text()) <= CEILING
                assert rejected_forks() > baseline_rejections
            finally:
                stop.set()
            attempts = [run.result() for run in runs]
            for mode in (0, 1):
                timestamps = [timestamp for timestamp in attempts[mode::2] if timestamp is not None]
                assert any(timestamp > max(started + 20, initial_closed) for timestamp in timestamps), (
                    f"no reconnect attempt past the timeout window (session channel={bool(mode)}, "
                    f"initial connections closed at {initial_closed - started:.2f}s, "
                    f"last attempts at {[round(timestamp - started, 2) for timestamp in timestamps]}s, "
                    f"{relay_diagnostics()})"
                )
    # The key holder can fill the relay's task cgroup with pre-auth sessions and
    # prevent further relay logins during the flood. Verify admission once the
    # reconnect workers have stopped and the load connections have closed.
    check_recovery()
    owner_login()


if __name__ == "__main__":
    main()

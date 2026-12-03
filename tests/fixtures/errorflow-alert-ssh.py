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


CGROUP = Path("/sys/fs/cgroup/system.slice/errorflow-alert-sshd.service")
CEILING = 32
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
    connected = []
    while not stop.is_set():
        try:
            with relay_connection(open_session, log.name) as transport:
                connected.append(time.monotonic())
                while transport.is_active() and not stop.wait(0.1):
                    pass
        except (EOFError, OSError, paramiko.SSHException):
            # The service may refuse connections while it has no free tasks.
            pass
        stop.wait(0.25)
    return connected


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


def reconnect_failure(mode, connected, started, initial_closed):
    timings = [[round(timestamp - started, 2) for timestamp in cohort] for cohort in connected]
    counters = {}
    for name in ("pids.peak", "pids.events", "memory.peak", "memory.events", "memory.swap.events"):
        try:
            counters[name] = (CGROUP / name).read_text().split()
        except OSError as exc:
            counters[name] = str(exc)
    try:
        service = subprocess.check_output(
            ["systemctl", "show", "-p", "MainPID,NRestarts,Result", "errorflow-alert-sshd.service"],
            text=True, timeout=5,
        ).splitlines()
    except (OSError, subprocess.SubprocessError) as exc:
        service = str(exc)
    return (
        "no replacement connection authenticated after the initial timeouts "
        f"(session channel={bool(mode)}, all initial connections observed closed at {initial_closed}s, "
        f"reconnects without/with a channel at {timings}s, cgroup={counters}, "
        f"sshd={service})"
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
                        initial_closed = round(time.monotonic() - started, 2)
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
                    initial_closed = round(time.monotonic() - started, 2)
                assert int((CGROUP / "pids.peak").read_text()) <= CEILING
                assert rejected_forks() > baseline_rejections
            finally:
                stop.set()
            connected = [
                [timestamp for run in runs[mode::2] for timestamp in run.result()]
                for mode in (0, 1)
            ]
            for mode, timestamps in enumerate(connected):
                assert any(timestamp > started + 20 for timestamp in timestamps), reconnect_failure(
                    mode, connected, started, initial_closed
                )
    owner_login()


if __name__ == "__main__":
    main()

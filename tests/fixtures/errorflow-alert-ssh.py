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

    def emit(self, record):
        if record.getMessage() in (
            'Rejecting "keepalive@openssh.com" global request from server.',
            '[chan 0] Unhandled channel request "keepalive@openssh.com"',
        ):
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


def check_running_session_timeout():
    # Suspend the fixture's sender and submitter so the real exec channel stays
    # idle past the submitter's 12-second deadline. No relay code is replaced.
    sender = ["systemctl", "kill", "--kill-whom=main", "errorflow-alert-send.service"]
    subprocess.run([*sender, "--signal=STOP"], check=True)
    pid = None
    logger = logging.getLogger("paramiko.fixture.active_session")
    logger.setLevel(logging.DEBUG)
    keepalives = Keepalives()
    logger.addHandler(keepalives)
    try:
        with relay_connection(False, logger.name) as transport, transport.open_session(timeout=4) as channel:
            channel.exec_command("I-relay-probe tool relay:probe")
            started = time.monotonic()
            while time.monotonic() < started + 4:
                children = subprocess.run(
                    ["pgrep", "-u", "errorflow-alert", "-f", "/bin/errorflow-alert-submit$"],
                    capture_output=True, text=True, check=False,
                ).stdout.split()
                if children:
                    (child,) = children
                    pid = int(child)
                    os.kill(pid, signal.SIGSTOP)
                    break
                time.sleep(0.1)
            assert pid is not None, "forced command did not start the submitter"
            cgroup = CGROUP.relative_to("/sys/fs/cgroup")
            assert Path(f"/proc/{pid}/cgroup").read_text().strip() == f"0::/{cgroup}"
            while not channel.closed and time.monotonic() < started + 27:
                time.sleep(0.1)
            assert channel.closed and transport.is_active(), "idle exec channel did not close independently"
            assert time.monotonic() - started >= 18, "idle exec channel closed before its configured timeout"
            assert keepalives.replies >= 1, "idle exec channel did not answer a server keepalive"
    finally:
        if pid is not None:
            with suppress(ProcessLookupError):
                os.kill(pid, signal.SIGKILL)
        subprocess.run([*sender, "--signal=CONT"], check=True)


def main():
    assert (CGROUP / "pids.max").read_text().strip() == str(CEILING)
    assert (CGROUP / "memory.max").read_text().strip() == str(128 * 1024 * 1024)
    check_running_session_timeout()
    # During the test the relay can refuse admission as its own cgroup fills.
    logging.getLogger("paramiko.fixture.reconnect").setLevel(logging.CRITICAL)
    with ExitStack() as stack:
        initial = []
        for index in range(6):
            logger = logging.getLogger(f"paramiko.fixture.initial.{index}")
            logger.setLevel(logging.DEBUG)
            keepalives = Keepalives()
            logger.addHandler(keepalives)
            # Half have accepted session channels waiting for a shell or exec request.
            transport = stack.enter_context(relay_connection(index % 2 == 1, logger.name))
            initial.append((transport, keepalives))
        assert all(transport.is_active() for transport, _ in initial)
        assert int((CGROUP / "pids.current").read_text()) >= 1 + len(initial)
        started = time.monotonic()
        with ThreadPoolExecutor(max_workers=20) as workers:
            stop = threading.Event()
            runs = [workers.submit(reconnect, stop, index % 2 == 1) for index in range(20)]
            try:
                while time.monotonic() < started + 38:
                    owner_login()
                    assert 1 <= int((CGROUP / "pids.current").read_text()) <= CEILING
                    time.sleep(2)
                for transport, keepalives in initial:
                    assert not transport.is_active(), "initial connection outlived its unused timeout"
                    assert keepalives.replies >= 1, "initial connection did not answer a server keepalive"
                assert int((CGROUP / "pids.peak").read_text()) <= CEILING
                assert int(dict(line.split() for line in (CGROUP / "pids.events").read_text().splitlines())["max"]) > 0
            finally:
                stop.set()
            for mode in (0, 1):
                assert any(
                    timestamp > started + 20 for run in runs[mode::2] for timestamp in run.result()
                ), "no replacement connection authenticated after the initial timeouts"
    owner_login()


if __name__ == "__main__":
    main()

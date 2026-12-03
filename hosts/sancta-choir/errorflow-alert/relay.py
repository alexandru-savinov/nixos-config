"""Forced-command client and socket-activated sender for urgent alert IDs."""

import contextlib
import fcntl
import io
import json
import os
from pathlib import Path
import pwd
import re
import socket
import sqlite3
import struct
import sys
import syslog
import tempfile
import time
from typing import NamedTuple


SOCKET = "/run/errorflow-alert.sock"
LOG_STAMP = "/run/errorflow-alert-log/stamp"
MAX_INPUT = 140
COMMAND = re.compile(
    rb"\A([IC]-[A-Za-z0-9-]{1,40}) (owner-correction|peer|agent|ci|alert|deadline|deadman|tool|recheck|legacy) (item:[ic]-[a-z0-9-]{1,40}|relay:probe)\Z"
)
PROBE = b"I-relay-probe tool relay:probe"
OK, REJECTED, LIMITED, UNCONFIRMED, TEMPORARY = 0, 2, 3, 4, 75
RESPONSES = {
    OK: "errorflow alert ok",
    REJECTED: "errorflow alert rejected",
    LIMITED: "errorflow alert rate-limited",
    UNCONFIRMED: "errorflow alert unconfirmed",
    TEMPORARY: "errorflow alert temporarily unavailable",
}
HOUR = 3600
DAY = 24 * HOUR
LEDGER_LOCK_TIMEOUT = 3


class Request(NamedTuple):
    id: str
    source: str
    key: str

    def message(self):
        return (
            f"errorflow URGENT {self.id} ({self.source}, {self.key}). "
            f"Details on the Mac in errorflow/out/URGENT-{self.id}.md."
        )


class Rejected(ValueError):
    pass


class Unavailable(RuntimeError):
    pass


class CorruptLedger(RuntimeError):
    pass


def validate(raw):
    if not raw:
        raise Rejected("missing-command")
    if len(raw) > MAX_INPUT:
        raise Rejected("command-too-long")
    if not raw.isascii():
        raise Rejected("non-ascii")
    match = COMMAND.fullmatch(raw)
    if match is None:
        raise Rejected("invalid-command")
    if raw != PROBE and match[3] != b"item:" + match[1].lower():
        raise Rejected("key-mismatch")
    return Request(*(field.decode("ascii") for field in match.groups()))


def submit_log(reason):
    # Every SSH session is a new process. Throttle across sessions on this boot.
    try:
        with open(LOG_STAMP, "r+", encoding="ascii") as stamp:
            fcntl.flock(stamp, fcntl.LOCK_EX | fcntl.LOCK_NB)
            now = time.monotonic()
            if now - float(stamp.read() or "-10") < 10:
                return
            stamp.seek(0)
            stamp.write(str(now))
            stamp.truncate()
            stamp.flush()
            syslog.openlog("errorflow-alert-submit", facility=syslog.LOG_AUTHPRIV)
            syslog.syslog(syslog.LOG_NOTICE, f"reason={reason}")
    except (OSError, ValueError):
        pass


def set_deadline(conn, deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError
    conn.settimeout(remaining)


def submit():
    raw = os.environb.get(b"SSH_ORIGINAL_COMMAND")
    try:
        if len(sys.argv) != 1:
            raise Rejected("unexpected-arguments")
        validate(raw)
    except Rejected as error:
        submit_log(str(error))
        print(RESPONSES[REJECTED])
        return REJECTED

    # Allow for command parsing, ledger contention, and the 6s HTTPS timeout.
    deadline = time.monotonic() + 12
    status = TEMPORARY
    # Once sending starts, a lost reply cannot distinguish admission from
    # rejection. Treat it as unknown so a replay uses the same ID.
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            set_deadline(client, deadline)
            client.connect(SOCKET)
            status = UNCONFIRMED
            set_deadline(client, deadline)
            client.sendall(raw)
            client.shutdown(socket.SHUT_WR)
            set_deadline(client, deadline)
            reply = client.recv(1)
            if reply and reply[0] in RESPONSES:
                status = reply[0]
    except OSError:
        submit_log(f"socket-status-{status}")
    print(RESPONSES[status])
    return status


def log(reason):
    print(reason, file=sys.stderr, flush=True)


def read_command(conn):
    deadline = time.monotonic() + 1
    data = bytearray()
    while len(data) <= MAX_INPUT:
        set_deadline(conn, deadline)
        chunk = conn.recv(MAX_INPUT + 1 - len(data))
        if not chunk:
            break
        data.extend(chunk)
    return bytes(data)


def sync_directory(path):
    directory = os.open(path, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def mark(path):
    with path.open("xb") as marker:
        os.fsync(marker.fileno())
    sync_directory(path.parent)


SCHEMA = """
BEGIN IMMEDIATE;
CREATE TABLE items (
    id TEXT PRIMARY KEY,
    first_seen REAL NOT NULL,
    attempts INTEGER NOT NULL CHECK (attempts BETWEEN 0 AND 2),
    status INTEGER NOT NULL CHECK (status IN (0, 3, 4))
);
CREATE TABLE reservations (reserved_at REAL NOT NULL);
CREATE TABLE overflow (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    pending INTEGER NOT NULL CHECK (pending >= 0),
    last_summary REAL,
    summary_retry INTEGER NOT NULL DEFAULT 0 CHECK (summary_retry IN (0, 1))
);
INSERT INTO overflow (singleton, pending) VALUES (1, 0);
PRAGMA user_version = 2;
COMMIT;
"""


class Ledger:
    def __init__(self, directory):
        self.directory = directory
        self.path = directory / "relay.sqlite3"
        self.initialized = directory / "initialized"
        self.blocked = directory / "recovery-required"

    @contextlib.contextmanager
    def open(self):
        # The listener and timer share this lock through HTTPS and settlement.
        # A crash drops it, leaving the committed reservation as unknown.
        with (self.directory / "lock").open("ab") as lock:
            deadline = time.monotonic() + LEDGER_LOCK_TIMEOUT
            while (remaining := deadline - time.monotonic()) > 0:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    time.sleep(min(0.05, remaining))
            else:
                raise Unavailable("ledger-busy")

            if self.blocked.exists():
                raise Unavailable("ledger-recovery-required")
            first_start = not self.initialized.exists()
            paths = [self.path] + [
                self.directory / (self.path.name + suffix)
                for suffix in ("-journal", "-wal", "-shm")
            ]
            if first_start:
                if any(path.exists() for path in paths):
                    raise Unavailable("ledger-unmarked")
                # Persist this before creating SQLite files. An interrupted
                # initialization requires recovery and cannot reset the budget.
                mark(self.initialized)
            elif not self.path.is_file():
                raise Unavailable("ledger-missing")

            try:
                if not first_start:
                    with self.path.open("rb") as database:
                        if database.read(16) != b"SQLite format 3\0":
                            raise CorruptLedger
                mode = "rwc" if first_start else "rw"
                with contextlib.closing(sqlite3.connect(
                    f"{self.path.as_uri()}?mode={mode}", uri=True, timeout=0
                )) as db:
                    db.execute("PRAGMA synchronous = FULL")
                    if first_start:
                        db.executescript(SCHEMA)
                        sync_directory(self.directory)
                    version = db.execute("PRAGMA user_version").fetchone()
                    tables = {row[0] for row in db.execute(
                        "SELECT name FROM sqlite_schema WHERE type = 'table'"
                    )}
                    if (version not in ((1,), (2,)) or tables != {"items", "reservations", "overflow"}
                            or db.execute("PRAGMA quick_check(1)").fetchone() != ("ok",)
                            or db.execute("SELECT singleton FROM overflow").fetchall() != [(1,)]):
                        raise CorruptLedger
                    if version == (1,):
                        # V1 cannot distinguish a failed summary from a confirmed
                        # one followed by new overflow. Keep its existing cooldown.
                        with db:
                            db.execute("BEGIN IMMEDIATE")
                            db.execute("""
                                ALTER TABLE overflow ADD COLUMN summary_retry
                                INTEGER NOT NULL DEFAULT 0 CHECK (summary_retry IN (0, 1))
                            """)
                            db.execute("PRAGMA user_version = 2")
                    yield db
            except (CorruptLedger, sqlite3.DatabaseError) as error:
                if not isinstance(error, CorruptLedger) and (
                    getattr(error, "sqlite_errorcode", 0) & 0xFF
                ) not in (sqlite3.SQLITE_CORRUPT, sqlite3.SQLITE_NOTADB):
                    raise
                # Block before moving any file so a partial quarantine cannot
                # leave a usable main database without its SQLite journal.
                log("reason=ledger-corrupt")
                mark(self.blocked)
                quarantine = Path(tempfile.mkdtemp(prefix="corrupt-", dir=self.directory))
                for path in paths:
                    if path.exists():
                        path.rename(quarantine / path.name)
                sync_directory(quarantine)
                sync_directory(self.directory)
                raise Unavailable("ledger-recovery-required") from None


def reserve(db, request, now):
    """Return (status, optional message) after recording admission durably."""
    with db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("DELETE FROM items WHERE first_seen <= ?", (now - DAY,))
        db.execute("DELETE FROM reservations WHERE reserved_at <= ?", (now - DAY,))
        item = None
        if request is not None:
            item = db.execute(
                "SELECT attempts, status FROM items WHERE id = ?", (request.id,)
            ).fetchone()
            if item is not None and (item[1] != UNCONFIRMED or item[0] == 2):
                return item[1], None

        hourly, daily = db.execute(
            "SELECT count(CASE WHEN reserved_at > ? THEN 1 END), count(*) FROM reservations",
            (now - HOUR,),
        ).fetchone()
        full = hourly >= 5 or daily >= 20
        pending, last_summary, summary_retry = db.execute(
            "SELECT pending, last_summary, summary_retry FROM overflow"
        ).fetchone()
        summary_interval = HOUR if summary_retry else DAY
        if not full and pending and (last_summary is None or last_summary <= now - summary_interval):
            # Reserve the retry state with the quota, so interruption also counts.
            db.execute("UPDATE overflow SET last_summary = ?, summary_retry = ?", (now, 1 - summary_retry))
            db.execute("INSERT INTO reservations VALUES (?)", (now,))
            log(f"event=overflow-reserved count={pending}")
            status = OK if request is None else TEMPORARY
            return status, f"errorflow URGENT: {pending} more items rate-limited"

        if request is None:
            return OK, None
        if item is None and db.execute("SELECT count(*) FROM items").fetchone()[0] >= 4096:
            return TEMPORARY, None
        if full:
            if item is not None:
                # A failed attempt still has its original retry window.
                return TEMPORARY, None
            db.execute("INSERT INTO items VALUES (?, ?, 0, ?)", (request.id, now, LIMITED))
            db.execute("UPDATE overflow SET pending = pending + 1")
            log("event=item-rate-limited")
            return LIMITED, None

        db.execute("INSERT INTO reservations VALUES (?)", (now,))
        db.execute("""
            INSERT INTO items VALUES (?, ?, 1, ?)
            ON CONFLICT(id) DO UPDATE SET attempts = attempts + 1
        """, (request.id, now, UNCONFIRMED))
        return UNCONFIRMED, request.message()


def deliver(db, request, send, now):
    status, message = reserve(db, request, now)
    if message is None:
        return status
    sent = send(message)
    log("delivery=confirmed" if sent else "delivery=unconfirmed")
    on_failure = UNCONFIRMED if request is None else status
    if not sent:
        return on_failure
    try:
        with db:
            if status == UNCONFIRMED:
                db.execute("UPDATE items SET status = ? WHERE id = ?", (OK, request.id))
            else:
                # The ledger lock prevents new overflow entries during the send.
                db.execute("UPDATE overflow SET pending = 0, summary_retry = 0")
    except sqlite3.Error:
        log("reason=ledger-settlement-failed")
        return on_failure
    return OK if status == UNCONFIRMED else status


def read_credential():
    with (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "telegram-env").open("rb") as file:
        raw = file.read(4097)
    if len(raw) > 4096:
        raise Unavailable("credential-invalid")
    values = {}
    for line in raw.decode("ascii").splitlines():
        name, equal, value = line.partition("=")
        name = name.strip()
        if name not in {"TELEGRAM_BOT_TOKEN", "TELEGRAM_CHAT_ID"}:
            continue
        value = value.strip()
        if len(value) >= 2 and value[0] in "\"'" and value[-1] == value[0]:
            value = value[1:-1]
        if not equal or name in values:
            raise Unavailable("credential-invalid")
        values[name] = value
    token = values.get("TELEGRAM_BOT_TOKEN", "")
    chat = values.get("TELEGRAM_CHAT_ID", "")
    if not re.fullmatch(r"[0-9]+:[A-Za-z0-9_-]+", token) or not re.fullmatch(
        r"-?[0-9]+|@[A-Za-z0-9_]+", chat
    ):
        raise Unavailable("credential-invalid")
    return token, chat


def telegram_sender(token, chat):
    import pycurl

    def send(message):
        response = io.BytesIO()

        def write(chunk):
            if response.tell() + len(chunk) > 65536:
                return 0
            return response.write(chunk)

        body = json.dumps({
            "chat_id": chat,
            "text": message,
            "link_preview_options": {"is_disabled": True},
        }).encode("ascii")
        try:
            with contextlib.closing(pycurl.Curl()) as curl:
                curl.setopt(pycurl.URL, f"https://api.telegram.org/bot{token}/sendMessage")
                curl.setopt(pycurl.PROXY, "")
                curl.setopt(pycurl.FOLLOWLOCATION, 0)
                curl.setopt(pycurl.SSL_VERIFYPEER, 1)
                curl.setopt(pycurl.SSL_VERIFYHOST, 2)
                curl.setopt(pycurl.CAINFO, "@caBundle@")
                curl.setopt(pycurl.NOSIGNAL, 1)
                curl.setopt(pycurl.HTTP_VERSION, pycurl.CURL_HTTP_VERSION_1_1)
                curl.setopt(pycurl.CONNECTTIMEOUT_MS, 2000)
                curl.setopt(pycurl.TIMEOUT_MS, 6000)
                curl.setopt(pycurl.HTTPHEADER, ["Content-Type: application/json"])
                curl.setopt(pycurl.POSTFIELDS, body)
                curl.setopt(pycurl.WRITEFUNCTION, write)
                curl.perform()
                if not 200 <= curl.getinfo(pycurl.RESPONSE_CODE) < 300:
                    return False
            result = json.loads(response.getvalue())
            return isinstance(result, dict) and result.get("ok") is True
        except (pycurl.error, ValueError, RecursionError):
            return False

    return send


def operate(ledger, send, request=None):
    if send is None:
        return TEMPORARY
    try:
        with ledger.open() as db:
            if request is not None and request.key == "relay:probe":
                return OK
            return deliver(db, request, send, time.time())
    except Unavailable as error:
        log(f"reason={error}")
    except (OSError, sqlite3.Error):
        log("reason=ledger-io")
    return TEMPORARY


def serve(listener, uid, ledger, send):
    while True:
        conn, _ = listener.accept()
        with conn:
            try:
                peer = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("iII"))
                if struct.unpack("iII", peer)[1] != uid:
                    raise Rejected("wrong-peer")
                request = validate(read_command(conn))
                status = operate(ledger, send, request)
            except Rejected as error:
                log(f"reason={error}")
                status = REJECTED
            except OSError:
                log("reason=socket-read")
                status = TEMPORARY
            try:
                conn.settimeout(0.25)
                conn.sendall(bytes([status]))
            except OSError:
                log("reason=socket-reply")
            log(f"status={status}")


def sender():
    ledger = Ledger(Path(os.environ["STATE_DIRECTORY"]))
    if sys.argv[1:] == ["--init-ledger"]:
        try:
            with ledger.open():
                return OK
        except Unavailable as error:
            log(f"reason=startup-ledger-unavailable detail={error}")
        except (sqlite3.Error, OSError):
            log("reason=startup-ledger-unavailable detail=ledger-io")
        return TEMPORARY

    try:
        send = telegram_sender(*read_credential())
    except (OSError, KeyError, ValueError, Unavailable, ImportError):
        log("reason=credential-or-client-unavailable")
        send = None
    if sys.argv[1:] == ["--overflow"]:
        return operate(ledger, send)
    if sys.argv[1:] or (
        os.environ.get("LISTEN_PID"), os.environ.get("LISTEN_FDS")
    ) != (str(os.getpid()), "1"):
        log("reason=missing-activation-socket")
        return TEMPORARY
    with socket.socket(fileno=3) as listener:
        serve(listener, pwd.getpwnam("errorflow-alert").pw_uid, ledger, send)


if __name__ == "__main__":
    sys.exit(submit() if Path(sys.argv[0]).name == "errorflow-alert-submit" else sender())

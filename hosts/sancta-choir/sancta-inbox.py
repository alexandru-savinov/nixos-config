"""Sancta inbox protocol. The Nix entry points supply fixed directories."""
from contextlib import contextmanager
import ctypes
from datetime import datetime, timedelta, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import signal
import stat
import sys
import tempfile


LIMIT = 64 * 1024
MAX_ENVELOPES = 32
MAX_BYTES = 2 * 1024 * 1024
CAPACITY_EXIT = 75
MAX_ARCHIVED = 200
ORPHAN_ACK_RETENTION = timedelta(days=7)
ID = re.compile(r"[0-9]{8}T[0-9]{6}Z-[a-z0-9]{8}")
TIMESTAMP = re.compile(
    r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"
    r"(?:\.[0-9]{1,6})?(?:Z|[+-][0-2][0-9]:[0-5][0-9])"
)
FIELDS = {"id", "sender", "recipient", "ts", "needs_ack_by", "sha256", "body"}


class InboxFull(Exception):
    pass


def timestamp(value):
    if not TIMESTAMP.fullmatch(value):
        raise ValueError("invalid timestamp")
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate JSON field")
    return result


def envelope(raw):
    if len(raw) > LIMIT:
        raise ValueError("envelope exceeds 64 KiB")
    msg = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)
    if not isinstance(msg, dict) or msg.keys() != FIELDS:
        raise ValueError("invalid envelope fields")
    if any(not isinstance(value, str) for value in msg.values()):
        raise ValueError("envelope fields must be strings")
    if not ID.fullmatch(msg["id"]):
        raise ValueError("invalid id")
    if not msg["sender"].strip() or msg["recipient"] != "sancta":
        raise ValueError("invalid sender or recipient")
    timestamp(msg["ts"])
    timestamp(msg["needs_ack_by"])
    if hashlib.sha256(msg["body"].encode("utf-8")).hexdigest() != msg["sha256"]:
        raise ValueError("body hash mismatch")
    return msg


def read_bounded(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError("expected a regular file")
        return stream.read(LIMIT + 1)


def read_envelope(path, msg_id):
    msg = envelope(read_bounded(path))
    if msg["id"] != msg_id:
        raise ValueError("envelope id differs from filename")
    return msg


def regular(path):
    try:
        return stat.S_ISREG(path.lstat().st_mode)
    except FileNotFoundError:
        return False


def rename_exclusive(source, target):
    libc = ctypes.CDLL(None, use_errno=True)
    source, target = os.fsencode(source), os.fsencode(target)
    if sys.platform == "darwin":
        result = libc.renamex_np(source, target, ctypes.c_uint(0x4))  # RENAME_EXCL
    else:
        result = libc.renameat2(-100, source, -100, target, ctypes.c_uint(1))  # AT_FDCWD, RENAME_NOREPLACE
    if result:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))


@contextmanager
def inbox_lock(inbox, operation=fcntl.LOCK_EX):
    # The bind mount and the soul path refer to the same directory inode.
    fd = os.open(inbox, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, operation)
        yield
    finally:
        os.close(fd)


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def publish(path, data, mode=0o600, *, staging=None, replace=False):
    if staging is None:
        fd, tmp = tempfile.mkstemp(prefix=".inbox-", dir=path.parent)
    else:
        tmp = staging
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fchmod(stream.fileno(), mode)
            os.fsync(stream.fileno())
        if replace:
            os.replace(tmp, path)
        else:
            rename_exclusive(tmp, path)
        sync_directory(path.parent)
    finally:
        Path(tmp).unlink(missing_ok=True)


def publish_same(path, data):
    try:
        publish(path, data)
    except FileExistsError:
        if read_bounded(path) != data:
            raise ValueError("existing receipt or reply has different contents")


def write(inbox, raw):
    msg = envelope(raw)
    path = inbox / (msg["id"] + ".json")
    with inbox_lock(inbox):
        if timestamp(msg["needs_ack_by"]) <= datetime.now(timezone.utc):
            raise ValueError("ack deadline has passed")
        # Reuse a single staging slot even if a previous writer was killed.
        staging = inbox / ".inbox-write"
        staging.unlink(missing_ok=True)
        if any(os.path.lexists(path.with_suffix(suffix)) for suffix in (".json", ".ack", ".delivered")):
            raise FileExistsError(path)
        sizes = [existing.stat().st_size for existing in messages(inbox)
                 if not ack_matches(inbox, existing)]
        if len(sizes) >= MAX_ENVELOPES or sum(sizes) + len(raw) > MAX_BYTES:
            raise InboxFull
        # The private parent gates reads. This mode also lets an existing
        # Sancta process read without a group refresh.
        publish(path, raw, mode=0o644, staging=staging)


def messages(inbox):
    for path in sorted(inbox.iterdir()):
        if path.suffix == ".json" and ID.fullmatch(path.stem) and regular(path):
            yield path


def mark(inbox):
    while True:
        published = False
        for path in messages(inbox):
            marker = path.with_suffix(".delivered")
            with inbox_lock(inbox):
                if os.path.lexists(marker):
                    continue
                try:
                    msg = read_envelope(path, path.stem)
                except (ValueError, RecursionError, FileNotFoundError):
                    continue
                # Expiry is checked only at admission.
                publish_same(marker, (msg["sha256"] + "\n").encode("ascii"))
                published = True
        if not published:
            return


def hook(inbox):
    if not inbox.is_dir():
        return
    with inbox_lock(inbox, fcntl.LOCK_SH):
        unread = [path.stem for path in messages(inbox)
                  if regular(path.with_suffix(".delivered")) and not ack_matches(inbox, path)]
    if unread:
        print(f"{len(unread)} unread: {', '.join(unread)}")
        print("Open only the ID named in the current Remote Control nudge. "
              "Leave other unread IDs unopened unless separately nudged. "
              "If no ID was nudged, leave the inbox unopened.")


def ack(inbox, msg_id, reply):
    if not ID.fullmatch(msg_id):
        raise ValueError("invalid id")
    if len(reply) > LIMIT:
        raise ValueError("reply exceeds 64 KiB")
    lines = reply.decode("utf-8").splitlines()
    if not lines or not lines[0].startswith("STATUS:") or not lines[0][7:].strip():
        raise ValueError("reply must start with a STATUS line")
    active = inbox / (msg_id + ".json")
    archived = inbox / "archive" / active.name
    with inbox_lock(inbox):
        path = active if os.path.lexists(active) else archived
        msg = read_envelope(path, msg_id)
        sha = (msg["sha256"] + "\n").encode("ascii")
        if read_bounded(active.with_suffix(".delivered")) != sha:
            raise ValueError("delivery marker does not match envelope")
        # Publishing the reply first lets a retry finish an interrupted ack.
        publish_same(inbox / "reply" / (msg_id + ".md"), reply)
        if not ack_matches(inbox, path, msg):
            # The inbox inherits the writer group. Admission can validate a
            # receipt if Sancta stops between publishing it and archiving.
            publish(active.with_suffix(".ack"), sha, mode=0o640, replace=True)
        if path == active:
            archive_envelope(inbox, path)
        prune_archive(inbox)


def ack_sha(path):
    if not regular(path):
        return None
    try:
        raw = read_bounded(path)
    except (ValueError, FileNotFoundError, PermissionError):
        return None
    if re.fullmatch(rb"[0-9a-f]{64}\n?", raw):
        return raw.decode("ascii").strip()
    return None


def ack_matches(inbox, path, msg=None):
    received = ack_sha(inbox / (path.stem + ".ack"))
    if received is None:
        return False
    if msg is None:
        try:
            msg = read_envelope(path, path.stem)
        except (ValueError, RecursionError, FileNotFoundError):
            return False
    return received == msg["sha256"]


def archive_envelope(inbox, path):
    archive = inbox / "archive"
    rename_exclusive(path, archive / path.name)
    sync_directory(archive)
    sync_directory(inbox)


def remove_acknowledged(inbox, receipt, archived):
    replies = inbox / "reply"
    # Keep the receipt until the removals are durable. It prevents ID reuse
    # while the archive exists and lets cleanup finish an interrupted prune.
    (replies / (receipt.stem + ".md")).unlink(missing_ok=True)
    sync_directory(replies)
    receipt.with_suffix(".delivered").unlink(missing_ok=True)
    archived.unlink(missing_ok=True)
    sync_directory(archived.parent)
    sync_directory(inbox)
    receipt.unlink(missing_ok=True)
    sync_directory(inbox)


def prune_archive(inbox):
    retained = list(messages(inbox / "archive"))
    if len(retained) <= MAX_ARCHIVED:
        return
    # An envelope reaches this private directory only after a matching ack.
    def retention_order(path):
        receipt = inbox / (path.stem + ".ack")
        return (receipt if regular(receipt) else path).stat().st_mtime_ns, path.name

    for path in sorted(retained, key=retention_order, reverse=True)[MAX_ARCHIVED:]:
        remove_acknowledged(inbox, inbox / (path.stem + ".ack"), path)


def cleanup(inbox):
    cutoff = (datetime.now(timezone.utc) - ORPHAN_ACK_RETENTION).timestamp()
    with inbox_lock(inbox):
        for path in messages(inbox):
            if ack_matches(inbox, path):
                archive_envelope(inbox, path)
        prune_archive(inbox)
        for receipt in inbox.glob("*.ack"):
            if not ID.fullmatch(receipt.stem) or not regular(receipt) or receipt.stat().st_mtime > cutoff:
                continue
            active = receipt.with_suffix(".json")
            archived = inbox / "archive" / active.name
            if not os.path.lexists(active) and not os.path.lexists(archived):
                remove_acknowledged(inbox, receipt, archived)


def status(inbox):
    now = datetime.now(timezone.utc)
    result = []
    with inbox_lock(inbox, fcntl.LOCK_SH):
        for path in sorted([*messages(inbox), *messages(inbox / "archive")], key=lambda p: p.name):
            try:
                msg = read_envelope(path, path.stem)
            except (ValueError, RecursionError, FileNotFoundError):
                continue
            ack_ok = ack_matches(inbox, path, msg)
            marked = regular(inbox / (path.stem + ".delivered"))
            if ack_ok:
                state = "acknowledged"
            elif timestamp(msg["needs_ack_by"]) <= now:
                state = "overdue" if marked else "undelivered_overdue"
            elif marked:
                state = "delivered"
            else:
                state = "stored"
            result.append({"id": msg["id"], "state": state, "ack_ok": ack_ok})
    print(json.dumps(result, separators=(",", ":")))


def openssh_session():
    if os.environ.get("SANCTA_INBOX_OPENSSH") != "1":
        return False
    # On choir, sshd-session forks the forced command. Check its kernel
    # process name as well as SetEnv so Tailscale SSH cannot supply the
    # variable via its own accepted client environment.
    return sys.platform != "linux" or (
        Path(f"/proc/{os.getppid()}/comm").read_text().strip() == "sshd-session"
    )


def main(inbox, action, args, hook_user=None):
    try:
        if action == "write":
            # sshd supplies exactly this argv to the account's executable
            # login shell. Never dispatch SSH_ORIGINAL_COMMAND or evaluate -c.
            if args != ["-c", sys.argv[0]] or not openssh_session():
                raise ValueError("expected the configured OpenSSH forced command")
            signal.alarm(30)
            write(inbox, sys.stdin.buffer.read(LIMIT + 1))
        elif action == "ack" and len(args) == 1:
            ack(inbox, args[0], sys.stdin.buffer.read(LIMIT + 1))
        elif action == "mark" and not args:
            mark(inbox)
        elif action == "cleanup" and not args:
            cleanup(inbox)
        elif action == "hook" and not args:
            if ((hook_user is None or pwd.getpwuid(os.geteuid()).pw_name == hook_user)
                    and os.environ.get("SANCTA_INBOX_SKIP_HOOK") != "1"):
                hook(inbox)
        elif action == "status" and not args:
            status(inbox)
        else:
            raise ValueError("invalid arguments")
    except InboxFull:
        print(f"sancta-inbox-write: unacknowledged inbox capacity exceeded "
              f"({MAX_ENVELOPES} envelopes or {MAX_BYTES // (1024 * 1024)} MiB)", file=sys.stderr)
        return CAPACITY_EXIT
    except (ValueError, RecursionError, OSError) as error:
        # JSON and Unicode exception text can contain pieces of the payload.
        detail = "invalid input" if not type(error) is ValueError else str(error)
        if isinstance(error, FileExistsError):
            detail = "id already exists"
        print(f"sancta-inbox-{action}: {detail}", file=sys.stderr)
        return 1
    return 0

"""Sancta inbox protocol. The Nix entry points supply fixed directories."""
import ctypes
from datetime import datetime, timezone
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
ID = re.compile(r"[0-9]{8}T[0-9]{6}Z-[a-z0-9]{8}")
SHA = re.compile(r"[0-9a-f]{64}")
TIMESTAMP = re.compile(
    r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"
    r"(?:\.[0-9]{1,6})?(?:Z|[+-][0-2][0-9]:[0-5][0-9])"
)
FIELDS = {"id", "sender", "recipient", "ts", "needs_ack_by", "sha256", "body"}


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


def publish(path, data, mode=0o600):
    # mkstemp creates an O_EXCL temporary file in the target directory.
    fd, tmp = tempfile.mkstemp(prefix=".inbox-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fchmod(stream.fileno(), mode)
            os.fsync(stream.fileno())
        rename_exclusive(tmp, path)
        directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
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
    if timestamp(msg["needs_ack_by"]) <= datetime.now(timezone.utc):
        raise ValueError("ack deadline has passed")
    # Search permission on the private inbox gates reads. This mode also
    # lets the already-running Sancta process read without a group refresh.
    publish(inbox / (msg["id"] + ".json"), raw, mode=0o644)


def messages(inbox):
    for path in sorted(inbox.iterdir()):
        if path.suffix == ".json" and ID.fullmatch(path.stem) and regular(path):
            yield path


def mark(inbox):
    for path in messages(inbox):
        marker = path.with_suffix(".delivered")
        if regular(marker):
            continue
        try:
            msg = read_envelope(path, path.stem)
        except (ValueError, RecursionError, FileNotFoundError):
            continue
        # Expiry is an admission rule. An admitted envelope still gets its
        # marker when the service catches up after the deadline.
        publish_same(marker, (msg["sha256"] + "\n").encode("ascii"))


def hook(inbox):
    # Read only directory-entry metadata, including when a body is malformed.
    if not inbox.is_dir():
        return
    unread = [path.stem for path in messages(inbox)
              if regular(path.with_suffix(".delivered")) and not regular(path.with_suffix(".ack"))]
    if unread:
        print(f"{len(unread)} unread: {', '.join(unread)}")


def ack(inbox, msg_id, reply):
    if not ID.fullmatch(msg_id):
        raise ValueError("invalid id")
    msg = read_envelope(inbox / (msg_id + ".json"), msg_id)
    sha = (msg["sha256"] + "\n").encode("ascii")
    if read_bounded(inbox / (msg_id + ".delivered")) != sha:
        raise ValueError("delivery marker does not match envelope")
    if len(reply) > LIMIT:
        raise ValueError("reply exceeds 64 KiB")
    lines = reply.decode("utf-8").splitlines()
    if not lines or not lines[0].startswith("STATUS:") or not lines[0][7:].strip():
        raise ValueError("reply must start with a STATUS line")
    # Publishing the reply first lets a retry finish an interrupted ack.
    publish_same(inbox / "reply" / (msg_id + ".md"), reply)
    publish_same(inbox / (msg_id + ".ack"), sha)


def ack_sha(path):
    if not regular(path):
        return None
    try:
        raw = read_bounded(path)
    except (ValueError, FileNotFoundError):
        return None
    if re.fullmatch(rb"[0-9a-f]{64}\n?", raw):
        return raw.decode("ascii").strip()
    return None


def status(inbox):
    # Use the inbox host clock and compare against the envelope hash here.
    # The SSH response contains only the id, state, and optional ack hash.
    now = datetime.now(timezone.utc)
    result = []
    for path in messages(inbox):
        try:
            msg = read_envelope(path, path.stem)
        except (ValueError, RecursionError, FileNotFoundError):
            continue
        received = ack_sha(path.with_suffix(".ack"))
        if received == msg["sha256"]:
            state = "acknowledged"
        elif timestamp(msg["needs_ack_by"]) <= now:
            state = "overdue"
        elif regular(path.with_suffix(".delivered")):
            state = "delivered"
        else:
            state = "stored"
        result.append({"id": msg["id"], "state": state, "ack_sha": received})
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
        elif action == "hook" and not args:
            if ((hook_user is None or pwd.getpwuid(os.geteuid()).pw_name == hook_user)
                    and os.environ.get("SANCTA_INBOX_SKIP_HOOK") != "1"):
                hook(inbox)
        elif action == "status" and not args:
            status(inbox)
        else:
            raise ValueError("invalid arguments")
    except (ValueError, RecursionError, OSError) as error:
        # JSON and Unicode exception text can contain pieces of the payload.
        detail = "invalid input" if not type(error) is ValueError else str(error)
        if isinstance(error, FileExistsError):
            detail = "id already exists"
        print(f"sancta-inbox-{action}: {detail}", file=sys.stderr)
        return 1
    return 0

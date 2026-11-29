"""Mac adapter for Sancta inbox diagnostics and Errorflow."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

ID = re.compile(r"[0-9]{8}T[0-9]{6}Z-[a-z0-9]{8}")
OVERDUE = {"overdue", "undelivered_overdue"}
STATES = {"stored", "delivered", "acknowledged", *OVERDUE}


def ssh_command(cfg, *, writer=False):
    # Ignore SSH config, agents, jumping and TOFU. Only the existing
    # pinned host key and dedicated account identity are used.
    host = cfg["host"]
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]*", host):
        raise ValueError("invalid choir host")
    known_hosts = Path(cfg["known_hosts"]).expanduser()
    identity = Path(cfg["writer_identity_file" if writer else "identity_file"]).expanduser()
    if not known_hosts.is_absolute() or not identity.is_absolute():
        raise ValueError("SSH pin and identity paths must be absolute")
    command = [
        "/usr/bin/ssh", "-F", "/dev/null", "-T" if writer else "-nT", "-p", "2222",
        "-i", str(identity),
        "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
        "-o", "StrictHostKeyChecking=yes", "-o", "GlobalKnownHostsFile=/dev/null",
        "-o", f'UserKnownHostsFile="{known_hosts}"', "-o", "UpdateHostKeys=no",
        "-o", "ConnectTimeout=8", "-o", "ClearAllForwardings=yes",
    ]
    return command + ([f"sancta-inbox@{host}"] if writer else [f"diag@{host}", "inbox-status"])


def ssh_status(cfg, *, timeout=20):
    return subprocess.run(ssh_command(cfg), check=True, capture_output=True, text=True,
                          timeout=timeout).stdout


def status_by_id(raw):
    rows = json.loads(raw)
    if not isinstance(rows, list):
        raise ValueError("invalid inbox status")
    result = {}
    for row in rows:
        if not isinstance(row, dict) or row.keys() != {"id", "state", "ack_ok"}:
            raise ValueError("invalid inbox status entry")
        msg_id, state, ack_ok = row["id"], row["state"], row["ack_ok"]
        if (not isinstance(msg_id, str) or not ID.fullmatch(msg_id) or msg_id in result
                or not isinstance(state, str) or state not in STATES
                or not isinstance(ack_ok, bool) or ack_ok != (state == "acknowledged")):
            raise ValueError("invalid inbox status entry")
        result[msg_id] = state
    return result


def overdue(raw):
    return {msg_id for msg_id, state in status_by_id(raw).items() if state in OVERDUE}


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def persist(path, text):
    fd, tmp = tempfile.mkstemp(prefix=".sancta-inbox-", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(text)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
        sync_dir(path.parent)
    finally:
        Path(tmp).unlink(missing_ok=True)


def message(msg_id):
    return f"Sancta inbox {msg_id} passed needs_ack_by without a matching acknowledgement."


def incident_exists(ledger, key):
    try:
        with ledger.open(encoding="utf-8") as stream:
            for line in stream:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if (isinstance(row, dict) and row.get("key") == key
                        and row.get("source") == "tool" and row.get("host") == "sancta-choir"):
                    os.fsync(stream.fileno())
                    sync_dir(ledger.parent)
                    return True
    except FileNotFoundError:
        pass
    return False


def ensure_incident(cfg, key, summary, lock):
    home = Path(cfg["errorflow_home"]).expanduser()
    ledger = home / "inbox.jsonl"
    if incident_exists(ledger, key):
        return
    command = [
        str(Path(cfg["incident"]).expanduser()), "add", summary,
        "--source", "tool", "--host", "sancta-choir", "--area", "process", "--key", key,
    ]
    # The child inherits the lock. A restarted watcher waits for an orphaned
    # incident process and detects its append in the ledger before retrying.
    subprocess.run(
        command, check=False, stdin=subprocess.DEVNULL, capture_output=True, timeout=15,
        env={**os.environ, "ERRORFLOW_HOME": str(home)}, pass_fds=(lock.fileno(),),
    )
    if not incident_exists(ledger, key):
        raise RuntimeError("incident add did not append a receipt")


@contextmanager
def state_lock(state_dir):
    with (state_dir / "sancta-inbox.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield lock


def deliver_rejection(cfg, pending, lock):
    msg_id = pending.name
    try:
        ensure_incident(cfg, f"sancta-inbox-capacity:{msg_id}",
                        f"Sancta inbox rejected {msg_id} because its unacknowledged backlog is full.",
                        lock)
        pending.unlink()
        sync_dir(pending.parent)
        return True
    except (KeyError, OSError, RuntimeError, subprocess.SubprocessError):
        return False


def report_capacity_rejection(cfg, state_dir, msg_id):
    with state_lock(state_dir) as lock:
        rejections = state_dir / "sancta-inbox-rejections"
        rejections.mkdir(mode=0o700, exist_ok=True)
        sync_dir(state_dir)
        pending = rejections / msg_id
        persist(pending, "")
        return deliver_rejection(cfg, pending, lock)


def read_state(path):
    try:
        state = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    if not isinstance(state, dict) or any(
        not ID.fullmatch(msg_id) or stage not in ("pending", "alerted")
        for msg_id, stage in state.items()
    ):
        raise ValueError("invalid Sancta inbox poll state")
    return state


def poll(cfg, state_dir):
    """Return the durable owner alert IDs and whether a transport/sink failed."""
    state_dir = Path(state_dir)
    path = state_dir / "sancta-inbox.json"
    alerts = state_dir / "owner-alerts"
    alerts.mkdir(mode=0o700, exist_ok=True)
    with state_lock(state_dir) as lock:
        state = read_state(path)
        failed = False
        for pending in sorted((state_dir / "sancta-inbox-rejections").glob("*")):
            if ID.fullmatch(pending.name) and not deliver_rejection(cfg, pending, lock):
                failed = True
        try:
            detected = overdue(ssh_status(cfg)) - state.keys()
            if detected:
                updated = state | dict.fromkeys(detected, "pending")
                persist(path, json.dumps(updated, sort_keys=True))
                state = updated
        except (KeyError, ValueError, OSError, subprocess.SubprocessError):
            failed = True
        for msg_id, stage in sorted(state.items()):
            if stage == "alerted":
                continue
            try:
                ensure_incident(cfg, f"sancta-inbox:{msg_id}", message(msg_id), lock)
                alert = alerts / f"{msg_id}.md"
                if alert.exists():
                    # A prior run can stop after rename and before syncing the name.
                    sync_dir(alerts)
                else:
                    persist(alert, f"OWNER ALERT — {message(msg_id)}\n")
                updated = state | {msg_id: "alerted"}
                persist(path, json.dumps(updated, sort_keys=True))
                state = updated
            except (KeyError, OSError, RuntimeError, subprocess.SubprocessError):
                failed = True
        return {msg_id for msg_id, stage in state.items() if stage == "alerted"}, failed


def lead_events(cfg, state, state_dir):
    """Queue each durable alert missing from lead-watch's pending batch."""
    inbox = cfg.get("sancta_inbox")
    if not inbox:
        return []
    try:
        alerts, failed = poll(inbox, state_dir)
    except (ValueError, OSError):
        alerts, failed = set(), True
    seen = set(state.get("sancta_inbox_alerts", []))
    queued = {event for _, event in state.get("pending", [])}
    candidates = (f"owner-alert: {message(msg_id)}" for msg_id in sorted(alerts - seen))
    events = [event for event in candidates if event not in queued]
    count = state.get("sancta_inbox_failures", 0) + 1 if failed else 0
    state["sancta_inbox_failures"] = count
    if count == cfg.get("fail_polls", 10):
        events.append("watcher-error: Sancta inbox status or incident sink unavailable")
    return events


def save_lead_state(path, state):
    persist(Path(path), json.dumps(state))


def mark_emitted(state):
    """Record owner alerts from a batch whose stdout has already flushed."""
    seen = set(state.get("sancta_inbox_alerts", []))
    for _, event in state["pending"]:
        msg_id = event.removeprefix("owner-alert: Sancta inbox ").partition(" ")[0]
        if ID.fullmatch(msg_id) and event == f"owner-alert: {message(msg_id)}":
            seen.add(msg_id)
    state["sancta_inbox_alerts"] = sorted(seen)

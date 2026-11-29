"""Local UniFi event collector and SOC alarm stamp writer."""
import argparse
from collections import deque
from datetime import datetime, timezone
import ipaddress
import json
import os
from pathlib import Path
import re
import signal
import socket
import time
from uuid import uuid4


SEGMENT_BYTES = 48 * 1024**2
SEGMENTS = 4
MAX_DATAGRAM = 65507
# The raw fallback can expand each byte to a six-byte JSON escape.
MAX_RECORD_BYTES = 2 * MAX_DATAGRAM * 6 + 4096
ALARMS = ("ips", "admin-burst", "admin-non-lan", "config-change")
ALARM_HOLD = 20 * 60
FEED_AGE = 30 * 60
HEARTBEAT = 30
BURST_WINDOW = 5 * 60
BURST_COUNT = 3
UDP_TABLE = Path("/proc/net/udp")

PRI = re.compile(r"^<([0-9]{1,3})>")
ISO_TIME = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?(?:Z|[+-][0-9]{2}:[0-9]{2})")
MONTHS = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()
INVALID_TEXT = re.compile(r"[\x00\udc80-\udcff]")
RFC5424 = re.compile(
    r'^[1-9][0-9]{0,2} (?P<timestamp>\S+) (?P<host>\S+) (?P<app>\S+) \S+ \S+ '
    r'(?:- |(?:\[(?:\\.|[^\\\]])*\])+ )(.*)$', re.DOTALL,
)
RFC3164 = re.compile(
    r"^(?P<timestamp>[A-Z][a-z]{2} [ 0-9][0-9] [0-9:]{8}) "
    r"(?P<host>\S+) (.*)$", re.DOTALL,
)
CEF_FIELD = re.compile(r"(?:\\.|[^\\|])*\|")
CEF_KEY = re.compile(r"(?<!\S)([A-Za-z][A-Za-z0-9_.-]*)=")
SECURITY_KEYS = {key.lower(): key for key in (
    "src", "outcome", "severity", "msg", "UNIFIattemptedConnectionSource",
    "UNIFIsubCategory", "UNIFIcategory",
)}
IPS = re.compile(r"\b(?:(?:ips|ids|intrusion prevention) (?:alert|detect|block)|threat (?:detected|blocked|alert))")
FIREWALL = re.compile(r"\b(?:firewall (?:block(?:ed)?|drop(?:ped)?|den(?:y|ied))|(?:blocked|dropped|denied) by firewall)\b")
CONFIG = re.compile(r"\b(?:config(?:uration)? (?:chang(?:e[ds]?|ing)|updated|modified)|chang(?:ed?|es) (?:the )?config(?:uration)?)\b")
CLIENT = re.compile(r"\b(?:new (?:\w+ )?client|client (?:first seen|connected for the first time))\b")
LOGIN = re.compile(r"\b(?:log[ -]?in|log(?:ged|ging) in|sign[ -]?in|signed in|authentication|accessed unifi network)\b")
FAILURE = re.compile(r"\b(?:fail(?:ed|ure)?|denied|unsuccessful|invalid|rejected)\b")
SOURCE = re.compile(r"\b(?:src=|source ip:\s*|from\s+)(\[?[0-9a-f:.]+(?:%[a-z0-9_.-]+)?\]?)", re.I)
SEVERITY = re.compile(r"\bseverity[=: ]+([0-9]{1,2}\b|low|medium|high|very.high|critical)", re.I)


def syslog(raw):
    body = raw.removeprefix("\ufeff")
    pri = PRI.match(body)
    if pri is None:
        return {}, body
    priority = int(pri[1])
    if priority > 191:
        return {}, raw
    body = body[pri.end():]
    if body.startswith("CEF:"):
        return {"priority": priority}, body
    try:
        if header := RFC5424.fullmatch(body):
            timestamp = header["timestamp"]
            if timestamp != "-":
                if not ISO_TIME.fullmatch(timestamp):
                    return {}, raw
                datetime.fromisoformat(timestamp)
            return {"priority": priority, "format": "rfc5424", **header.groupdict()}, header[4].removeprefix("\ufeff")
        if header := RFC3164.fullmatch(body):
            month, day, time_of_day = header["timestamp"].split()
            hour, minute, second = map(int, time_of_day.split(":"))
            datetime(2000, MONTHS.index(month) + 1, int(day), hour, minute, second)
            body = header[3]
            fields = {"priority": priority, "format": "rfc3164", **header.groupdict()}
            tag = None if body.startswith("CEF:") else re.match(r"^([\w./-]+)(?:\[[0-9]+\])?:(?:\s+|$)", body)
            if tag:
                fields["app"] = tag[1]
                body = body[tag.end():]
            return fields, body.removeprefix("\ufeff")
    except ValueError:
        pass
    return {}, raw


def cef(body):
    if not body.startswith("CEF:"):
        return None
    fields = []
    offset = 4
    for _ in range(7):
        match = CEF_FIELD.match(body, offset)
        if match is None:
            return None
        fields.append(re.sub(r"\\([\\|])", r"\1", match[0][:-1]))
        offset = match.end()
    version, vendor, product, device_version, event_id, name, severity = fields
    if (not re.fullmatch(r"[0-9]{1,3}", version)
            or vendor != "Ubiquiti" or product != "UniFi Network"
            or not all(field.strip() for field in (device_version, event_id, name))
            or severity_level(severity) == "unknown" and severity != "0"):
        return None
    extension = body[offset:]
    keys = list(CEF_KEY.finditer(extension))
    if extension.strip() and (not keys or extension[:keys[0].start()].strip()):
        return None
    values = {}
    duplicates = set()
    categories = set()
    escapes = {"\\": "\\", "=": "=", "n": "\n", "r": "\r"}
    for index, key in enumerate(keys):
        end = keys[index + 1].start() if index + 1 < len(keys) else len(extension)
        value = extension[key.end():end].rstrip()
        value = re.sub(r"\\([\\=nr])", lambda m: escapes[m[1]], value)
        security_key = SECURITY_KEYS.get(key[1].lower())
        if security_key == "UNIFIsubCategory":
            categories.add(value.lower())
        if security_key in values:
            duplicates.add(security_key)
            continue
        values[security_key or key[1]] = value
    return {"version": version, "vendor": vendor, "product": product,
            "device_version": device_version, "event_id": event_id, "name": name,
            "severity": severity, "extensions": values,
            **({"duplicate_security_keys": sorted(duplicates)} if duplicates else {})}, categories


def severity_level(value):
    value = value.lower().replace("-", " ").strip()
    if re.fullmatch(r"(?:[0-9]|10)", value):
        number = int(value)
        if number >= 9:
            return "critical"
        if number >= 7:
            return "high"
        if number >= 4:
            return "medium"
        return "low" if number > 0 else "unknown"
    if value == "very high":
        return "critical"
    return value if value in {"low", "medium", "high", "critical"} else "unknown"


def source_ip(value):
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        return None
    if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped:
        address = address.ipv4_mapped
    return str(address)


def parse(raw):
    if not raw.strip() or INVALID_TEXT.search(raw):
        return None
    fields, body = syslog(raw)
    body = body.removeprefix("\ufeff")
    parsed, categories = cef(body) or (None, set())
    if not body.strip() or (parsed is None and (not fields or body.startswith("CEF:"))):
        return None
    event = {"class": "unknown"}
    if fields:
        event["syslog"] = fields
    if parsed:
        event["cef"] = parsed
        ext = parsed["extensions"]
        # Classify CEF by event name, so names in msg/client metadata cannot
        # turn ordinary monitoring activity into an administrative event.
        title = parsed["name"].lower()
        if duplicates := parsed.get("duplicate_security_keys"):
            event["duplicate_security_keys"] = duplicates
    else:
        ext = {}
        title = body.lower()
    if CONFIG.search(title):
        event["class"] = "config-change"
    elif IPS.search(title) or "intrusion prevention" in categories:
        explicit = SEVERITY.search(body) if not parsed else None
        level = parsed["severity"] if parsed else explicit[1] if explicit else ""
        if event.get("duplicate_security_keys"):
            level = "high"
        if not level and "priority" in fields and fields["priority"] <= 191:
            level = ("critical", "critical", "critical", "high", "medium", "low", "low", "low")[fields["priority"] % 8]
        event.update({"class": "ips-alert", "severity": severity_level(level)})
    elif FIREWALL.search(title) or "firewall" in categories and re.search(r"\b(?:blocked|dropped|denied)\b", title):
        event["class"] = "firewall-block"
    elif LOGIN.search(title) and (re.search(r"\badmin(?:istrator)?\b", title)
                                  or categories & {"admin", "admin activity"}):
        outcome = "fail" if FAILURE.search(title + " " + ext.get("outcome", "")) else "ok"
        source = ext.get("src") or ext.get("UNIFIattemptedConnectionSource")
        if not source and (match := SOURCE.search(ext.get("msg", "") if parsed else body)):
            source = match[1].rstrip(".")
        source = (source or "").strip("[]")
        if event.get("duplicate_security_keys"):
            outcome, source = "ambiguous", ""
        event.update({"class": "admin-login", "outcome": outcome, "source": source_ip(source)})
    elif CLIENT.search(title):
        event["class"] = "client-new"
    else:
        # Preserve the exact decoded wire line once. Unknown CEF is already
        # available here for privately deriving future synthetic fixtures.
        event.pop("cef", None)
        event["raw"] = raw
    return event


class EventLog:
    def __init__(self, directory, segment_bytes=SEGMENT_BYTES):
        self.paths = [directory / "events.jsonl"] + [
            directory / f"events.{index}.jsonl" for index in range(1, SEGMENTS)
        ]
        self.segment_bytes = segment_bytes
        self.size = 0
        # A killed or disk-full writer may have left one partial record.
        active = self.paths[0]
        if active.exists():
            with active.open("r+b") as handle:
                end = handle.seek(0, os.SEEK_END)
                start = max(0, end - MAX_RECORD_BYTES)
                handle.seek(start)
                self.size = start + handle.read().rfind(b"\n") + 1
                handle.truncate(self.size)

    def append(self, event):
        line = (json.dumps(event, separators=(",", ":")) + "\n").encode("ascii")
        if len(line) > min(self.segment_bytes, MAX_RECORD_BYTES):
            raise ValueError("oversized event record")
        if self.size + len(line) > self.segment_bytes:
            for current, older in zip(self.paths[-2::-1], self.paths[:0:-1]):
                if current.exists():
                    current.replace(older)
            self.size = 0
        with self.paths[0].open("ab") as handle:
            handle.write(line)
        self.size += len(line)


def atomic_write(path, contents, mode=0o600):
    temporary = path.with_suffix(path.suffix + ".next")
    temporary.write_text(contents, encoding="ascii")
    temporary.chmod(mode)
    temporary.replace(path)


def read_stats(directory):
    try:
        stats = json.loads((directory / "stats.json").read_text(encoding="ascii"))
    except FileNotFoundError:
        return None
    if not isinstance(stats, dict) or not (
        isinstance(stats.get("last_alarm"), dict) and isinstance(stats.get("counts"), dict)
        and isinstance(stats.get("failed_admin"), list) and type(stats.get("lines")) is int
    ):
        raise ValueError("invalid stats")
    return stats


class Feed:
    def __init__(self, directory, lan):
        self.directory = directory
        self.log = EventLog(directory)
        self.lan = lan
        self.stats = read_stats(directory) or {"lines": 0, "counts": {}, "last_alarm": {}, "failed_admin": []}
        # The earlier collector counted malformed datagrams as receipts.
        if "published_at" not in self.stats:
            self.stats.pop("last_received", None)
        self.stats.setdefault("rejected", 0)
        self.stats.setdefault("ambiguous", 0)
        self.stats.setdefault("last_alarm_id", {})
        self.failures = deque(self.stats["failed_admin"], maxlen=BURST_COUNT)

    def record(self, raw, sender, now):
        event = parse(raw)
        if event is None:
            self.stats["rejected"] += 1
            return False
        kind = event["class"]
        if kind != "firewall-block":
            received_at = datetime.fromtimestamp(now, timezone.utc).isoformat()
            self.log.append({**event, "received_at": received_at, "sender": sender})
        self.stats.update({"sender": sender, "last_received": now, "lines": self.stats["lines"] + 1})
        counts = self.stats["counts"]
        counts[kind] = counts.get(kind, 0) + 1
        if event.get("duplicate_security_keys"):
            self.stats["ambiguous"] += 1
        reasons = []
        if kind == "config-change":
            reasons.append("config-change")
        if kind == "ips-alert" and event["severity"] in {"medium", "high", "critical"}:
            reasons.append("ips")
        if kind == "admin-login":
            if event["outcome"] == "fail":
                self.failures.append(now)
                if len(self.failures) == BURST_COUNT and now - self.failures[0] < BURST_WINDOW:
                    reasons.append("admin-burst")
            elif event["outcome"] == "ambiguous" or (
                event["source"] and not any(ipaddress.ip_address(event["source"]) in net for net in self.lan)
            ):
                reasons.append("admin-non-lan")
        alarms = self.stats["last_alarm"]
        new_episode = any(now - alarms.get(reason, 0) >= ALARM_HOLD for reason in reasons)
        for reason in reasons:
            alarms[reason] = max(now, alarms.get(reason, 0))
            self.stats["last_alarm_id"][reason] = uuid4().hex
        return new_episode

    def publish(self, now):
        self.stats["failed_admin"] = list(self.failures)
        self.stats["published_at"] = now
        atomic_write(self.directory / "stats.json", json.dumps(self.stats) + "\n")


def udp_drops(inode):
    with UDP_TABLE.open(encoding="ascii") as table:
        next(table, None)  # Header
        for row in table:
            fields = row.split()
            if len(fields) == 13 and fields[9] == str(inode):
                return int(fields[-1])
    return None


def sample_drops(directory, stats, now):
    path = directory / "drops.json"
    try:
        previous = json.loads(path.read_text(encoding="ascii"))
    except FileNotFoundError:
        # Carry forward loss observed by the earlier ancillary-data receiver.
        previous = {"last_drop": stats.get("last_drop")}
    last_drop = previous["last_drop"]
    if last_drop is not None and (type(last_drop) not in (int, float) or not 0 < last_drop <= now):
        raise ValueError("invalid drop timestamp")

    inode = stats.get("socket_inode")
    count = udp_drops(inode) if inode is not None else None
    if count is not None:
        old_inode = previous.get("rx_socket")
        old_count = previous.get("rx_drops", 0)
        # A replacement hides any loss since the last sample of the old
        # socket, even when the new counter starts at zero.
        if count != old_count or old_inode not in (None, inode):
            last_drop = now
        sample = {"rx_socket": inode, "rx_drops": count, "last_drop": last_drop}
        if sample != previous:
            atomic_write(path, json.dumps(sample) + "\n")
    return count is not None, last_drop


def receiver_alive(pid):
    if type(pid) is not int or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def evaluate(directory, now=None):
    stats = read_stats(directory) or {}
    if now is None:
        now = time.time()
    received = stats.get("last_received")
    published = stats.get("published_at")
    observed = stats.get("last_alarm", {})
    ids = stats.get("last_alarm_id", {})
    timestamps = [t for t in (received, published) if t is not None]
    if any(type(t) not in (int, float) or not 0 < t <= now for t in (*timestamps, *observed.values())):
        raise ValueError("invalid stats timestamp")

    socket_visible, last_drop = sample_drops(directory, stats, now)
    if last_drop is not None and now - last_drop < ALARM_HOLD:
        feed = {"verdict": "picat", "motiv": "receive-drops"}
        clean = {"verdict": "NECITIT", "motiv": "receive-drops"}
    elif not stats:
        feed = clean = {"verdict": "galben", "motiv": "freshness-missing"}
    elif (published is None or now - published >= 3 * HEARTBEAT or not socket_visible
          or not receiver_alive(stats.get("receiver_pid"))):
        feed = clean = {"verdict": "NECITIT", "motiv": "collector-stale"}
    else:
        feed = clean = {"verdict": "verde", "motiv": "ok"}
        if received is None:
            feed = {"verdict": "galben", "motiv": "freshness-missing" if not stats["lines"] else "age-stale"}
        elif now - received >= FEED_AGE:
            feed = {"verdict": "galben", "motiv": "age-stale"}
    checks = {"unifi-feed": feed}
    for reason in ALARMS:
        hit = observed.get(reason)
        checks[f"unifi-{reason}"] = (
            {"verdict": "picat", "motiv": "event-observed", "eventId": ids.get(reason, f"legacy-{int(hit * 1000)}")}
            if hit is not None and now - hit < ALARM_HOLD else clean
        )
    # Publish all results together. Only fixed status codes and opaque event IDs
    # are visible to Vigil. Payloads and the collector's stats stay private.
    atomic_write(directory / "evidence.json", json.dumps({
        "evaluated_at": int(now * 1000), "checks": checks,
    }) + "\n", mode=0o644)


def receive(listener, feed, sender):
    stopping = False

    def stop(_signum, _frame):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    listener.settimeout(1)
    feed.stats.update(socket_inode=os.fstat(listener.fileno()).st_ino, receiver_pid=os.getpid())
    dirty = False
    next_publish = 0
    next_heartbeat = 0
    while not stopping:
        immediate = False
        try:
            payload, _, flags, peer = listener.recvmsg(MAX_DATAGRAM)
        except TimeoutError:
            pass
        else:
            if peer[0] == sender:
                # UDP syslog frames one message per datagram. Preserve embedded
                # newlines in JSON and strip only the optional wire terminator.
                raw = "" if flags & socket.MSG_TRUNC else payload.decode("utf-8", "surrogateescape").removesuffix("\n").removesuffix("\r")
                immediate = feed.record(raw, peer[0], time.time())
                dirty = True
        elapsed = time.monotonic()
        if elapsed >= next_heartbeat or dirty and (immediate or elapsed >= next_publish):
            feed.publish(time.time())
            dirty = False
            next_publish = elapsed + 1
            next_heartbeat = elapsed + HEARTBEAT
    if dirty:
        feed.publish(time.time())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--evaluate", action="store_true")
    parser.add_argument("--sender")
    parser.add_argument("--lan", action="append", type=ipaddress.ip_network)
    args = parser.parse_args()
    directory = Path(os.environ["STATE_DIRECTORY"])
    if args.evaluate:
        evaluate(directory)
    else:
        if not args.sender or not args.lan:
            parser.error("the receiver requires --sender and --lan")
        with socket.socket(fileno=0) as listener:
            receive(listener, Feed(directory, args.lan), args.sender)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError):
        # Keep payloads and decoder exceptions out of the journal.
        raise SystemExit("UniFi collector could not read or write local state") from None

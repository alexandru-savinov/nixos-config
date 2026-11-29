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


SEGMENT_BYTES = 48 * 1024**2
SEGMENTS = 4
MAX_DATAGRAM = 65507
# The raw fallback can expand each byte to a six-byte JSON escape.
MAX_RECORD_BYTES = 2 * MAX_DATAGRAM * 6 + 4096
ALARMS = ("ips", "admin-burst", "admin-non-lan", "config-change")
ALARM_HOLD = 20 * 60
BURST_WINDOW = 5 * 60
BURST_COUNT = 3

PRI = re.compile(r"^<([0-9]{1,3})>")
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
    body = body[pri.end():]
    fields = {"priority": priority}
    if header := RFC5424.fullmatch(body):
        fields.update({"format": "rfc5424", **header.groupdict()})
        body = header[4]
    elif header := RFC3164.fullmatch(body):
        fields.update({"format": "rfc3164", **header.groupdict()})
        body = header[3]
        if tag := re.match(r"^([\w./-]+)(?:\[[0-9]+\])?:\s+", body):
            fields["app"] = tag[1]
            body = body[tag.end():]
    return fields, body.removeprefix("\ufeff")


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
    if not re.fullmatch(r"[0-9]{1,3}", version):
        return None
    extension = body[offset:]
    keys = list(CEF_KEY.finditer(extension))
    values = {}
    escapes = {"\\": "\\", "=": "=", "n": "\n", "r": "\r"}
    for index, key in enumerate(keys):
        end = keys[index + 1].start() if index + 1 < len(keys) else len(extension)
        value = extension[key.end():end].rstrip()
        values[key[1]] = re.sub(r"\\([\\=nr])", lambda m: escapes[m[1]], value)
    return {"version": version, "vendor": vendor, "product": product,
            "device_version": device_version, "event_id": event_id, "name": name,
            "severity": severity, "extensions": values}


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
    fields, body = syslog(raw)
    parsed = cef(body)
    event = {"class": "unknown"}
    if fields:
        event["syslog"] = fields
    if parsed:
        event["cef"] = parsed
        ext = parsed["extensions"]
        # Classify CEF by event name, so names in msg/client metadata cannot
        # turn ordinary monitoring activity into an administrative event.
        title = parsed["name"].lower()
        category = ext.get("UNIFIsubCategory", "").lower()
    else:
        ext = {}
        title = body.lower()
        category = ""
        if not fields:
            event["raw"] = raw
            return event
    if CONFIG.search(title):
        event["class"] = "config-change"
    elif IPS.search(title) or category == "intrusion prevention":
        explicit = SEVERITY.search(body) if not parsed else None
        level = parsed["severity"] if parsed else explicit[1] if explicit else ""
        if not level and "priority" in fields and fields["priority"] <= 191:
            level = ("critical", "critical", "critical", "high", "medium", "low", "low", "low")[fields["priority"] % 8]
        event.update({"class": "ips-alert", "severity": severity_level(level)})
    elif FIREWALL.search(title) or category == "firewall" and re.search(r"\b(?:blocked|dropped|denied)\b", title):
        event["class"] = "firewall-block"
    elif LOGIN.search(title) and (re.search(r"\badmin(?:istrator)?\b", title)
                                  or category in {"admin", "admin activity"}):
        outcome = "fail" if FAILURE.search(title + " " + ext.get("outcome", "")) else "ok"
        source = ext.get("src") or ext.get("UNIFIattemptedConnectionSource")
        if not source and (match := SOURCE.search(ext.get("msg", "") if parsed else body)):
            source = match[1].rstrip(".")
        source = (source or "").strip("[]")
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


def atomic_write(path, contents, mtime=None):
    temporary = path.with_suffix(path.suffix + ".next")
    temporary.write_text(contents, encoding="ascii")
    if mtime is not None:
        os.utime(temporary, (mtime, mtime))
    temporary.replace(path)


def read_stats(directory):
    try:
        return json.loads((directory / "stats.json").read_text(encoding="ascii"))
    except FileNotFoundError:
        return {"lines": 0, "counts": {}, "last_alarm": {}, "failed_admin": []}


class Feed:
    def __init__(self, directory, lan):
        self.directory = directory
        self.log = EventLog(directory)
        self.lan = lan
        self.stats = read_stats(directory)
        self.failures = deque(self.stats["failed_admin"], maxlen=BURST_COUNT)

    def record(self, raw, sender, now):
        event = parse(raw)
        kind = event["class"]
        if kind != "firewall-block":
            received_at = datetime.fromtimestamp(now, timezone.utc).isoformat()
            self.log.append({**event, "received_at": received_at, "sender": sender})
        self.stats.update({"sender": sender, "last_received": now, "lines": self.stats["lines"] + 1})
        counts = self.stats["counts"]
        counts[kind] = counts.get(kind, 0) + 1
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
            elif event["source"] and not any(ipaddress.ip_address(event["source"]) in net for net in self.lan):
                reasons.append("admin-non-lan")
        alarms = self.stats["last_alarm"]
        new_episode = any(now - alarms.get(reason, 0) >= ALARM_HOLD for reason in reasons)
        for reason in reasons:
            alarms[reason] = now
        return new_episode

    def publish(self):
        self.stats["failed_admin"] = list(self.failures)
        atomic_write(self.directory / "stats.json", json.dumps(self.stats) + "\n", self.stats["last_received"])


def write_alarm_stamps(directory, now):
    alarms = read_stats(directory)["last_alarm"]
    for reason in ALARMS:
        hit = alarms.get(reason)
        active = hit is not None and now - hit < ALARM_HOLD
        atomic_write(directory / f"{reason}-clean", "", 1 if active else now)


def receive(listener, feed, sender):
    stopping = False

    def stop(_signum, _frame):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    listener.settimeout(1)
    dirty = False
    next_publish = 0
    while not stopping:
        immediate = False
        try:
            payload, peer = listener.recvfrom(MAX_DATAGRAM)
        except TimeoutError:
            pass
        else:
            if peer[0] == sender:
                # UDP syslog frames one message per datagram. Preserve embedded
                # newlines in JSON and strip only the optional wire terminator.
                raw = payload.decode("utf-8", "surrogateescape").removesuffix("\n").removesuffix("\r")
                immediate = feed.record(raw, peer[0], time.time())
                dirty = True
        if dirty and (immediate or time.monotonic() >= next_publish):
            feed.publish()
            dirty = False
            next_publish = time.monotonic() + 1
    if dirty:
        feed.publish()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--alarm-stamps", action="store_true")
    parser.add_argument("--sender")
    parser.add_argument("--lan", action="append", type=ipaddress.ip_network)
    args = parser.parse_args()
    directory = Path(os.environ["STATE_DIRECTORY"])
    if args.alarm_stamps:
        write_alarm_stamps(directory, time.time())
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

"""Collect UniFi syslog datagrams and sample socket receive drops."""
import argparse
from datetime import datetime, timezone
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
# JSON can use six-byte escapes in the raw line and its metadata.
MAX_RECORD_BYTES = 2 * MAX_DATAGRAM * 6 + 4096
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


def cef_duplicate_fields(body):
    fields = []
    offset = 4
    for _ in range(7):
        match = CEF_FIELD.match(body, offset)
        if match is None:
            raise ValueError("invalid CEF header")
        fields.append(match[0][:-1])
        offset = match.end()
    version, vendor, product, device_version, event_id, name, severity = fields
    severity = severity.strip().lower().replace("-", " ")
    if (not re.fullmatch(r"[0-9]{1,3}", version)
            or vendor != "Ubiquiti" or product != "UniFi Network"
            or not all(field.strip() for field in (device_version, event_id, name))
            or not re.fullmatch(r"[0-9]|10|low|medium|high|very high|critical", severity)):
        raise ValueError("invalid CEF header")
    extension = body[offset:]
    if extension.strip() and not CEF_KEY.match(extension.lstrip()):
        raise ValueError("invalid CEF extension")
    seen = set()
    duplicates = {}
    for match in CEF_KEY.finditer(extension):
        key = match[1].lower()
        if key in seen:
            duplicates[key] = duplicates.get(key, 0) + 1
        seen.add(key)
    return duplicates


def parse(raw):
    if not raw.strip() or INVALID_TEXT.search(raw):
        return None
    fields, body = syslog(raw)
    body = body.removeprefix("\ufeff")
    if not body.strip() or (not fields and not body.startswith("CEF:")):
        return None
    event = {"class": "unknown", "raw": raw}
    if fields:
        event["syslog"] = fields
    if body.startswith("CEF:"):
        try:
            duplicates = cef_duplicate_fields(body)
        except ValueError:
            return None
        if duplicates:
            event["duplicate_fields"] = duplicates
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


def atomic_write(path, contents):
    temporary = path.with_suffix(path.suffix + ".next")
    temporary.write_text(contents, encoding="ascii")
    temporary.chmod(0o600)
    temporary.replace(path)


def read_stats(directory):
    try:
        stats = json.loads((directory / "stats.json").read_text(encoding="ascii"))
    except FileNotFoundError:
        return {}
    if not isinstance(stats, dict):
        raise ValueError("invalid stats")
    return stats


class Feed:
    def __init__(self, directory):
        self.directory = directory
        self.log = EventLog(directory)
        previous = read_stats(directory)
        self.stats = {
            "lines": previous.get("lines", 0),
            "counts": {"unknown": previous.get("counts", {}).get("unknown", 0)},
            "rejected": previous.get("rejected", 0),
            "ambiguous": previous.get("ambiguous", 0),
        }
        # The original collector counted malformed datagrams as receipts.
        if "published_at" in previous and "last_received" in previous:
            self.stats.update(last_received=previous["last_received"], sender=previous["sender"])

    def record(self, raw, sender, now):
        event = parse(raw)
        if event is None:
            self.stats["rejected"] += 1
            return
        received_at = datetime.fromtimestamp(now, timezone.utc).isoformat()
        self.log.append({**event, "received_at": received_at, "sender": sender})
        self.stats.update(sender=sender, last_received=now, lines=self.stats["lines"] + 1)
        self.stats["counts"]["unknown"] += 1
        if event.get("duplicate_fields"):
            self.stats["ambiguous"] += 1

    def publish(self):
        self.stats["published_at"] = time.time()
        atomic_write(self.directory / "stats.json", json.dumps(self.stats) + "\n")


def udp_drops(inode):
    with UDP_TABLE.open(encoding="ascii") as table:
        next(table, None)  # Header
        for row in table:
            fields = row.split()
            if len(fields) == 13 and fields[9] == str(inode):
                return int(fields[-1])
    return None


def sample_drops(directory):
    inode = read_stats(directory).get("socket_inode")
    if inode is None:
        return
    count = udp_drops(inode)
    if count is None:
        return
    path = directory / "drops.json"
    contents = json.dumps({"rx_socket": inode, "rx_drops": count}) + "\n"
    try:
        if path.read_text(encoding="ascii") == contents:
            return
    except FileNotFoundError:
        pass
    atomic_write(path, contents)


def receive(listener, feed, sender):
    stopping = False

    def stop(_signum, _frame):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    listener.settimeout(1)
    feed.stats["socket_inode"] = os.fstat(listener.fileno()).st_ino
    feed.publish()
    dirty = False
    next_publish = time.monotonic() + 1
    while not stopping:
        try:
            payload, _, flags, peer = listener.recvmsg(MAX_DATAGRAM)
        except TimeoutError:
            pass
        else:
            if peer[0] == sender:
                # UDP frames one line per datagram, including embedded newlines.
                raw = "" if flags & socket.MSG_TRUNC else payload.decode("utf-8", "surrogateescape").removesuffix("\n").removesuffix("\r")
                feed.record(raw, peer[0], time.time())
                dirty = True
        elapsed = time.monotonic()
        if dirty and elapsed >= next_publish:
            feed.publish()
            dirty = False
            next_publish = elapsed + 1
    if dirty:
        feed.publish()


def main():
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--sample-drops", action="store_true")
    mode.add_argument("--sender")
    args = parser.parse_args()
    directory = Path(os.environ["STATE_DIRECTORY"])
    if args.sample_drops:
        sample_drops(directory)
    else:
        with socket.socket(fileno=0) as listener:
            receive(listener, Feed(directory), args.sender)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError):
        # Keep payloads and decoder exceptions out of the journal.
        raise SystemExit("UniFi collector could not read or write local state") from None

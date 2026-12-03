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
MAX_DATAGRAMS_PER_SECOND = 100
# JSON can use six-byte escapes in the raw line and its metadata.
MAX_RECORD_BYTES = 2 * MAX_DATAGRAM * 6 + 4096
UDP_TABLE = Path("/proc/net/udp")

PRI = re.compile(r"^<([0-9]{1,3})>")
ISO_TIME = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?(?:Z|[+-][0-9]{2}:[0-9]{2})")
MONTHS = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()
INVALID_TEXT = re.compile(r"[\x00\udc80-\udcff]")
RFC5424 = re.compile(
    r'^[1-9][0-9]{0,2} (?P<timestamp>\S+) (?P<host>\S+) (?P<app>\S+) \S+ \S+ ',
)
SD_NAME = r'(?:(?![="\]])[!-~]){1,32}'
# RFC 5424 treats an unrecognized backslash escape as literal text.
SD_VALUE = r'"(?:\\["\\\]]|\\(?!["\\\]])|[^"\\\]])*"'
SD_ELEMENT = re.compile(rf'\[({SD_NAME})(?: {SD_NAME}={SD_VALUE})*\]')
RFC3164 = re.compile(
    r"^(?P<timestamp>[A-Z][a-z]{2} [ 0-9][0-9] [0-9:]{8}) "
    r"(?P<host>\S+) (.*)$", re.DOTALL,
)
RFC3164_WITHOUT_PRI = re.compile(
    r"^(?P<timestamp>(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) "
    r"(?:0[1-9]| [1-9]|[12][0-9]|3[01]) (?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]) "
    r"(?P<host>[!-~]{1,255}) (?=CEF:)",
)
CEF_FIELD = re.compile(r"(?:\\.|[^\\|])*\|")
CEF_KEY = re.compile(r"(?<!\S)([A-Za-z][A-Za-z0-9_.-]*)=")


def rfc5424_message(tail):
    if tail.startswith("-"):
        offset = 1
    else:
        offset = 0
        seen_ids = set()
        while element := SD_ELEMENT.match(tail, offset):
            if element[1] in seen_ids:
                raise ValueError("duplicate structured data ID")
            seen_ids.add(element[1])
            offset = element.end()
        if offset == 0:
            raise ValueError("missing structured data")
    if offset == len(tail):
        return None
    if tail[offset] != " ":
        raise ValueError("invalid structured data boundary")
    return tail[offset + 1:].removeprefix("\ufeff")


def syslog(raw):
    body = raw.removeprefix("\ufeff")
    pri = PRI.match(body)
    if pri is None:
        header = RFC3164_WITHOUT_PRI.match(raw)
        if header is None:
            return {}, body
        try:
            month, day, time_of_day = header["timestamp"].split()
            hour, minute, second = map(int, time_of_day.split(":"))
            datetime(2000, MONTHS.index(month) + 1, int(day), hour, minute, second)
        except ValueError:
            return {}, body
        return {"format": "rfc3164", **header.groupdict()}, raw[header.end():]
    priority = int(pri[1])
    if priority > 191:
        return {}, raw
    body = body[pri.end():]
    if body.startswith("CEF:"):
        return {"priority": priority}, body
    try:
        if header := RFC5424.match(body):
            timestamp = header["timestamp"]
            if timestamp != "-":
                if not ISO_TIME.fullmatch(timestamp):
                    return {}, raw
                datetime.fromisoformat(timestamp)
            message = rfc5424_message(body[header.end():])
            return {"priority": priority, "format": "rfc5424", **header.groupdict()}, message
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
    if body is not None:
        body = body.removeprefix("\ufeff")
        if not body.strip() or (not fields and not body.startswith("CEF:")):
            return None
    event = {"class": "unknown", "raw": raw}
    if fields:
        event["syslog"] = fields
    if body is not None and body.startswith("CEF:"):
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
            "rate_limited": previous.get("rate_limited", 0),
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
    sample = {"rx_socket": inode, "rx_drops": count, "sampled_at": time.time()}
    atomic_write(directory / "drops.json", json.dumps(sample) + "\n")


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
    window_second = None
    datagrams = 0
    while not stopping:
        try:
            payload, _, flags, peer = listener.recvmsg(MAX_DATAGRAM)
        except TimeoutError:
            peer = None
        elapsed = time.monotonic()
        if peer is not None and peer[0] == sender:
            second = int(elapsed)
            if second != window_second:
                window_second = second
                datagrams = 0
            if datagrams >= MAX_DATAGRAMS_PER_SECOND:
                feed.stats["rate_limited"] += 1
            else:
                datagrams += 1
                # UDP frames one line per datagram, including embedded newlines.
                raw = "" if flags & socket.MSG_TRUNC else payload.decode("utf-8", "surrogateescape").removesuffix("\n").removesuffix("\r")
                feed.record(raw, peer[0], time.time())
            dirty = True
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

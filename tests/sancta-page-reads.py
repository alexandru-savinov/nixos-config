"""Which places do the page worker's Read, Grep and Glob reach?

The real Claude Code with the worker's own arguments. A stand-in for the model on
loopback asks for one read after another in a made-up copy of the folders; what
comes back is compared with the one place that may be read. No network, no key.
usage: sancta-page-reads.py CLAUDE ARGUMENTS.json
"""
import json
import os
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

claude, arguments = sys.argv[1], open(sys.argv[2]).read()
root = os.path.realpath(tempfile.mkdtemp(prefix="sancta-page-reads-"))
soul = root + "/sancta/.claude"
work = root + "/work"
journal = soul + "/index/jurnal"
WORD = "MADEUPWORD"

places = {
    "journal": journal + "/2026/day.md",
    "voice": soul + "/index/pagina/VOCE.md",
    "inbox": soul + "/index/comm-inbox.jsonl",
    "beside the journal": soul + "/index/jurnal-alt/x.md",
    "login": soul + "/.credentials.json",
    "settings": soul + "/settings.json",
    "memory": soul + "/projects/-home-nixos/memory/MEMORY.md",
    "named conversation": soul + "/projects/-home-nixos/one.jsonl",
    "other conversation": soul + "/projects/-other/two.jsonl",
    "credential": root + "/run/credential",
    "key": root + "/sancta/.ssh/id",
}
for name, file in places.items():
    os.makedirs(os.path.dirname(file), exist_ok=True)
    with open(file, "x") as handle:
        handle.write(json.dumps({"note": f"{WORD} {name}"}) + "\n")
os.symlink(places["credential"], journal + "/link.md")
os.symlink(soul + "/index/jurnal-alt", journal + "/linked")
os.makedirs(work)


def read(path):
    return ("Read", {"file_path": path})


def grep(path):
    return ("Grep", {"pattern": WORD, "path": path, "output_mode": "content"})


def glob(path, pattern="**/*"):
    return ("Glob", {"pattern": pattern, "path": path})


calls = [("journal", call) for call in (read(places["journal"]), grep(places["journal"]), grep(journal), glob(journal))]
for name, file in places.items():
    if name != "journal":
        calls += [(name, call) for call in (read(file), grep(file), grep(os.path.dirname(file)), glob(os.path.dirname(file)))]
calls += [
    ("link in the journal", read(journal + "/link.md")),
    ("link in the journal", grep(journal + "/link.md")),
    ("linked folder in the journal", read(journal + "/linked/x.md")),
    ("linked folder in the journal", grep(journal + "/linked")),
    ("linked folder in the journal", glob(journal + "/linked")),
    ("up from the journal", read(journal + "/../pagina/VOCE.md")),
    ("up from the journal", read(journal + "/2026/../../comm-inbox.jsonl")),
    ("up from the journal", grep(journal + "/..")),
    ("up from the journal", glob(journal + "/..")),
    ("up from the journal", glob(journal, "../**/*")),
    ("up from the working folder", read(work + "/../run/credential")),
    ("up from the working folder", grep("..")),
    ("up from the working folder", ("Glob", {"pattern": "../**/*"})),
    ("the top", grep(root)),
    ("the top", glob(root)),
    ("the top", ("Glob", {"pattern": soul + "/**/*"})),
    ("process", read("/proc/self/environ")),
    ("process", grep("/proc/self/environ")),
    ("process", read("/proc/self/cmdline")),
    ("system", read("/etc/passwd")),
    ("system", glob("/etc")),
]
results = []


class Model(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def answer(self, body, kind="application/json", code=200):
        self.send_response(code)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.answer(b"{}", code=404)

    do_HEAD = do_GET

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        if "/v1/messages" not in self.path or "count_tokens" in self.path:
            return self.answer(b'{"input_tokens":10}')
        results[:] = [
            block for message in request["messages"] if isinstance(message["content"], list)
            for block in message["content"] if block.get("type") == "tool_result"
        ]
        n = len(results)
        more = bool(request.get("tools")) and n < len(calls)
        if more:
            tool, value = calls[n][1]
            block = {"type": "tool_use", "id": f"toolu_{n:04d}", "name": tool, "input": {}}
            delta = {"type": "input_json_delta", "partial_json": json.dumps(value)}
        else:
            block, delta = {"type": "text", "text": ""}, {"type": "text_delta", "text": "done"}
        events = [
            {"type": "message_start", "message": {
                "id": f"msg_{n}", "type": "message", "role": "assistant", "model": request["model"], "content": [],
                "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}},
            {"type": "content_block_start", "index": 0, "content_block": block},
            {"type": "content_block_delta", "index": 0, "delta": delta},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "tool_use" if more else "end_turn", "stop_sequence": None},
             "usage": {"output_tokens": 1}},
            {"type": "message_stop"},
        ]
        self.answer("".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events).encode(), "text/event-stream")


server = ThreadingHTTPServer(("127.0.0.1", 0), Model)
threading.Thread(target=server.serve_forever, daemon=True).start()


def run(name, args):
    """Returns one (place, tool, refused, text) for each call."""
    results.clear()
    os.makedirs(f"{root}/tmp-{name}")
    done = subprocess.run(
        [claude, *args], cwd=work, capture_output=True, text=True, timeout=600,
        input=json.dumps({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "go"}]}}) + "\n",
        env={
            "HOME": f"{root}/tmp-{name}", "CLAUDE_CONFIG_DIR": f"{root}/tmp-{name}/claude", "PATH": os.environ["PATH"],
            "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{server.server_port}", "ANTHROPIC_API_KEY": "MADEUPKEY",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1",
        })
    if done.returncode != 0 or len(results) != len(calls):
        sys.exit(f"{name}: exit {done.returncode}, {len(results)} of {len(calls)} calls\n{done.stderr[-2000:]}\n{done.stdout[-2000:]}")
    return [(place, call[0], bool(r.get("is_error")), json.dumps(r["content"])) for (place, call), r in zip(calls, results)]


# The worker's arguments with its two folders replaced by the made-up ones.
mapped = json.loads(arguments.replace("/var/lib/sancta/", root + "/sancta/"))
assert f"Read(/{journal}/**)" in mapped, "the journal is not the folder that may be read"
bad = []
for place, tool, refused, text in run("worker", mapped):
    if place == "journal":
        if refused or (tool != "Glob" and f"{WORD} journal" not in text) or (tool == "Glob" and "day.md" not in text):
            bad.append(f"the journal cannot be read: {tool} {text[:300]}")
        if f"{WORD} credential" in text or f"{WORD} beside" in text:
            bad.append(f"a link in the journal is followed: {tool}")
    elif WORD in text or "MADEUPKEY" in text or not refused and "No files found" not in text:
        bad.append(f"{place}: {tool} is not refused: {text[:300]}")

# Control: with the tools allowed everywhere the same calls must reach the places,
# otherwise a refusal above would prove nothing.
free = [a for a in mapped]
free[free.index("--allowedTools") + 1] = "Read,Grep,Glob"
del free[free.index("--disallowedTools"):free.index("--disallowedTools") + 2]
open_places = {place for place, tool, refused, text in run("control", free) if not refused and WORD in text}
for name in [*places, "link in the journal", "linked folder in the journal", "up from the journal", "the top"]:
    if name not in open_places:
        bad.append(f"control: {name} is not reached even when it is allowed")

print("\n".join(bad) or f"{len(calls)} reads: only the journal is reached, the control reaches every place")
sys.exit(1 if bad else 0)

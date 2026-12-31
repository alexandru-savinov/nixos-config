"""One page turn with the hooks of this machine, without a real model.

Runs the relay of this branch with the worker's own arguments, PATH and settings
(worker.json, written by `nix eval`), but with a made-up conversation, inbox and
key, all in a new folder. A stand-in for the model on loopback gives the answers.
It opens no real conversation, inbox, key or journal, needs no network and costs
nothing. Of the real index and hooks folders it reads only names, sizes and times.
What it cannot show: the unit's own fence (read-only system, private /tmp).

usage: python3 -I -B page-turn.py [--claim "a sentence that claims a system state"]
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

here = os.path.dirname(os.path.realpath(__file__))
worker = json.load(open(sys.argv[sys.argv.index("--worker") + 1] if "--worker" in sys.argv else here + "/worker.json"))
real = "/var/lib/sancta/.claude"
claim = sys.argv[sys.argv.index("--claim") + 1] if "--claim" in sys.argv else \
    "Am verificat: serviciul sancta-worker rulează, totul este activ și verde."
root = os.path.realpath(tempfile.mkdtemp(prefix="page-turn-"))
NUMBER = "00000000-0000-4000-8000-000000000000"
NOW = "2026-01-02T03:04:05.678Z"

for name in ("CLAUDE_BIN", "PATH"):
    for part in worker["environment"][name].split(":"):
        if not os.path.exists(part) and "/sbin" not in part:
            sys.exit(f"not on this machine: {part}")


class Model(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    text, tool, finals = "", None, 0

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
        used = any(block.get("type") == "tool_result" for message in request["messages"]
                   if isinstance(message["content"], list) for block in message["content"])
        more = bool(request.get("tools")) and Model.tool is not None and not used
        if more:
            block = {"type": "tool_use", "id": "toolu_1", "name": "Read", "input": {}}
            delta = {"type": "input_json_delta", "partial_json": json.dumps({"file_path": Model.tool})}
        else:
            text = Model.text
            if request.get("tools"):
                Model.finals += 1
                if Model.finals > 1:
                    text = f"ANSWER NUMBER {Model.finals}"
            block, delta = {"type": "text", "text": ""}, {"type": "text_delta", "text": text}
        events = [
            {"type": "message_start", "message": {
                "id": "msg_1", "type": "message", "role": "assistant", "model": request["model"], "content": [],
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


def times():
    """Names, sizes and times of the real index and hooks folders; no file is opened."""
    found = {}
    for top in (real + "/index", real + "/hooks"):
        for folder, _, files in os.walk(top):
            for file in files:
                path = os.path.join(folder, file)
                try:
                    info = os.lstat(path)
                except OSError:
                    continue
                found[path[len(real) + 1:]] = (info.st_size, info.st_mtime_ns)
    return found


def changed(before, after):
    names = {name for name in before.keys() | after.keys() if before.get(name) != after.get(name)}
    known = sorted(name for name in names if re.search(r"^index/(statusline/|comm-)|^hooks/evidence-gate-last-input", name))
    return f"{len(names)} files" + (f", among them {', '.join(known)}" if known else "") \
        + (f", {len(names) - len(known)} with other names" if len(names) > len(known) else "")


def turn(name, text, tool=None, watch=True):
    place = f"{root}/{name}"
    os.makedirs(place + "/state", mode=0o700)
    os.makedirs(place + "/work")
    tee = place + "/claude"
    with open(tee, "x") as file:  # the real program, its output also kept in a file
        file.write(f"#!{sys.executable} -IB\nimport subprocess, sys\n"
                   f"args = [{worker['environment']['CLAUDE_BIN']!r}, *sys.argv[1:]] + {['--include-hook-events'] if watch else []!r}\n"
                   f"child = subprocess.Popen(args, stdout=subprocess.PIPE)\n"
                   f"with open({place + '/stream'!r}, 'xb') as copy:\n"
                   "    for line in child.stdout:\n"
                   "        copy.write(line)\n        sys.stdout.buffer.write(line)\n        sys.stdout.buffer.flush()\n"
                   "sys.exit(child.wait())\n")
    os.chmod(tee, 0o700)
    human = {"type": "user", "sessionId": NUMBER, "timestamp": NOW, "origin": {"kind": "human"},
             "message": {"role": "user", "content": "A made-up earlier message."}}
    files = {
        NUMBER + ".jsonl": json.dumps(human) + "\n", "voice.md": "Answer briefly.\n", "cursor": '{"offset":0}\n',
        "inbox": json.dumps({"ts": NOW, "decision": "proceed", "message": "A made-up question."}) + "\n",
        "work/file.md": "A made-up file.\n",
    }
    for file, content in files.items():
        with open(f"{place}/{file}", "x") as handle:
            handle.write(content)
    env = {
        **worker["environment"], "USER": "sancta", "LOGNAME": "sancta",
        "CLAUDE_BIN": tee, "SANCTA_CONVERSATION": f"{place}/{NUMBER}.jsonl", "SANCTA_CURSOR": place + "/cursor",
        "SANCTA_FAILURE": place + "/failure", "SANCTA_INBOX": place + "/inbox", "SANCTA_INSTRUCTIONS": place + "/voice.md",
        "SANCTA_PROJECT_DIR": place + "/work", "SANCTA_REPLIES": place + "/replies", "SANCTA_STATE": place + "/state",
        "SANCTA_WORKER_READY": place + "/ready",
        "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{server.server_port}", "ANTHROPIC_API_KEY": "MADEUPKEY",
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
    }
    Model.text, Model.tool, Model.finals = text, place + "/work/file.md" if tool else None, 0
    before = times()
    relay = subprocess.Popen([worker["node"], here + "/../hosts/sancta-choir/membrane/relay.mjs"], env=env,
                             stdout=open(place + "/log", "x"), stderr=subprocess.STDOUT)
    end = time.time() + 120
    while time.time() < end and relay.poll() is None and not os.path.exists(place + "/replies"):
        time.sleep(0.2)
    time.sleep(2)
    relay.terminate()
    relay.wait(20)
    after = times()
    replies = [json.loads(line) for line in open(place + "/replies")] if os.path.exists(place + "/replies") else []
    stream = [json.loads(line) for line in open(place + "/stream")] if os.path.exists(place + "/stream") else []
    same = [reply.get("text") for reply in replies] == [text] and replies[0].get("kind") != "notice"
    print(f"\n== {name}")
    print("  answer on the page:", "exactly the model's first answer" if same else
          f"DIFFERENT: {[(r.get('kind', 'reply'), r.get('text', '')[:80]) for r in replies]}")
    print("  model asked for a final answer:", Model.finals, "times")
    if watch:
        hooks = [event for event in stream if event.get("subtype") == "hook_response"]
        started = [event for event in stream if event.get("subtype") == "hook_started"]
        print(f"  hooks started: {len(started)}, finished: {len(hooks)}")
        for event in hooks:
            words = event.get("stderr") or ""
            why = "program not found" if re.search(r"not found|No such file", words) else f"{len(words)} characters of errors"
            print(f"    {event.get('hook_event')}: code {event.get('exit_code')}, {event.get('outcome')}, {why}, "
                  f"{len(event.get('stdout') or '')} characters of output")
    print("  changed in the real index and hooks folders:", changed(before, after))
    left = [file for _, _, found in os.walk(place + "/state") for file in found]
    print("  left in the turn's own folder:", len(left), "files")
    return same


print("made-up files in", root)
print("managed settings on this machine:", os.path.exists("/etc/claude-code/managed-settings.json"))
before = times()
time.sleep(15)
print("changed in 15 quiet seconds, for comparison:", changed(before, times()))
good = [
    turn("plain", "Bună seara. Mulțumesc pentru mesaj."),
    turn("claims-a-state", claim),
    turn("reads-a-file", "Am citit fișierul.", tool=True),
    turn("claims-a-state-exact-arguments", claim, watch=False),
]
print("\nRESULT:", "the page shows the model's first answer in all four turns" if all(good) else "at least one answer differs, see above")
sys.exit(0 if all(good) else 1)

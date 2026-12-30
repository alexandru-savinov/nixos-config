"""A stand-in for the model: plays the listed tool calls one by one, then ends.

usage: claude-fake-api.py PORT CALLS_JSON LOG
Each request appends one line to LOG with the tool results it carried, so the
last line holds every result. CALLS_JSON is read anew for each request."""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self): self.out(404, b"{}", "application/json")
    do_HEAD = do_GET
    def out(self, code, body, ct):
        self.send_response(code); self.send_header("content-type", ct)
        self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        if "/v1/messages" not in self.path or "count_tokens" in self.path:
            return self.out(200, b'{"input_tokens":10}', "application/json")
        tools = [t.get("name") for t in req.get("tools", [])]
        results = [b for m in req["messages"] if isinstance(m["content"], list) for b in m["content"] if b.get("type") == "tool_result"]
        main = "Read" in tools and "Bash" in tools
        if main:
            with open(sys.argv[3], "a") as f:
                f.write(json.dumps(results) + "\n")
        with open(sys.argv[2]) as f:
            calls = json.load(f)
        n = len(results)
        if main and n < len(calls):
            c = calls[n]; block = {"type": "tool_use", "id": f"toolu_{n:03d}", "name": c["name"], "input": {}}; stop = "tool_use"
            delta = {"type": "input_json_delta", "partial_json": json.dumps(c["input"])}
        else:
            block = {"type": "text", "text": ""}; delta = {"type": "text_delta", "text": "done"}; stop = "end_turn"
        msg = {"id": "msg_x", "type": "message", "role": "assistant", "model": req.get("model"), "content": [], "stop_reason": None,
               "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
        if not req.get("stream"):
            b = dict(block)
            if stop == "tool_use": b["input"] = c["input"]
            else: b["text"] = "done"
            return self.out(200, json.dumps({**msg, "content": [b], "stop_reason": stop}).encode(), "application/json")
        ev = [{"type": "message_start", "message": msg}, {"type": "content_block_start", "index": 0, "content_block": block},
              {"type": "content_block_delta", "index": 0, "delta": delta}, {"type": "content_block_stop", "index": 0},
              {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None}, "usage": {"output_tokens": 1}}, {"type": "message_stop"}]
        self.out(200, "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in ev).encode(), "text/event-stream")
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()

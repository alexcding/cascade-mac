"""A local stand-in for the Anthropic and OpenAI Responses APIs. A message with SLOW in it streams for ~20 s, so a
turn can be worked on mid-way; every request's last user text is logged to requests.log as a JSON line."""
import json, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = sys.argv[2]
lock = threading.Lock()


def last_user_text(body):
    texts = []
    for m in body.get("messages", []) or []:
        if m.get("role") != "user":
            continue
        c = m.get("content")
        if isinstance(c, str):
            texts.append(c)
        else:
            texts.append(" ".join(p.get("text", "") for p in c if isinstance(p, dict) and p.get("type") == "text"))
    for item in body.get("input", []) or []:
        if isinstance(item, dict) and item.get("role") == "user":
            for p in item.get("content", []) or []:
                if isinstance(p, dict) and p.get("type") in ("input_text", "text"):
                    texts.append(p.get("text", ""))
    return texts


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_GET(self):
        body = b'{"data":[],"models":[]}'
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def sse(self, event, data):
        self.wfile.write(f"event: {event}\ndata: {json.dumps(data)}\n\n".encode())
        self.wfile.flush()

    def do_POST(self):
        n = int(self.headers.get("content-length", 0))
        raw = self.rfile.read(n)
        try:
            body = json.loads(raw or b"{}")
        except Exception:
            body = {}
        texts = last_user_text(body)
        with lock, open(LOG, "a") as f:
            f.write(json.dumps({"t": time.time(), "path": self.path, "users": texts[-3:]}) + "\n")
        slow = any("SLOW" in t for t in texts[-1:])
        if self.path.startswith("/v1/messages") and "count_tokens" in self.path:
            return self.json({"input_tokens": 10})
        if self.path.startswith("/v1/messages"):
            if not body.get("stream"):
                return self.json({"id": "msg_x", "type": "message", "role": "assistant", "model": body.get("model", "m"),
                                  "content": [{"type": "text", "text": "ok"}], "stop_reason": "end_turn", "stop_sequence": None,
                                  "usage": {"input_tokens": 1, "output_tokens": 1}})
            self.stream_headers()
            self.sse("message_start", {"type": "message_start", "message": {"id": "msg_1", "type": "message", "role": "assistant",
                     "model": body.get("model", "m"), "content": [], "stop_reason": None, "stop_sequence": None,
                     "usage": {"input_tokens": 1, "output_tokens": 1}}})
            self.sse("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
            try:
                for i in range(40 if slow else 1):
                    self.sse("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": f"word{i} "}})
                    if slow:
                        time.sleep(0.5)
                self.sse("content_block_stop", {"type": "content_block_stop", "index": 0})
                self.sse("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 5}})
                self.sse("message_stop", {"type": "message_stop"})
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        if self.path.endswith("/responses"):
            self.stream_headers()
            self.sse("response.created", {"type": "response.created", "response": {"id": "resp_1"}})
            try:
                text = ""
                for i in range(40 if slow else 1):
                    text += f"word{i} "
                    self.sse("response.output_text.delta", {"type": "response.output_text.delta", "item_id": "m1", "output_index": 0, "content_index": 0, "delta": f"word{i} "})
                    if slow:
                        time.sleep(0.5)
                self.sse("response.output_item.done", {"type": "response.output_item.done", "output_index": 0, "item": {
                    "type": "message", "role": "assistant", "id": "m1", "content": [{"type": "output_text", "text": text}]}})
                self.sse("response.completed", {"type": "response.completed", "response": {"id": "resp_1", "usage": {
                    "input_tokens": 1, "input_tokens_details": None, "output_tokens": 1, "output_tokens_details": None, "total_tokens": 2}}})
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        self.json({})

    def stream_headers(self):
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("cache-control", "no-cache")
        self.send_header("connection", "close")
        self.end_headers()
        self.close_connection = True

    def json(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()

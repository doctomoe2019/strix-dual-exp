#!/usr/bin/env python3
"""A small stand-in for a gufo text server, for testing without a GPU.

It answers /ready, /health, /v1/models, /v1/chat/completions and
/v1/messages, streams chat completions as SSE when asked, and echoes its
model name in every reply. /v1/models has gufo's shape: with --context the
entry carries the context length and the input modalities (text, and image
with --vision). With --preview-bug it imitates the DeepSeek pair
before the fix: a sampled plain-softmax request whose answer is not a near
certainty fails with HTTP 500 "first-token preview disagrees with decoding".

Usage: fake_llm.py --port N --name MODEL [--context N] [--vision]
                    [--preview-bug] [--startup-s N]
                   [--ready-file FILE] [--slow-stream N]
"""
import argparse
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = {"ready": False}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("fake[%s] %s\n" % (STATE["name"], fmt % args))

    def body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            data = b""
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip() or b"0", 16)
                if size == 0:
                    self.rfile.readline()
                    return data
                data += self.rfile.read(size)
                self.rfile.readline()
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def send(self, status, payload, content_type="application/json"):
        data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def do_GET(self):
        if not STATE["ready"]:
            return self.send(503, {"error": "loading"}, "application/json")
        if self.path in ("/ready", "/health"):
            return self.send(200, {"status": "ready", "model": STATE["name"]})
        if self.path == "/v1/models":
            entry = {"id": STATE["name"], "object": "model", "created": STATE["created"],
                     "owned_by": "gufo"}
            if STATE["context"]:
                entry["context_length"] = STATE["context"]
                entry["architecture"] = {"input_modalities": ["text"] + (
                    ["image"] if STATE["vision"] else [])}
            return self.send(200, {"object": "list", "data": [entry]})
        self.send(404, {"error": "not found"})

    do_HEAD = do_GET

    def do_POST(self):
        raw = self.body()
        if not STATE["ready"]:
            return self.send(503, {"error": "loading"})
        if self.path not in ("/v1/chat/completions", "/v1/messages"):
            return self.send(404, {"error": "not found"})
        try:
            req = json.loads(raw or b"{}")
        except ValueError:
            return self.send(400, {"error": {"message": "bad json"}})
        model = req.get("model") or STATE["name"]
        if model != STATE["name"]:
            return self.send(404, {"error": {"message": "model not found",
                                              "code": "model_not_found"}})
        prompt = " ".join(str(m.get("content") or "") for m in req.get("messages") or [])
        stream = bool(req.get("stream")) and self.path == "/v1/chat/completions"
        if STATE["preview_bug"] and self.sampled_plain(req) and "single word" not in prompt:
            return self.send(500, {"error": {"message": "first-token preview disagrees "
                                                       "with decoding",
                                             "type": "internal_error"}})
        seed = req.get("seed")
        tag = f"{STATE['name']} seed={seed} len={len(raw)}"
        answer = "pong" if "single word" in prompt else f"An answer from {tag}."
        if stream:
            return self.stream(answer, tag, 0.4 if req.get("slow") else STATE["slow_stream"])
        if self.path == "/v1/chat/completions":
            return self.send(200, {
                "id": "chatcmpl-fake", "object": "chat.completion", "model": model,
                "choices": [{"index": 0, "finish_reason": "stop",
                             "message": {"role": "assistant", "content": answer,
                                         "reasoning_content": f"thinking about {tag}"}}],
                "usage": {"prompt_tokens": len(prompt.split()), "completion_tokens": 8}})
        self.send(200, {"id": "msg_fake", "type": "message", "role": "assistant",
                        "model": model, "stop_reason": "end_turn",
                        "content": [{"type": "thinking", "thinking": f"thinking about {tag}"},
                                    {"type": "text", "text": answer}]})

    @staticmethod
    def sampled_plain(req):
        temperature = req.get("temperature")
        top_p = req.get("top_p")
        return (temperature is None or temperature > 0) and (top_p is None or top_p == 1)

    def stream(self, answer, tag, delay=0.0):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        pieces = [f"An answer from {tag}. ".split(" ")[0], " ".join(answer.split(" ")[1:])]
        for piece in ["I ", "think ", "then ", answer, None]:
            event = {"id": "chatcmpl-fake", "object": "chat.completion.chunk", "model": STATE["name"],
                     "choices": [{"index": 0, "delta": {} if piece is None else
                                  {"content": piece}, "finish_reason": None}]}
            if piece is None:
                event["choices"][0]["finish_reason"] = "stop"
            data = ("data: " + json.dumps(event) + "\n\n").encode()
            try:
                self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                return
            time.sleep(delay)
        for data in (b"data: [DONE]\n\n",):
            self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--name", required=True)
    parser.add_argument("--context", type=int, default=0,
                        help="report this context length in /v1/models (0: none)")
    parser.add_argument("--vision", action="store_true",
                        help="report the image modality in /v1/models")
    parser.add_argument("--preview-bug", action="store_true")
    parser.add_argument("--startup-s", type=float, default=0)
    parser.add_argument("--slow-stream", type=float, default=0)
    parser.add_argument("--ready-file")
    args = parser.parse_args()
    STATE["name"] = args.name
    STATE["context"] = args.context
    STATE["vision"] = args.vision
    STATE["created"] = int(time.time())
    STATE["preview_bug"] = args.preview_bug
    STATE["slow_stream"] = args.slow_stream
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True

    def become_ready():
        time.sleep(args.startup_s)
        STATE["ready"] = True
        if args.ready_file:
            open(args.ready_file, "w").write("ready\n")

    threading.Thread(target=become_ready, daemon=True).start()
    server.serve_forever()


if __name__ == "__main__":
    main()

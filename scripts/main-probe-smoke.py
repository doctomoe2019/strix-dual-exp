#!/usr/bin/env python3
"""Smoke checks for a candidate serve on one port: correctness first.

Each check answers PASS or FAIL with the evidence beside it, and every raw
response is kept under the evidence directory. Requests are small and
sequential, so the whole run takes about a minute.

Usage: main-probe-smoke.py --port 15005 [--model NAME] [--reasoning-effort LEVEL] [--out DIR]

--reasoning-effort adds that effort to every /v1/chat/completions body. A
model that thinks before it answers (DeepSeek V4.1 Flash) needs "none" here,
or a short max_tokens can end inside its reasoning.
"""

import argparse
import base64
import hashlib
import http.client
import json
import os
import socket
import struct
import time
import zlib

COLOR = {"green": "\033[32m", "red": "\033[31m", "yellow": "\033[33m",
          "off": "\033[0m"}


def red_png(size=96):
    """A solid red square, as a PNG the model's encoder accepts."""
    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data +
                struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))
    rows = b"".join(b"\x00" + b"\xff\x00\x00" * size for _ in range(size))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))


class Smoke:
    def __init__(self, port, model, out, reasoning_effort=None):
        self.port, self.model, self.out = port, model, out
        self.reasoning_effort = reasoning_effort
        self.results = []
        self.count = 0

    def with_effort(self, path, body):
        """The chat route takes reasoning_effort; other routes keep their body."""
        if (self.reasoning_effort and path == "/v1/chat/completions"
                and isinstance(body, dict) and "reasoning_effort" not in body):
            return dict(body, reasoning_effort=self.reasoning_effort)
        return body

    def keep(self, name, obj):
        self.count += 1
        with open(os.path.join(self.out, f"{self.count:02d}-{name}.json"), "w") as file:
            json.dump(obj, file, indent=1, sort_keys=True, default=str)
            file.write("\n")

    def post(self, path, body, timeout=300):
        body = self.with_effort(path, body)
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        started = time.time()
        conn.request("POST", path, json.dumps(body).encode(),
                     {"Content-Type": "application/json"})
        raw = conn.getresponse().read()
        conn.close()
        try:
            parsed = json.loads(raw)
        except ValueError:
            parsed = {"_raw": raw[:400].decode(errors="replace")}
        return parsed, round((time.time() - started) * 1000)

    def text(self, response):
        try:
            message = response["choices"][0]["message"]
        except (KeyError, IndexError, TypeError):
            return ""
        content = message.get("content")
        if isinstance(content, list):
            content = "".join(part.get("text", "") for part in content
                              if isinstance(part, dict))
        # Only content: the model thinks first, and a check must not be
        # satisfied by its reasoning.
        return content or ""

    def record(self, name, ok, detail):
        self.results.append((name, bool(ok), detail))
        color = COLOR["green"] if ok else COLOR["red"]
        print(f"  {color}{'PASS' if ok else 'FAIL'}{COLOR['off']}  {name}: {detail}",
              flush=True)

    def sanity(self):
        body = {"model": self.model, "temperature": 0, "max_tokens": 512,
                "messages": [{"role": "user", "content":
                              "What is 17*23? Reply with only the number."}]}
        response, ms = self.post("/v1/chat/completions", body)
        self.keep("sanity", {"request": body, "response": response, "ms": ms})
        answer = self.text(response).strip()
        finish = response.get("choices", [{}])[0].get("finish_reason") if isinstance(response.get("choices"), list) else None
        self.record("sanity 17*23", answer.replace(",", "") == "391",
                    f"finish={finish} content={answer[:40]!r} in {ms} ms")

    def tool(self):
        body = {"model": self.model, "temperature": 0, "max_tokens": 200,
                "messages": [{"role": "user", "content":
                              "Use the calculator tool to compute 144 * 12."}],
                "tools": [{"type": "function", "function": {
                    "name": "calculate", "description": "Evaluate an arithmetic expression",
                    "parameters": {"type": "object", "properties": {
                        "expression": {"type": "string"}},
                        "required": ["expression"]}}}]}
        response, ms = self.post("/v1/chat/completions", body)
        self.keep("tool", {"request": body, "response": response, "ms": ms})
        try:
            choice = response["choices"][0]
            call = choice["message"]["tool_calls"][0]["function"]
            expression = json.loads(call["arguments"]).get("expression", "")
            ok = (choice.get("finish_reason") == "tool_calls" and
                  call["name"] == "calculate" and
                  expression.replace(" ", "") == "144*12")
            detail = f"{choice.get('finish_reason')} {call['name']}({call['arguments']}) in {ms} ms"
        except (KeyError, IndexError, TypeError, ValueError) as error:
            ok, detail = False, f"no usable tool call ({error}); finish={response!r:.160}"
        self.record("tool call", ok, detail)

    def usage(self):
        body = {"model": self.model, "temperature": 0, "max_tokens": 96,
                "messages": [{"role": "user", "content":
                              "Explain in a few sentences why the sky is blue."}]}
        response, ms = self.post("/v1/chat/completions", body)
        usage = response.get("usage", {})
        self.keep("usage", {"request": body, "response": response, "ms": ms})
        gufo = usage.get("gufo") or {}
        detail = (f"prompt={usage.get('prompt_tokens')} completion={usage.get('completion_tokens')} "
                  f"gufo_keys={sorted(gufo)[:12]} in {ms} ms")
        ok = (isinstance(usage.get("prompt_tokens"), int) and usage["prompt_tokens"] > 0 and
              isinstance(usage.get("completion_tokens"), int) and usage["completion_tokens"] > 0)
        self.record("usage fields", ok, detail)

    def image(self):
        url = "data:image/png;base64," + base64.b64encode(red_png()).decode()
        body = {"model": self.model, "temperature": 0, "max_tokens": 512,
                "messages": [{"role": "user", "content": [
                    {"type": "text", "text": "What is the dominant color of this image? Answer with one word."},
                    {"type": "image_url", "image_url": {"url": url}}]}]}
        response, ms = self.post("/v1/chat/completions", body)
        answer = self.text(response).strip()
        self.keep("image", {"response": response, "ms": ms})
        error = response.get("error")
        self.record("image request", "red" in answer.lower(),
                    f"content={answer[:40]!r} in {ms} ms" + (f" error={error}" if error else ""))

    def schema(self):
        body = {"model": self.model, "temperature": 0, "max_tokens": 64,
                "messages": [{"role": "user", "content": "Give me a point in the plane."}],
                "response_format": {"type": "json_schema", "json_schema": {
                    "name": "point", "strict": True, "schema": {
                        "type": "object", "properties": {"x": {"type": "integer"},
                                                         "y": {"type": "integer"}},
                        "required": ["x", "y"], "additionalProperties": False}}}}
        response, ms = self.post("/v1/chat/completions", body)
        answer = self.text(response)
        self.keep("schema", {"response": response, "ms": ms})
        try:
            point = json.loads(answer)
            ok = set(point) == {"x", "y"} and all(isinstance(v, int) for v in point.values())
        except (ValueError, AttributeError):
            ok, point = False, answer[:60]
        self.record("json schema constraint", ok, f"{point} in {ms} ms")

    def messages(self):
        body = {"model": self.model, "max_tokens": 512,
                "messages": [{"role": "user", "content": "Reply with the single word: pong"}]}
        response, ms = self.post("/v1/messages", body)
        self.keep("messages", {"request": body, "response": response, "ms": ms})
        try:
            text = "".join(part.get("text") or ""
                           for part in response["content"]).strip()
        except (KeyError, TypeError):
            text = ""
        self.record("/v1/messages", "pong" in text.lower(),
                    f"{text[:40]!r} in {ms} ms" + (f" error={response['error']}" if response.get("error") else ""))

    def chunked(self):
        """Transfer-Encoding: chunked with Expect: 100-continue, on a raw
        socket so the interim response is observed rather than assumed."""
        payload = json.dumps(self.with_effort("/v1/chat/completions", {
            "model": self.model, "temperature": 0, "max_tokens": 512,
            "messages": [{"role": "user", "content":
                          "What is 6*7? Reply with only the number."}]})).encode()
        with socket.create_connection(("127.0.0.1", self.port), timeout=120) as sock:
            head = ("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                    "Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n"
                    "Expect: 100-continue\r\n\r\n")
            sock.sendall(head.encode())
            interim = b""
            while b"\r\n\r\n" not in interim:
                block = sock.recv(4096)
                if not block:
                    break
                interim += block
            status = interim.split(b"\r\n", 1)[0].decode(errors="replace")
            # Two chunks, an ignored trailer, then the closing chunk.
            half = len(payload) // 2
            sock.sendall(b"%x\r\n%s\r\n" % (half, payload[:half]))
            sock.sendall(b"%x\r\n%s\r\n" % (len(payload) - half, payload[half:]))
            sock.sendall(b"0\r\nX-Ignored: yes\r\n\r\n")
            # The interim response was consumed above, so the final one is
            # read with the ordinary client.
            response = http.client.HTTPResponse(sock, method="POST")
            response.begin()
            final = f"{response.status} {response.reason}"
            raw = response.read()
        try:
            answer = self.text(json.loads(raw)).strip()
        except ValueError:
            answer = raw[:80].decode(errors="replace")
        self.keep("chunked-100-continue", {"interim": status, "final": final, "answer": answer})
        self.record("chunked upload + 100-continue",
                    status.startswith("HTTP/1.1 100") and final.startswith("200") and
                    answer.replace(",", "") == "42",
                    f"interim={status!r} final={final!r} content={answer[:20]!r}")

    def run(self):
        started = time.time()
        for check in (self.sanity, self.tool, self.usage, self.image,
                      self.schema, self.messages, self.chunked):
            try:
                check()
            except Exception as error:  # a check that cannot run is a failure
                self.record(check.__name__, False, f"exception {type(error).__name__}: {error}")
        failed = [name for name, ok, _ in self.results if not ok]
        print(f"smoke: {len(self.results) - len(failed)}/{len(self.results)} passed"
              f" in {round(time.time() - started)} s" + (f"; FAILED: {failed}" if failed else ""))
        return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=15005)
    parser.add_argument("--model", default="Qwen3.8-Flash-Next")
    parser.add_argument("--reasoning-effort", default=None,
                        help="add this reasoning_effort to chat request bodies")
    parser.add_argument("--out", default="/root/strix-dual-exp/evidence/main-probe/smoke")
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)
    return Smoke(args.port, args.model, args.out, args.reasoning_effort).run()


if __name__ == "__main__":
    raise SystemExit(main())

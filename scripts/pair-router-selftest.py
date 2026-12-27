#!/usr/bin/env python3
"""Exercise pair-router.py without a GPU.

Two fake-text-server.py processes stand in for the pair's two models and a
stand-in for pair-residency.sh (this file, called with --swap) switches them:
it stops the running fake, starts the other, waits for its /ready and, like
the real command, tells the router what holds (FAKE_NO_NOTIFY=1 leaves that
out). The scenarios cover plain forwarding, the swap on request, requests
that arrive during a swap, streaming, drain, the idle and max-residency
returns, a failed swap, chunked uploads with 100-continue, a swap made
outside the router, and the router's own routes: the model list with what
each server reports for itself (kept across a swap and a restart of the
router) and one model by name.

Usage: pair-router-selftest.py [--port N] [--default qwen|ds41] [--keep]
  --port N       the router's port for the test (default 18990); the fakes
                 take the two ports above it
  --default KEY  which model is the default for the run (default qwen): every
                 scenario is written in terms of the default and the other
                 model, so both settings are exercised
Exit status is 0 when every scenario passes.
"""
import argparse
import http.client
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROUTER = os.path.join(HERE, "pair-router.py")
FAKE = os.path.join(HERE, "fake-text-server.py")
MODELS = {"qwen": "fake-qwen", "ds41": "fake-ds41"}
# What each fake reports for itself in /v1/models; the values need only differ.
CONTEXT = {"qwen": 4096, "ds41": 8192}
VISION = {"qwen": False, "ds41": True}
MODALITIES = {key: ["text"] + (["image"] if VISION[key] else []) for key in MODELS}
ALIASES = {"qwen": "qwen", "ds41": "deepseek"}    # one alias of each model


# ---- the stand-in for pair-residency.sh -----------------------------------
def fake_swap(target):
    control = json.load(open(os.environ["FAKE_CONTROL"]))
    running = control.get("pid")
    if running:
        try:
            os.kill(running, signal.SIGTERM)
            for _ in range(50):
                os.kill(running, 0)
                time.sleep(0.05)
        except OSError:
            pass
    if control.get("fail") == target:
        json.dump(dict(control, pid=None), open(os.environ["FAKE_CONTROL"], "w"))
        print(f"fake swap -> {target}: failing on request", file=sys.stderr)
        return 1
    port = int(os.environ["FAKE_QWEN_PORT" if target == "qwen" else "FAKE_DS41_PORT"])
    startup = 0.8 if target == os.environ.get("FAKE_DEFAULT", "qwen") else 1.5
    child = subprocess.Popen([sys.executable, FAKE, "--port", str(port),
                              "--name", MODELS[target], "--startup-s", str(startup),
                              "--context", str(CONTEXT[target]),
                              *(["--vision"] if VISION[target] else [])],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    json.dump(dict(control, pid=child.pid), open(os.environ["FAKE_CONTROL"], "w"))
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/ready", timeout=1) as r:
                if r.status == 200:
                    print(f"fake swap -> {target}: ready", file=sys.stderr)
                    if not os.environ.get("FAKE_NO_NOTIFY"):
                        urllib.request.urlopen(urllib.request.Request(
                            f"http://127.0.0.1:{os.environ['FAKE_ROUTER_PORT']}/pair/rediscover",
                            data=b"", method="POST"), timeout=10)
                    return 0
        except Exception:  # noqa: BLE001
            pass
        time.sleep(0.1)
    return 1


# ---- helpers ---------------------------------------------------------------
def post(port, path, body, headers=None, timeout=60):
    data = json.dumps(body).encode()
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data,
                                 headers={"Content-Type": "application/json", **(headers or {})})
    started = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.load(resp), resp.headers, time.time() - started
    except urllib.error.HTTPError as error:
        raw = error.read()
        try:
            parsed = json.loads(raw)
        except ValueError:
            parsed = {"raw": raw[:200].decode(errors="replace")}
        return error.code, parsed, error.headers, time.time() - started


def get(port, path, timeout=10):
    started = time.time()
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=timeout) as resp:
            return resp.status, json.load(resp), resp.headers, time.time() - started
    except urllib.error.HTTPError as error:
        return error.code, error.read()[:200], error.headers, time.time() - started


def stream(port, body, timeout=60):
    """A streamed chat exchange through the router: (status, text, done, seconds)."""
    req = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions",
                                 data=json.dumps(dict(body, stream=True)).encode(),
                                 headers={"Content-Type": "application/json"})
    started, text, done = time.time(), "", False
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            for raw in resp:
                line = raw.decode(errors="replace").strip()
                if not line.startswith("data:"):
                    continue
                data = line[5:].strip()
                if data == "[DONE]":
                    done = True
                    break
                event = json.loads(data)
                text += event["choices"][0]["delta"].get("content") or ""
    except urllib.error.HTTPError as error:
        text = error.read()[:200].decode(errors="replace")
        return error.code, text, False, time.time() - started
    return resp.status, text, done, time.time() - started


def status(port):
    return get(port, "/pair/status")[1]


def wait_resident(port, key, limit=25):
    deadline = time.monotonic() + limit
    while time.monotonic() < deadline:
        if status(port)["resident"] == key:
            return True
        time.sleep(0.25)
    return False


def content(body):
    """The answer text of a chat completion, or "" for anything else."""
    try:
        return body["choices"][0]["message"]["content"] or ""
    except (KeyError, IndexError, TypeError):
        return ""


def chat(model=None, **extra):
    body = {"messages": [{"role": "user", "content": "Describe the sea in one sentence."}],
            "max_tokens": 32}
    if model:
        body["model"] = model
    body.update(extra)
    return body


def chunked_continue(port, model):
    """A chunked request body with Expect: 100-continue on a raw socket."""
    payload = json.dumps(chat(model)).encode()
    with socket.create_connection(("127.0.0.1", port), timeout=30) as sock:
        sock.sendall(("POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\n"
                      "Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n"
                      "Expect: 100-continue\r\n\r\n").encode())
        interim = b""
        while b"\r\n\r\n" not in interim:
            interim += sock.recv(4096)
        sock.sendall(f"{len(payload):x}\r\n".encode() + payload + b"\r\n0\r\n\r\n")
        rest = b""
        while True:
            part = sock.recv(65536)
            if not part:
                break
            rest += part
    head, _, body = rest.partition(b"\r\n\r\n")
    return interim.split(b"\r\n")[0].decode(), head.split(b"\r\n")[0].decode(), \
        json.loads(body)["choices"][0]["message"]["content"]


def free(port):
    """Nothing is listening on the port (TIME_WAIT sockets do not count)."""
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("127.0.0.1", port))
            return True
        except OSError:
            return False


# ---- the scenarios ---------------------------------------------------------
def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--swap", choices=sorted(MODELS), help=argparse.SUPPRESS)
    parser.add_argument("--port", type=int, default=18990)
    parser.add_argument("--default", choices=sorted(MODELS), default="qwen",
                        help="which model is the default for the run")
    parser.add_argument("--keep", action="store_true", help="keep the router and fakes running")
    args = parser.parse_args()
    if args.swap:
        return fake_swap(args.swap)

    router_port = args.port
    qwen_port, ds41_port = router_port + 1, router_port + 2
    for port in (router_port, qwen_port, ds41_port):
        if not free(port):
            print(f"port {port} is in use; pass another --port")
            return 2
    control = os.path.join("/tmp", f"pair-router-selftest-{os.getpid()}.json")
    state_dir = f"/tmp/pair-router-selftest-{os.getpid()}.state"
    json.dump({"pid": None, "fail": None}, open(control, "w"))

    def router_env(**policy):
        env = {k: v for k, v in os.environ.items() if not k.startswith("PAIR_ROUTER_")}
        env.update({
            "PAIR_ROUTER_PORT": str(router_port), "PAIR_ROUTER_BIND": "127.0.0.1",
            "PAIR_ROUTER_SWAP_CMD": f"{sys.executable} {os.path.abspath(__file__)} --swap",
            "PAIR_ROUTER_QWEN_MODEL": MODELS["qwen"], "PAIR_ROUTER_QWEN_PORT": str(qwen_port),
            "PAIR_ROUTER_DS41_MODEL": MODELS["ds41"], "PAIR_ROUTER_DS41_PORT": str(ds41_port),
            "PAIR_ROUTER_IDLE_S": "3", "PAIR_ROUTER_MAX_RESIDENCY_S": "0",
            "PAIR_ROUTER_DRAIN_S": "8", "PAIR_ROUTER_HOLD_S": "60",
            "PAIR_ROUTER_SWAP_TIMEOUT_S": "60", "PAIR_ROUTER_RETRY_AFTER_S": "7",
            "PAIR_ROUTER_POLL_S": "0.5", "PAIR_ROUTER_CLIENT_TIMEOUT_S": "30",
            "PAIR_ROUTER_STATE_DIR": state_dir, "PAIR_ROUTER_DESCRIBE_EVERY_S": "1",
            "FAKE_CONTROL": control, "FAKE_QWEN_PORT": str(qwen_port),
            "FAKE_DS41_PORT": str(ds41_port), "FAKE_ROUTER_PORT": str(router_port),
            "PAIR_ROUTER_DEFAULT": args.default, "FAKE_DEFAULT": args.default,
        })
        for key, value in policy.items():
            env["PAIR_ROUTER_" + key] = str(value)
        return env

    DEF = args.default
    OTH = "ds41" if DEF == "qwen" else "qwen"
    ALIAS_OTH = ALIASES[OTH]    # an alias of the other model
    processes, log = [], open(f"/tmp/pair-router-selftest-{os.getpid()}.log", "w")
    failed = 0

    def start(cmd, env, name):
        child = subprocess.Popen(cmd, env=env, stdout=log, stderr=log)
        processes.append((name, child))
        return child

    def swap_now(target):
        subprocess.run([sys.executable, os.path.abspath(__file__), "--swap", target],
                       env=router_env(), check=False)

    def check(name, ok, detail=""):
        nonlocal failed
        failed += not ok
        print(f"  {'PASS' if ok else 'FAIL'}  {name}: {detail}", flush=True)
        return ok

    def stop_all():
        for _, child in reversed(processes):
            if child.poll() is None:
                child.terminate()
        for _, child in reversed(processes):
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                child.kill()
        pid = json.load(open(control)).get("pid")
        if pid:
            try:
                os.kill(pid, signal.SIGTERM)
            except OSError:
                pass

    try:
        swap_now(DEF)
        router = start([sys.executable, ROUTER], router_env(), "router")
        time.sleep(1.0)
        R = router_port
        PORT = {"qwen": qwen_port, "ds41": ds41_port}

        def entry_of(model_id):
            """The model's entry in the router's list, or {}."""
            return next((m for m in get(R, "/v1/models")[1].get("data", [])
                         if m["id"] == model_id), {})

        def described(entry, key):
            """The entry carries what the fake `key` reports for itself."""
            return (entry.get("context_length"),
                    entry.get("architecture", {}).get("input_modalities")) == (
                CONTEXT[key], MODALITIES[key])

        def kept_answers():
            """What the router wrote under its state directory."""
            try:
                with open(os.path.join(state_dir, "models.json")) as handle:
                    return json.load(handle)
            except (OSError, ValueError):
                return {}

        # Nothing has asked for the list yet: the router hears the model in
        # residence by itself, and keeps the answer on disk.
        stored, deadline = {}, time.monotonic() + 8
        while time.monotonic() < deadline:
            stored = kept_answers()
            if stored.get(DEF, {}).get("fields", {}).get("id") == MODELS[DEF]:
                break
            time.sleep(0.2)
        check("a model in residence is heard from without a client asking",
              stored.get(DEF, {}).get("fields", {}).get("context_length") == CONTEXT[DEF],
              f"{sorted(stored)}")

        code, models, _, _ = get(R, "/v1/models")
        states = {m["id"]: m["x_gufo_pair"].get("state") for m in models.get("data", [])}
        check("models route", code == 200 and states.get(MODELS[DEF]) == "resident"
              and states.get(MODELS[OTH]) == "unloaded", f"{code} {states}")

        live, alias, away = entry_of(MODELS[DEF]), entry_of(ALIASES[DEF]), entry_of(MODELS[OTH])
        check("the model in residence carries what its server reports for it",
              described(live, DEF)
              and live.get("x_gufo_pair") == {"state": "resident", "port": PORT[DEF]}, f"{live}")
        check("an alias carries its model's fields",
              described(alias, DEF)
              and alias.get("x_gufo_pair") == {"alias_of": MODELS[DEF]}, f"{alias}")
        check("a model whose server was never heard from has no capability",
              "context_length" not in away and "architecture" not in away
              and away.get("x_gufo_pair") == {"state": "unloaded", "port": PORT[OTH]}, f"{away}")
        code, one, _, _ = get(R, f"/v1/models/{MODELS[DEF]}")
        check("GET /v1/models/{id} is the list's entry", code == 200 and one == live, str(code))
        code, one, _, _ = get(R, f"/v1/models/{ALIASES[DEF]}")
        check("GET /v1/models/{alias} likewise", code == 200 and one == alias, str(code))
        code, one, _, _ = get(R, f"/v1/models/{MODELS[DEF].upper()}")
        check("a name matches as a request's model would", code == 200 and one == live, str(code))
        code, one, _, _ = get(R, f"/v1/models/{MODELS[OTH]}")
        snap = status(R)
        check("the model that is away is retrieved without a swap",
              code == 200 and one == away and snap["resident"] == DEF and snap["history"] == [],
              f"{code} resident={snap['resident']}")
        code, raw, _, _ = get(R, "/v1/models/no-such-model")
        body = json.loads(raw)
        check("an unknown model is 404 model_not_found", code == 404
              and body.get("error", {}).get("code") == "model_not_found", f"{code} {str(body)[:80]}")

        code, body, _, secs = post(R, "/v1/chat/completions", chat(MODELS[DEF]))
        check("forward to the model in residence", code == 200 and MODELS[DEF] in
              content(body) and secs < 1.5, f"{code} in {secs:.2f}s")

        code, body, _, secs = post(R, "/v1/chat/completions", chat(MODELS[OTH]))
        check("a request for the other model swaps, then is served", code == 200
              and MODELS[OTH] in content(body) and secs >= 1.4,
              f"{code} in {secs:.2f}s")
        snap = status(R)
        check("state after the swap", snap["resident"] == OTH and snap["counts"]["held"] == 1
              and snap["history"][-1]["ok"], f"resident={snap['resident']} held={snap['counts']['held']}")

        came, went = entry_of(MODELS[OTH]), entry_of(MODELS[DEF])
        check("after a swap the model that came in is described by its server",
              described(came, OTH)
              and came.get("x_gufo_pair") == {"state": "resident", "port": PORT[OTH]}, f"{came}")
        kept = went.get("x_gufo_pair", {})
        check("and the one that went away keeps its last answer, dated",
              described(went, DEF) and set(kept) == {"state", "port", "reported_at"}
              and kept["state"] == "unloaded" and isinstance(kept["reported_at"], int), f"{went}")

        code, body, _, _ = post(R, "/v1/chat/completions", chat())
        check("a request without a model goes to the model in residence", code == 200
              and MODELS[OTH] in content(body), str(code))

        code, body, _, _ = post(R, "/v1/chat/completions", chat("no-such-model"))
        check("an unknown model name reaches the server (404)", code == 404
              and body.get("error", {}).get("code") == "model_not_found", f"{code} {str(body)[:80]}")

        code, text, done, secs = stream(R, chat(MODELS[OTH]))
        check("streaming is relayed", code == 200 and done and MODELS[OTH] in text,
              f"{code} done={done} in {secs:.2f}s")

        # A slow stream in flight, then a request for the other model: the
        # router drains the stream, swaps, and refuses the outgoing model.
        result = {}

        def attempt(name, call):
            try:
                result[name] = call()
            except Exception as error:  # noqa: BLE001
                result[name] = (0, f"{type(error).__name__}: {error}", {}, 0.0)

        def outgoing():
            time.sleep(0.2)
            attempt("outgoing", lambda: post(R, "/v1/chat/completions", chat(MODELS[OTH])))

        threads = [threading.Thread(target=attempt,
                                    args=("slow", lambda: stream(R, chat(MODELS[OTH], slow=True))))]
        threads[0].start()
        time.sleep(0.5)
        threads += [
            threading.Thread(target=attempt, args=("other", lambda: post(
                R, "/v1/chat/completions", chat(MODELS[DEF]), timeout=60))),
            threading.Thread(target=outgoing)]
        for thread in threads[1:]:
            thread.start()
        for thread in threads:
            thread.join(60)
        for name in ("slow", "other", "outgoing"):
            result.setdefault(name, (0, "the request did not finish", {}, 0.0))
        s_ok = result["slow"][0] == 200 and result["slow"][2] and MODELS[OTH] in str(result["slow"][1])
        check("a stream in flight finishes before the swap (drain)", s_ok,
              f"{result['slow'][0]} done={result['slow'][2]} in {result['slow'][3]:.1f}s")
        o_code, o_body, o_headers, o_secs = result["other"]
        check("the request that caused the swap waits and is served", o_code == 200
              and isinstance(o_body, dict) and MODELS[DEF] in
              content(o_body) and o_secs >= 2,
              f"{o_code} in {o_secs:.1f}s")
        g_code, g_body, g_headers, _ = result["outgoing"]
        check("a request for the model being put away gets 503 + Retry-After", g_code == 503
              and g_body.get("error", {}).get("code") == "model_swap_in_progress"
              and g_headers.get("Retry-After") == "7", f"{g_code} {str(g_body)[:90]}")

        code, _, _, _ = post(R, "/v1/chat/completions", chat(MODELS[OTH]), timeout=60)
        check("a request brings the other model back", code == 200
              and status(R)["resident"] == OTH, f"{code} resident={status(R)['resident']}")
        began = time.monotonic()
        check("the pair returns to the default after the idle time", wait_resident(R, DEF, 20),
              f"{time.monotonic() - began:.1f}s after the last request; reasons "
              f"{[h['reason'] for h in status(R)['history']]}")
        check("the return was for idle", status(R)["history"][-1]["reason"] == "idle")

        json.dump({"pid": json.load(open(control))["pid"], "fail": OTH}, open(control, "w"))
        code, body, _, secs = post(R, "/v1/chat/completions", chat(MODELS[OTH]))
        check("a failed swap answers 503 and leaves the default in residence", code == 503
              and body.get("error", {}).get("code") == "model_swap_failed"
              and status(R)["resident"] == DEF, f"{code} in {secs:.1f}s resident={status(R)['resident']}")
        json.dump({"pid": json.load(open(control))["pid"], "fail": None}, open(control, "w"))

        code, body, _, _ = post(R, "/v1/chat/completions", chat(ALIAS_OTH))
        check("an alias selects its model", code == 200
              and MODELS[OTH] in content(body), str(code))

        interim, head, answer = chunked_continue(R, MODELS[OTH])
        check("chunked upload with 100-continue", "100 Continue" in interim and " 200 " in head
              and MODELS[OTH] in answer, f"{interim} then {head}")

        big = chat(MODELS[OTH], pad="x" * (2 << 20))
        code, body, _, _ = post(R, "/v1/chat/completions", big)
        check("a 2 MiB request body", code == 200, str(code))

        conn = http.client.HTTPConnection("127.0.0.1", R, timeout=10)
        conn.request("GET", "/v1/realtime", headers={"Upgrade": "websocket",
                                                     "Connection": "Upgrade"})
        resp = conn.getresponse()
        check("a WebSocket upgrade is refused with 501", resp.status == 501, f"{resp.status}")
        resp.read(); conn.close()

        conn = http.client.HTTPConnection("127.0.0.1", R, timeout=10)
        conn.request("HEAD", "/ready")
        resp = conn.getresponse()
        check("HEAD passes through", resp.status == 200, str(resp.status))
        resp.read(); conn.close()
        code, body, _, _ = get(R, "/ready")
        check("GET /ready is the resident model's", code == 200 and body.get("model") == MODELS[OTH],
              str(body))

        # A swap made outside the router, as by hand or by a window script,
        # without the command's notice: the router's idea is stale.
        env = router_env()
        env["FAKE_NO_NOTIFY"] = "1"
        subprocess.run([sys.executable, os.path.abspath(__file__), "--swap", DEF],
                       env=env, check=False)
        stale = status(R)["resident"] == OTH
        code, body, _, _ = get(R, "/ready")
        check("a swap outside the router: /ready succeeds on the first request",
              stale and code == 200 and body.get("model") == MODELS[DEF],
              f"router held {OTH + ' (stale)' if stale else 'something else'}; {code} {body}")
        code, body, _, secs = post(R, "/v1/chat/completions", chat(MODELS[OTH]), timeout=60)
        check("a request for the other model still swaps", code == 200
              and MODELS[OTH] in content(body), f"{code} in {secs:.1f}s")
        subprocess.run([sys.executable, os.path.abspath(__file__), "--swap", DEF],
                       env=router_env(), check=False)
        check("the swap command's notice: the router knows at once, no request",
              status(R)["resident"] == DEF, f"resident={status(R)['resident']}")
        conn = http.client.HTTPConnection("127.0.0.1", R, timeout=10)
        conn.request("POST", "/pair/rediscover")
        resp = conn.getresponse()
        data = json.loads(resp.read() or b"{}")
        check("POST /pair/rediscover answers from this host", resp.status == 200
              and data.get("resident") == DEF, f"{resp.status} {data}")
        conn.request("GET", "/pair/rediscover")
        resp = conn.getresponse()
        resp.read()
        check("only POST looks again", resp.status == 404, str(resp.status))
        conn.close()

        # Max residency: with the idle time far off, four seconds of residence
        # end at the first moment nothing is in flight.
        router.terminate(); router.wait(timeout=10)
        swap_now(DEF)
        router = start([sys.executable, ROUTER], router_env(IDLE_S=600, MAX_RESIDENCY_S=4), "router")
        time.sleep(1.0)
        kept = entry_of(MODELS[OTH])
        check("a restart of the router keeps the answer for the model that is away",
              described(kept, OTH) and kept.get("x_gufo_pair", {}).get("state") == "unloaded"
              and isinstance(kept.get("x_gufo_pair", {}).get("reported_at"), int), f"{kept}")
        stored = kept_answers()
        check("the answers are kept in models.json", sorted(stored) == sorted(MODELS) and all(
            stored[key]["fields"].get("id") == MODELS[key] for key in stored), f"{sorted(stored)}")
        code, _, _, _ = post(R, "/v1/chat/completions", chat(MODELS[OTH]))
        stop = time.monotonic() + 7
        served = 0
        while time.monotonic() < stop:
            code, _, _, _ = post(R, "/v1/chat/completions", chat(MODELS[OTH]), timeout=60)
            served += code == 200
            time.sleep(0.5)
        check("max residency returns the pair to the default", wait_resident(R, DEF, 20)
              and any(h["reason"] == "max residency" for h in status(R)["history"]),
              f"{served} requests served; reasons {[h['reason'] for h in status(R)['history']]}")
        router.terminate(); router.wait(timeout=10)
    finally:
        if args.keep:
            print(f"router and fakes left running; log {log.name}")
        else:
            stop_all()
            shutil.rmtree(state_dir, ignore_errors=True)
        log.close()
        if failed and not args.keep:
            print(f"router log kept: {log.name}")
        else:
            os.remove(log.name)
        try:
            os.remove(control)
        except OSError:
            pass
    print(f"pair-router self-test: {'PASS' if not failed else 'FAIL'} ({failed} failed)")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())

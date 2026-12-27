#!/usr/bin/env python3
"""pair-router: one URL for the two models the TP=2 pair can hold.

The pair serves one model at a time (Qwen on gufo-prod, DeepSeek on
gufo-ds41), so both cannot be resident together. The router listens on one
port and sends each request by its `model` name:

- the model in residence is forwarded at once;
- a request for the other model waits while the pair swaps (about two
  minutes), then goes through. Requests that arrive during the swap for the
  model being put away, or that wait longer than --hold, get 503 with
  Retry-After instead of being cut;
- a request without a model, or with an unknown one, goes to the model in
  residence (the server answers an unknown name with 404). An alias
  (PAIR_ROUTER_*_ALIASES) selects its model and is sent on under the model's
  own name.

The swap itself is the command in PAIR_ROUTER_SWAP_CMD (a path, or a command
with arguments), run with the target's name: scripts/pair-residency.sh
qwen|ds41. It stops the other unit, starts the target's, waits for a
verified /ready and, when the target never comes up, restores the default. Before a swap the router lets the
requests in flight on the outgoing model finish (up to --drain). A
housekeeping thread returns the pair to the default model after --idle
without a request, and at --max-residency once nothing is in flight. Nothing
here starts a model on its own: a unit that fails is left to its guardian and
to the swap command's fallback.

Routes the router answers itself: GET /v1/models (both models, with the one
in residence marked, each with the fields its own server reports for it,
context_length and architecture among them: asked of the model in residence
and, for the model that is away, from its last answer, with
x_gufo_pair.reported_at as when; a model whose server was never heard from
has none. An alias carries its model's fields), GET /v1/models/{id} (one of
them by name or alias, without loading it), GET /pair/status (its state) and,
from this host only, POST /pair/rediscover (look again at what answers /ready;
the swap command calls it when it ends, so a swap made outside the router does
not leave it with a stale idea). A request that named no model is sent once
more, without a failure, when the model it was sent to does not answer and
another one is in residence. WebSocket upgrades are refused with 501; the
model's own port serves them.

Usage: pair-router.py [--port N] [--check]
  Environment, with defaults:
  PAIR_ROUTER_PORT=15010            listen port (PAIR_ROUTER_BIND=0.0.0.0)
  PAIR_ROUTER_SWAP_CMD=.../pair-residency.sh
  PAIR_ROUTER_QWEN_MODEL=Qwen3.8-Flash-Next     PAIR_ROUTER_QWEN_PORT=15003
  PAIR_ROUTER_DS41_MODEL=DeepSeek-V4.1-Flash-1214  PAIR_ROUTER_DS41_PORT=15005
  PAIR_ROUTER_QWEN_ALIASES=qwen    PAIR_ROUTER_DS41_ALIASES=ds41,deepseek
  PAIR_ROUTER_DEFAULT=qwen
  PAIR_ROUTER_IDLE_S=900           PAIR_ROUTER_MAX_RESIDENCY_S=3600 (0: off)
  PAIR_ROUTER_DRAIN_S=120          PAIR_ROUTER_HOLD_S=600
  PAIR_ROUTER_SWAP_TIMEOUT_S=900   PAIR_ROUTER_RETRY_AFTER_S=120
  PAIR_ROUTER_CLIENT_TIMEOUT_S=900 PAIR_ROUTER_UPSTREAM_TIMEOUT_S=900
  PAIR_ROUTER_MAX_BODY_BYTES=134217728
  PAIR_ROUTER_STATE_DIR=/var/lib/pair-router   keeps the models' answers
                                     (models.json) across restarts
  PAIR_ROUTER_DESCRIBE_TIMEOUT_S=2   PAIR_ROUTER_DESCRIBE_EVERY_S=60
Python standard library only.
"""
import argparse
import http.client
import json
import logging
import os
import shlex
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = logging.getLogger("pair-router")
HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
              "te", "trailers", "transfer-encoding", "upgrade", "proxy-connection"}


class BodyTooLarge(Exception):
    pass


class Target:
    def __init__(self, key, model, port, aliases):
        self.key = key
        self.model = model
        self.port = int(port)
        self.aliases = [a.strip() for a in aliases if a.strip()]
        self.names = {model.lower(), *(a.lower() for a in self.aliases)}

    def matches(self, name):
        return str(name).lower() in self.names


class Config:
    def __init__(self, env=None, port=None):
        env = os.environ if env is None else env

        def text(name, default):
            value = env.get(name, "")
            return value if value else default

        def number(name, default):
            try:
                return float(env.get(name, default))
            except ValueError:
                return float(default)

        self.port = int(port or number("PAIR_ROUTER_PORT", 15010))
        self.bind = text("PAIR_ROUTER_BIND", "0.0.0.0")
        self.swap_cmd = text("PAIR_ROUTER_SWAP_CMD",
                             "/root/strix-dual-exp/scripts/pair-residency.sh")
        self.targets = {
            "qwen": Target("qwen", text("PAIR_ROUTER_QWEN_MODEL", "Qwen3.8-Flash-Next"),
                           number("PAIR_ROUTER_QWEN_PORT", 15003),
                           text("PAIR_ROUTER_QWEN_ALIASES", "qwen").split(",")),
            "ds41": Target("ds41", text("PAIR_ROUTER_DS41_MODEL", "DeepSeek-V4.1-Flash-1214"),
                           number("PAIR_ROUTER_DS41_PORT", 15005),
                           text("PAIR_ROUTER_DS41_ALIASES", "ds41,deepseek").split(",")),
        }
        self.default = text("PAIR_ROUTER_DEFAULT", "qwen")
        if self.default not in self.targets:
            raise SystemExit(f"PAIR_ROUTER_DEFAULT must be one of {sorted(self.targets)}")
        self.idle_s = number("PAIR_ROUTER_IDLE_S", 900)
        self.max_residency_s = number("PAIR_ROUTER_MAX_RESIDENCY_S", 3600)
        self.drain_s = number("PAIR_ROUTER_DRAIN_S", 120)
        self.hold_s = number("PAIR_ROUTER_HOLD_S", 600)
        self.swap_timeout_s = number("PAIR_ROUTER_SWAP_TIMEOUT_S", 900)
        self.retry_after_s = int(number("PAIR_ROUTER_RETRY_AFTER_S", 120))
        self.client_timeout_s = number("PAIR_ROUTER_CLIENT_TIMEOUT_S", 900)
        self.upstream_timeout_s = number("PAIR_ROUTER_UPSTREAM_TIMEOUT_S", 900)
        self.max_body_bytes = int(number("PAIR_ROUTER_MAX_BODY_BYTES", 134217728))
        self.state_dir = text("PAIR_ROUTER_STATE_DIR", "/var/lib/pair-router")
        self.describe_timeout_s = number("PAIR_ROUTER_DESCRIBE_TIMEOUT_S", 2)
        self.describe_every_s = number("PAIR_ROUTER_DESCRIBE_EVERY_S", 60)
        self.poll_s = number("PAIR_ROUTER_POLL_S", 2)
        self.grace_s = 2.0     # after a swap: too short for the next swap away

    def policy(self):
        return {"default": self.default, "idle_s": self.idle_s,
                "max_residency_s": self.max_residency_s, "drain_s": self.drain_s,
                "hold_s": self.hold_s, "swap_timeout_s": self.swap_timeout_s,
                "retry_after_s": self.retry_after_s, "swap_cmd": self.swap_cmd}


class Residency:
    """Which model the pair holds, the swaps, and who is using it."""

    def __init__(self, cfg):
        self.cfg = cfg
        self.cond = threading.Condition()
        self.swap_lock = threading.Lock()
        self.swap_owner = None      # the model a running swap brings up
        self.swap_from = None       # the model it puts away
        self.resident = None
        self.in_flight = {key: 0 for key in cfg.targets}
        self.last_seen = {key: 0.0 for key in cfg.targets}
        self.became = {key: 0.0 for key in cfg.targets}
        self.grace_until = {key: 0.0 for key in cfg.targets}
        self.history = deque(maxlen=40)
        self.counts = {"served": 0, "held": 0, "refused": 0, "swaps": 0, "failed": 0}
        self.started = time.time()

    # ---- what answers
    def probe(self, key):
        """True when the target's port answers /ready with its model name."""
        target = self.cfg.targets[key]
        try:
            conn = http.client.HTTPConnection("127.0.0.1", target.port, timeout=3)
            conn.request("GET", "/ready")
            response = conn.getresponse()
            body = response.read(65536)
            conn.close()
            return response.status == 200 and json.loads(body).get("model") == target.model
        except (OSError, ValueError, http.client.HTTPException):
            return False

    def discover(self):
        """Set the resident model from what answers /ready now."""
        ready = [key for key in self.cfg.targets if self.probe(key)]
        with self.cond:
            before = self.resident
            if len(ready) == 1:
                self.resident = ready[0]
            elif ready:
                LOG.error("both models answer /ready: %s", ready)
                self.resident = before if before in ready else self.cfg.default
            else:
                self.resident = None
            if self.resident is not None:
                now = time.monotonic()
                self.last_seen[self.resident] = now
                if self.resident != before:
                    self.became[self.resident] = now
            if before != self.resident:
                LOG.info("the pair holds %s", self.resident or "no ready model")
            self.cond.notify_all()

    # ---- the swap command
    def run_swap(self, key):
        started = time.monotonic()
        try:
            done = subprocess.run([*shlex.split(self.cfg.swap_cmd), key],
                                  capture_output=True, text=True,
                                  timeout=self.cfg.swap_timeout_s)
            status, output = done.returncode, done.stdout + done.stderr
        except subprocess.TimeoutExpired:
            status, output = 124, "the swap command timed out"
        except OSError as error:
            status, output = 125, f"{type(error).__name__}: {error}"
        tail = " | ".join(line.strip() for line in output.splitlines()[-6:] if line.strip())
        return status, tail, time.monotonic() - started

    def busy(self, key):
        """Requests in flight, or the moment after a swap that they get."""
        now = time.monotonic()
        return self.in_flight[key] > 0 or self.grace_until[key] > now

    def idle_reason(self):
        """Why the model in residence should give way now, or None."""
        now = time.monotonic()
        key = self.resident
        if self.swap_owner is not None or key is None or key == self.cfg.default \
                or self.busy(key):
            return None
        idle, capped = now - self.last_seen[key], False
        if self.cfg.max_residency_s > 0:
            capped = now - self.became[key] >= self.cfg.max_residency_s
        if capped and idle < self.cfg.idle_s:
            return "max residency"
        return "idle" if idle >= self.cfg.idle_s else None

    def swap_to(self, key, reason, deadline=None, when_idle=False):
        """Bring `key` up through the swap command. True when it answers.

        when_idle: re-check once this call holds the swap (the housekeeping
        thread decides before it has the swap).
        """
        cfg = self.cfg
        if deadline is None:
            self.swap_lock.acquire()
        elif not self.swap_lock.acquire(timeout=max(0.0, deadline - time.monotonic())):
            return False
        try:
            with self.cond:
                if self.resident == key:
                    return True
                if when_idle and self.idle_reason() is None:
                    return True
                outgoing = self.swap_from = self.resident
                self.swap_owner = key
                self.cond.notify_all()
            pending = self.in_flight[outgoing] if outgoing else 0
            LOG.info("swap -> %s (%s); %s gives way, %d request(s) in flight, "
                     "up to %ds to finish", key, reason, outgoing or "nothing",
                     pending, int(cfg.drain_s))
            try:
                with self.cond:
                    limit = time.monotonic() + cfg.drain_s
                    while outgoing is not None and self.busy(outgoing):
                        remaining = limit - time.monotonic()
                        if remaining <= 0:
                            break
                        self.cond.wait(min(1.0, remaining))
                    left = self.in_flight[outgoing] if outgoing else 0
                if left:
                    LOG.warning("swap -> %s: %d request(s) still in flight on %s "
                                "after %ds; they will be cut", key, left, outgoing,
                                int(cfg.drain_s))
                status, tail, seconds = self.run_swap(key)
                ready = self.probe(key)
                ok = status == 0 and ready
                with self.cond:
                    self.counts["swaps" if ok else "failed"] += 1
                    if ok:
                        self.resident = key
                        self.last_seen[key] = self.became[key] = time.monotonic()
                        self.grace_until[key] = time.monotonic() + cfg.grace_s
                    self.history.append({"to": key, "from": outgoing, "reason": reason,
                                         "ok": ok, "status": status,
                                         "seconds": round(seconds), "at": time.time()})
                if ok:
                    LOG.info("swap -> %s ready in %.0fs", key, seconds)
                else:
                    LOG.error("swap -> %s FAILED (status %s, %.0fs): %s", key, status,
                              seconds, tail)
                    self.recover(key)
                return ok
            finally:
                with self.cond:
                    self.swap_owner = None
                    self.swap_from = None
                    self.cond.notify_all()
        finally:
            self.swap_lock.release()

    def recover(self, wanted):
        """After a failed swap: find what the pair holds; bring up the default
        if nothing does."""
        self.discover()
        if self.resident is not None:
            return
        LOG.error("nothing is in residence after the swap to %s; restoring %s",
                  wanted, self.cfg.default)
        status, tail, seconds = self.run_swap(self.cfg.default)
        self.discover()
        with self.cond:
            self.counts["swaps" if self.resident else "failed"] += 1
            self.history.append({"to": self.cfg.default, "from": None,
                                 "reason": f"recovery after {wanted}", "ok": self.resident is not None,
                                 "status": status, "seconds": round(seconds), "at": time.time()})
        if self.resident is None:
            LOG.critical("no model is in residence and restoring %s failed (status %s): %s",
                         self.cfg.default, status, tail)

    # ---- requests
    def current(self):
        with self.cond:
            return self.resident

    def acquire(self, key):
        """Reserve `key` for one request: (True, None) or (False, retry_after)."""
        cfg = self.cfg
        deadline = time.monotonic() + cfg.hold_s
        started = time.monotonic()
        while True:
            with self.cond:
                if self.swap_owner is None and self.resident == key:
                    if time.monotonic() - started > 0.5:
                        self.counts["held"] += 1
                    self.in_flight[key] += 1
                    self.last_seen[key] = time.monotonic()
                    self.counts["served"] += 1
                    return True, None
                if self.swap_owner is not None:
                    if self.swap_from == key:
                        self.counts["refused"] += 1
                        return False, "put-away"
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        self.counts["refused"] += 1
                        return False, "timeout"
                    self.cond.wait(min(remaining, 1.0))
                    continue
                if time.monotonic() >= deadline:
                    self.counts["refused"] += 1
                    return False, "timeout"
            # Nothing is swapping and `key` is not in residence: bring it up.
            if not self.swap_to(key, "request", deadline):
                with self.cond:
                    self.counts["refused"] += 1
                return False, "failed"

    def release(self, key):
        with self.cond:
            self.in_flight[key] -= 1
            self.cond.notify_all()

    def upstream_lost(self, key):
        """The resident model's port did not answer: see what the pair holds."""
        LOG.warning("%s did not answer; checking what the pair holds", key)
        self.discover()

    def housekeeping(self):
        while True:
            time.sleep(self.cfg.poll_s)
            with self.cond:
                reason = self.idle_reason()
            if reason is not None:
                self.swap_to(self.cfg.default, reason, when_idle=True)

    def snapshot(self):
        with self.cond:
            now = time.monotonic()
            return {
                "resident": self.resident,
                "resident_model": self.cfg.targets[self.resident].model
                if self.resident else None,
                "swapping_to": self.swap_owner, "swapping_from": self.swap_from,
                "in_flight": dict(self.in_flight),
                "idle_for_s": {key: round(now - seen) if seen else None
                               for key, seen in self.last_seen.items()},
                "resident_for_s": {key: round(now - since) if since else None
                                   for key, since in self.became.items()},
                "counts": dict(self.counts), "history": list(self.history),
                "policy": self.cfg.policy(), "since": self.started,
            }


class Catalog:
    """What each model's own server reports for itself in /v1/models.

    A server describes only the model it holds, so the model in residence is
    asked for its entry, and the answer is kept for while it is away: here,
    and in models.json under PAIR_ROUTER_STATE_DIR when that can be written,
    so a restart of the router does not empty the entry of the model that is
    not in residence. Nothing is filled in by hand: a model whose server was
    never heard from lists its name only.
    """

    def __init__(self, cfg):
        self.cfg = cfg
        self.path = os.path.join(cfg.state_dir, "models.json")
        self.lock = threading.Lock()
        self.seen = {}       # key -> {"fields": its server's entry, "at": when}
        self.saved = {}      # key -> the `at` last written out
        self.warned = False

    def load(self):
        """Take the answers an earlier run of this router kept."""
        try:
            with open(self.path) as handle:
                kept = json.load(handle)
        except FileNotFoundError:
            return
        except (OSError, ValueError) as error:
            LOG.warning("%s cannot be read (%s); starting without it", self.path, error)
            return
        for key, record in kept.items() if isinstance(kept, dict) else ():
            fields = record.get("fields") if isinstance(record, dict) else None
            if key in self.cfg.targets and isinstance(fields, dict) \
                    and fields.get("id") == self.cfg.targets[key].model \
                    and isinstance(record.get("at"), int):
                self.seen[key] = {"fields": fields, "at": record["at"]}
                self.saved[key] = record["at"]

    def save(self):
        """Keep the answers for a restart of this router. A directory that
        cannot be written costs that, not the route."""
        try:
            os.makedirs(self.cfg.state_dir, exist_ok=True)
            with self.lock:
                kept = json.dumps(self.seen)
            fd, temporary = tempfile.mkstemp(dir=self.cfg.state_dir, prefix=".models-")
            try:
                with os.fdopen(fd, "w") as out:
                    out.write(kept)
                os.replace(temporary, self.path)
            finally:
                if os.path.exists(temporary):    # left by a failed write or move
                    os.unlink(temporary)
        except OSError as error:
            if not self.warned:
                LOG.warning("the models' answers cannot be kept in %s: %s", self.path, error)
                self.warned = True

    def ask(self, target):
        """The entry target's server lists for target.model, or None."""
        try:
            conn = http.client.HTTPConnection("127.0.0.1", target.port,
                                              timeout=self.cfg.describe_timeout_s)
            conn.request("GET", "/v1/models")
            response = conn.getresponse()
            body = response.read(1 << 20)
            conn.close()
            if response.status != 200:
                return None
            document = json.loads(body)
            entries = document.get("data") if isinstance(document, dict) else None
            return next((entry for entry in entries or []
                          if isinstance(entry, dict) and entry.get("id") == target.model),
                         None)
        except (OSError, ValueError, http.client.HTTPException):
            return None

    def describe(self, key, target, ask):
        """(fields, at, fresh): what target's server reports for itself, and
        when; fresh when it answered now. Asked when `ask`; without an answer,
        from the last one. (None, None, False) when it was never heard from.
        Asking reads the model's list: it neither uses nor swaps the model."""
        answer = self.ask(target) if ask else None
        with self.lock:
            if answer is not None:
                at = int(time.time())
                before = self.seen.get(key)
                changed = before is None or before["fields"] != answer
                self.seen[key] = {"fields": answer, "at": at}
                # Written out when the answer is new, and again once a minute
                # behind it, so that the kept time stays close to the truth.
                write = changed or at - self.saved.get(key, at) >= 60
                if write:
                    self.saved[key] = at
            else:
                write = changed = False
            record = self.seen.get(key)
        if changed:
            LOG.info("%s reports for itself: %s", target.model,
                     json.dumps(answer, sort_keys=True))
        if write:
            self.save()
        if answer is not None:
            return answer, at, True
        return (record["fields"], record["at"], False) if record else (None, None, False)

    def refresh(self, state):
        """Ask the model in residence for its entry now and then, so that a
        model is heard from without a client asking and its kept answer does
        not age."""
        while True:
            time.sleep(self.cfg.poll_s)
            with state.cond:
                resident, loading = state.resident, state.swap_owner
            with self.lock:
                heard = self.seen.get(resident, {}).get("at") if resident else None
            if resident is not None and loading is None \
                    and (heard is None or time.time() - heard >= self.cfg.describe_every_s):
                self.describe(resident, self.cfg.targets[resident], ask=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "pair-router/1.0"
    sys_version = ""

    def setup(self):
        super().setup()
        self.connection.settimeout(self.server.cfg.client_timeout_s)

    def log_message(self, fmt, *args):
        LOG.debug("%s %s", self.address_string(), fmt % args)

    def do_GET(self):
        self.process()

    do_POST = do_PUT = do_PATCH = do_DELETE = do_OPTIONS = do_HEAD = do_GET

    def _read_exact(self, size):
        data = bytearray()
        while len(data) < size:
            chunk = self.rfile.read(size - len(data))
            if not chunk:
                raise ConnectionError("client closed mid-body")
            data += chunk
        return bytes(data)

    def read_body(self):
        """The whole request body (its model field decides the route)."""
        limit = self.server.cfg.max_body_bytes
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            data = bytearray()
            while True:
                line = self.rfile.readline(65536)
                size = int(line.split(b";")[0].strip() or b"0", 16)
                if size == 0:
                    while self.rfile.readline(65536) not in (b"\r\n", b"\n", b""):
                        pass
                    return bytes(data)
                if len(data) + size > limit:
                    raise BodyTooLarge()
                data += self._read_exact(size)
                self.rfile.readline(65536)
        size = int(self.headers.get("Content-Length") or 0)
        if size > limit:
            raise BodyTooLarge()
        return self._read_exact(size) if size else b""

    def send_json(self, status, document, retry_after=None):
        data = json.dumps(document).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        if retry_after is not None:
            self.send_header("Retry-After", str(retry_after))
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()
        self.wfile.write(data)

    def refuse(self, status, code, message, retry_after=None):
        document = {"error": {"message": message, "type": "server_error" if status >= 500
                              else "invalid_request_error", "code": code}}
        if retry_after is not None:
            document["error"]["retry_after_s"] = retry_after
        self.send_json(status, document, retry_after)

    def target_for(self, body):
        """(key, body): the model a request names, and the body the server
        gets. An alias is replaced by the model's own name; a request without
        a model, with an unknown one, or not JSON names nothing."""
        if not body or body[:1] != b"{":
            return None, body
        try:
            document = json.loads(body)
        except ValueError:
            return None, body
        name = document.get("model") if isinstance(document, dict) else None
        if not isinstance(name, str) or not name:
            return None, body
        for key, target in self.server.cfg.targets.items():
            if target.matches(name):
                if name != target.model:
                    document["model"] = target.model
                    body = json.dumps(document).encode()
                return key, body
        return None, body

    def model_entries(self):
        """The models the pair can hold and their aliases: each with its own
        server's fields (Catalog) and x_gufo_pair. The model in residence is
        asked now unless a swap is on; the other comes from its last answer."""
        state, cfg, catalog = self.server.state, self.server.cfg, self.server.catalog
        with state.cond:
            resident, loading = state.resident, state.swap_owner
        data = []
        for key, target in cfg.targets.items():
            fields, at, fresh = catalog.describe(key, target,
                                                 ask=key == resident and loading is None)
            fields = {name: value for name, value in (fields or {}).items()
                      if name != "x_gufo_pair"}
            where = "resident" if key == resident else "loading" if key == loading else "unloaded"
            reported = {} if fresh or not fields else {"reported_at": at}
            data.append({"id": target.model, "object": "model", "created": int(time.time()),
                         "owned_by": "gufo", **fields,
                         "x_gufo_pair": {"state": where, "port": target.port, **reported}})
            for alias in target.aliases:
                if alias != target.model:
                    data.append({"id": alias, "object": "model", "created": int(time.time()),
                                 "owned_by": "gufo",
                                 **{name: value for name, value in fields.items() if name != "id"},
                                 "x_gufo_pair": {"alias_of": target.model, **reported}})
        return data

    def send_models(self):
        self.send_json(200, {"object": "list", "data": self.model_entries()})

    def send_model(self, name):
        """GET /v1/models/{id}: one entry of the list, by name or alias, as
        OpenAI's retrieve-model route. The list is built the same way, so the
        two agree; nothing is loaded for it."""
        name = urllib.parse.unquote(name)
        data = self.model_entries()
        found = next((entry for entry in data if entry["id"] == name), None) \
            or next((entry for entry in data if entry["id"].lower() == name.lower()), None)
        if found is None:
            return self.send_json(404, {"error": {
                "message": f"The model '{name}' does not exist", "type": "invalid_request_error",
                "param": "model", "code": "model_not_found"}})
        self.send_json(200, found)

    def process(self):
        cfg, state = self.server.cfg, self.server.state
        if self.headers.get("Upgrade") or \
                "upgrade" in (self.headers.get("Connection") or "").lower():
            return self.refuse(501, "no_websocket",
                               "this router does not relay WebSocket upgrades; "
                               "use the model's own port")
        try:
            body = self.read_body()
        except BodyTooLarge:
            return self.refuse(413, "request_too_large",
                               f"request body over {cfg.max_body_bytes} bytes")
        except (ConnectionError, socket.timeout, ValueError):
            self.close_connection = True
            return
        route = self.path.split("?", 1)[0]
        if self.command == "GET" and route == "/v1/models":
            return self.send_models()
        if self.command == "GET" and route.startswith("/v1/models/"):
            return self.send_model(route[len("/v1/models/"):])
        if self.command == "GET" and route == "/pair/status":
            return self.send_json(200, state.snapshot())
        if self.command == "POST" and route == "/pair/rediscover":
            if self.client_address[0] not in ("127.0.0.1", "::1"):
                return self.refuse(403, "loopback_only",
                                   "this route is for the swap command on this host")
            state.discover()
            return self.send_json(200, {"resident": state.current()})
        key, body = self.target_for(body)
        named = key is not None
        if not named:
            key = state.current() or cfg.default
        ok, why = state.acquire(key)
        if not ok:
            if why == "put-away":
                return self.refuse(503, "model_swap_in_progress",
                                   f"{cfg.targets[key].model} is being put away for a swap; "
                                   f"retry in about {cfg.retry_after_s}s", cfg.retry_after_s)
            if why == "failed":
                return self.refuse(503, "model_swap_failed",
                                   f"the pair could not switch to {cfg.targets[key].model}; "
                                   f"retry in about {cfg.retry_after_s}s", cfg.retry_after_s)
            return self.refuse(503, "model_swap_timeout",
                               f"the swap to {cfg.targets[key].model} did not finish "
                               f"within {int(cfg.hold_s)}s", cfg.retry_after_s)
        try:
            outcome = self.forward(key, body)
        finally:
            state.release(key)
        if outcome != "unavailable":
            return
        # The model did not answer and forward() looked again. A request
        # that named no model goes once more to whatever is in residence
        # now: the router's idea was stale (a swap made outside it).
        again = state.current() if not named else None
        if again is not None and again != key:
            ok, _ = state.acquire(again)
            if ok:
                try:
                    outcome = self.forward(again, body)
                finally:
                    state.release(again)
                if outcome != "unavailable":
                    return
        self.refuse(503, "upstream_unavailable",
                    f"{cfg.targets[key].model} is not answering (loading or restarting)", 5)

    def forward(self, key, body):
        """Relay the request and answer the client, or answer nothing and
        return "unavailable" when the model's port did not answer."""
        cfg, state, target = self.server.cfg, self.server.state, self.server.cfg.targets[key]
        headers = [(name, value) for name, value in self.headers.items()
                   if name.lower() not in HOP_BY_HOP
                   and name.lower() not in ("host", "content-length", "expect")]
        conn = http.client.HTTPConnection("127.0.0.1", target.port,
                                          timeout=cfg.upstream_timeout_s)
        try:
            conn.putrequest(self.command, self.path, skip_accept_encoding=True)
            for name, value in headers:
                conn.putheader(name, value)
            conn.putheader("Content-Length", str(len(body)))
            conn.putheader("Connection", "close")
            conn.endheaders(body or None)
            response = conn.getresponse()
        except (OSError, http.client.HTTPException):
            conn.close()
            state.upstream_lost(key)
            return "unavailable"
        try:
            had_length = response.length is not None
            self.send_response(response.status, response.reason)
            for name, value in response.getheaders():
                lower = name.lower()
                if lower in HOP_BY_HOP or (lower == "content-length" and not had_length):
                    continue
                self.send_header(name, value)
            self.send_header("Connection", "close")
            self.close_connection = True
            self.end_headers()
            if self.command == "HEAD" or response.status in (204, 304) \
                    or 100 <= response.status < 200:
                return
            while True:
                chunk = response.read1(65536)
                if not chunk:
                    break
                self.wfile.write(chunk)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass    # the client left
        except (OSError, http.client.HTTPException) as error:
            LOG.warning("relay from %s stopped: %s", target.model, error)
        finally:
            conn.close()


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, cfg, state, catalog):
        self.cfg = cfg
        self.state = state
        self.catalog = catalog
        super().__init__(address, Handler)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, help="listen port (PAIR_ROUTER_PORT)")
    parser.add_argument("--check", action="store_true",
                        help="print the configuration and what answers /ready, then exit")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, stream=sys.stderr,
                        format="%(asctime)s %(levelname)s %(message)s", datefmt="%F %T")
    cfg = Config(port=args.port)
    state = Residency(cfg)
    catalog = Catalog(cfg)
    catalog.load()
    if args.check:
        print(json.dumps({"port": cfg.port, "bind": cfg.bind,
                          "targets": {key: {"model": t.model, "port": t.port,
                                            "aliases": t.aliases, "ready": state.probe(key),
                                            "reported_at": catalog.seen.get(key, {}).get("at")}
                                      for key, t in cfg.targets.items()},
                          "policy": cfg.policy()}, indent=1))
        return 0
    state.discover()
    threading.Thread(target=state.housekeeping, daemon=True).start()
    threading.Thread(target=catalog.refresh, args=(state,), daemon=True).start()
    server = Server((cfg.bind, cfg.port), cfg, state, catalog)

    def stop(*_):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    LOG.info("pair-router listening on %s:%s; the pair holds %s; swap command %s",
             cfg.bind, cfg.port, state.resident or "no ready model", cfg.swap_cmd)
    try:
        server.serve_forever()
    finally:
        server.server_close()
        LOG.info("pair-router stopped; the pair holds %s", state.resident)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

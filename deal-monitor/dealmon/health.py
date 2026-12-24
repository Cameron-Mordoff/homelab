"""Health state + a tiny HTTP endpoint for Uptime Kuma.

GET /health  -> 200 {"status":"ok",...}       last successful poll within interval + grace
             -> 503 {"status":"stale"|"blocked"|"error"|"starting",...} otherwise
GET /metrics -> same JSON, always 200 (for dashboards / curl)

Uptime Kuma: an HTTP(s) monitor on http://<unraid>:<port>/health, or an "HTTP(s) - Json
Query" monitor on $.status == "ok". Optionally the app also pings a Kuma *Push* monitor
(UPTIME_KUMA_PUSH_URL) after every successful poll.
"""

from __future__ import annotations

import json
import logging
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import requests

log = logging.getLogger(__name__)


class Health:
    def __init__(self, interval_s: float, grace_s: float):
        self.interval_s = interval_s
        self.grace_s = grace_s
        self.started = time.time()
        self.last_success: float | None = None
        self.last_error: str | None = None
        self.last_error_at: float | None = None
        self.blocked_until: float | None = None
        self.consecutive_failures = 0
        self.last_counts: dict = {}
        self._lock = threading.Lock()

    def success(self, counts: dict) -> None:
        with self._lock:
            self.last_success = time.time()
            self.consecutive_failures = 0
            self.blocked_until = None
            self.last_counts = counts

    def failure(self, err: str, blocked_until: float | None = None) -> None:
        with self._lock:
            self.consecutive_failures += 1
            self.last_error = err
            self.last_error_at = time.time()
            self.blocked_until = blocked_until

    def snapshot(self) -> tuple[bool, dict]:
        with self._lock:
            now = time.time()
            limit = self.interval_s + self.grace_s
            if self.last_success is None:
                ok = now - self.started < limit and self.consecutive_failures == 0
                status = "starting" if ok else ("blocked" if self.blocked_until else "error")
            else:
                ok = now - self.last_success < limit
                status = "ok" if ok else ("blocked" if self.blocked_until else "stale")
            body = {
                "status": status,
                "last_success_age_s": None if self.last_success is None else round(now - self.last_success),
                "consecutive_failures": self.consecutive_failures,
                "last_error": self.last_error,
                "blocked_until": self.blocked_until and time.strftime(
                    "%Y-%m-%dT%H:%M:%SZ", time.gmtime(self.blocked_until)),
                "last_poll": self.last_counts,
            }
            return ok, body


def serve(health: Health, port: int) -> ThreadingHTTPServer:
    class H(BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            ok, body = health.snapshot()
            if self.path.split("?")[0] == "/health":
                code = 200 if ok else 503
            elif self.path.split("?")[0] == "/metrics":
                code = 200
            else:
                self.send_error(404)
                return
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *a):  # keep Kuma's polling out of the logs
            pass

    srv = ThreadingHTTPServer(("0.0.0.0", port), H)
    threading.Thread(target=srv.serve_forever, daemon=True, name="health").start()
    log.info("health endpoint on :%d/health", port)
    return srv


def push(url: str | None, ok: bool, msg: str) -> None:
    """Ping an Uptime Kuma Push monitor. Failures here are logged, never fatal."""
    if not url:
        return
    try:
        requests.get(url, params={"status": "up" if ok else "down", "msg": msg[:200]}, timeout=10)
    except requests.RequestException as e:
        log.warning("Kuma push failed: %s", type(e).__name__)

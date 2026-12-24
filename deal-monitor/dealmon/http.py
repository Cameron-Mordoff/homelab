"""A deliberately polite HTTP client.

- honours robots.txt for every host it fetches from
- spaces requests out (min_request_interval_seconds, per host)
- identifies itself honestly (configurable User-Agent)
- treats 403 / 429 / bot-challenge pages as "you are not welcome right now": raises
  Blocked so the caller backs off for hours. It never retries around a block, rotates
  identities, or tries to solve challenges.
"""

from __future__ import annotations

import logging
import threading
import time
from urllib.parse import urlsplit
from urllib.robotparser import RobotFileParser

import requests

log = logging.getLogger(__name__)

_CHALLENGE_MARKERS = (
    "cf-chl-",                 # Cloudflare challenge
    "challenge-platform",
    "_incapsula_resource",     # Imperva
    "px-captcha",              # PerimeterX
    "<title>access denied",    # Akamai's generic block page
)


class FetchError(Exception):
    """Transient failure (network, 5xx, timeout). Retry with exponential backoff."""


class Blocked(FetchError):
    """The site refused us (403/429/challenge). Back off for a long time; don't retry sooner."""

    def __init__(self, msg: str, retry_after: float | None = None):
        super().__init__(msg)
        self.retry_after = retry_after


class Disallowed(Exception):
    """robots.txt disallows this URL. A config problem, not a transient one."""


class PoliteSession:
    def __init__(self, user_agent: str, min_interval: float, timeout: float):
        self.user_agent = user_agent
        self.min_interval = min_interval
        self.timeout = timeout
        self._s = requests.Session()
        self._s.headers.update({
            "User-Agent": user_agent,
            "Accept": "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.8",
        })
        self._last: dict[str, float] = {}
        self._robots: dict[str, tuple[RobotFileParser, float]] = {}
        self._lock = threading.Lock()

    # -- robots.txt ---------------------------------------------------------
    def _robots_for(self, url: str) -> RobotFileParser:
        parts = urlsplit(url)
        base = f"{parts.scheme}://{parts.netloc}"
        cached = self._robots.get(base)
        if cached and time.time() - cached[1] < 24 * 3600:
            return cached[0]
        rp = RobotFileParser()
        self._throttle(parts.netloc)
        try:
            r = self._s.get(base + "/robots.txt", timeout=self.timeout)
        except requests.RequestException as e:
            raise FetchError(f"robots.txt: {e}") from e
        if r.status_code in (401, 403):
            # Per RFC 9309 an inaccessible robots.txt means "assume disallowed".
            raise Blocked(f"robots.txt returned {r.status_code}")
        if r.status_code >= 500:
            raise FetchError(f"robots.txt returned {r.status_code}")
        rp.parse(r.text.splitlines() if r.status_code == 200 else [])
        self._robots[base] = (rp, time.time())
        return rp

    def allowed(self, url: str) -> bool:
        return self._robots_for(url).can_fetch(self.user_agent, url)

    # -- pacing -------------------------------------------------------------
    def _throttle(self, host: str) -> None:
        with self._lock:
            wait = self._last.get(host, 0) + self.min_interval - time.monotonic()
            if wait > 0:
                time.sleep(wait)
            self._last[host] = time.monotonic()

    # -- fetch --------------------------------------------------------------
    def get(self, url: str, *, params: dict | None = None, cookies: dict | None = None) -> requests.Response:
        full = requests.Request("GET", url, params=params).prepare().url
        if not self.allowed(full):
            raise Disallowed(f"robots.txt disallows {full}")
        self._throttle(urlsplit(full).netloc)
        log.debug("GET %s", full)
        try:
            r = self._s.get(full, cookies=cookies, timeout=self.timeout)
        except requests.RequestException as e:
            raise FetchError(f"{type(e).__name__}: {e}") from e

        if r.status_code in (403, 429):
            ra = r.headers.get("Retry-After")
            raise Blocked(f"HTTP {r.status_code} from {urlsplit(full).netloc}",
                          retry_after=float(ra) if ra and ra.isdigit() else None)
        if r.status_code >= 500:
            raise FetchError(f"HTTP {r.status_code}")
        if r.status_code != 200:
            raise FetchError(f"unexpected HTTP {r.status_code}")
        head = r.text[:4000].lower()
        if any(m in head for m in _CHALLENGE_MARKERS):
            raise Blocked("bot challenge / block page returned")
        return r

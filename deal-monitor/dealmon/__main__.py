"""Entry point.

  python -m dealmon                 run forever (the container default)
  python -m dealmon --once          one poll of every retailer, then exit (non-zero on error)
  python -m dealmon --dry-run       poll and log what would be sent; send nothing
  python -m dealmon --check-config  validate the YAML and environment, then exit
  python -m dealmon --test-notify   send one test message to the Discord webhook
  python -m dealmon --healthcheck   exit 0/1 from the local /health endpoint (Docker HEALTHCHECK)
"""

from __future__ import annotations

import argparse
import logging
import os
import random
import signal
import sys
import threading
import time
import urllib.request

from . import health as healthmod
from .config import ConfigError, load_config
from .db import Store
from .http import PoliteSession
from .monitor import RetailerState, poll_retailer
from .notifiers import DiscordError, DiscordWebhook
from .retailers import build

log = logging.getLogger("dealmon")
_stop = threading.Event()


def _healthcheck(port: int) -> int:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=5) as r:
            return 0 if r.status == 200 else 1
    except Exception:
        return 1


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="dealmon")
    ap.add_argument("--config", default=os.environ.get("DEALMON_CONFIG", "/config/watchlist.yaml"))
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--dry-run", action="store_true", default=os.environ.get("DRY_RUN", "").lower() == "true")
    ap.add_argument("--check-config", action="store_true")
    ap.add_argument("--test-notify", action="store_true")
    ap.add_argument("--healthcheck", action="store_true")
    a = ap.parse_args(argv)

    if a.healthcheck:
        return _healthcheck(int(os.environ.get("HEALTH_PORT", "8080")))

    try:
        cfg = load_config(a.config)
    except ConfigError as e:
        print(f"config error: {e}", file=sys.stderr)
        return 2
    s = cfg.settings
    logging.basicConfig(level=os.environ.get("LOG_LEVEL", s.log_level).upper(),
                        format="%(asctime)s %(levelname)-7s %(name)s: %(message)s")
    logging.getLogger("urllib3").setLevel(logging.WARNING)

    webhook_url = os.environ.get("DISCORD_WEBHOOK_URL", "").strip()
    ops_url = os.environ.get("DISCORD_OPS_WEBHOOK_URL", "").strip()
    kuma_push = os.environ.get("UPTIME_KUMA_PUSH_URL", "").strip() or None
    if not webhook_url and not (a.dry_run or a.check_config):
        print("DISCORD_WEBHOOK_URL is not set (use --dry-run to run without it)", file=sys.stderr)
        return 2
    notifier = DiscordWebhook(webhook_url) if webhook_url else None
    ops = DiscordWebhook(ops_url, username="Deal Monitor (ops)") if ops_url else None

    http = PoliteSession(s.user_agent, s.min_request_interval_seconds, s.request_timeout_seconds)
    states: list[RetailerState] = []
    for key, opts in cfg.retailers.items():
        if not (opts or {}).get("enabled", True):
            continue
        try:
            states.append(RetailerState(build(key, opts or {}, http)))
        except (KeyError, ValueError) as e:
            print(f"config error: {e}", file=sys.stderr)
            return 2
    if not states:
        print("config error: no enabled retailers", file=sys.stderr)
        return 2

    if a.check_config:
        print(f"OK: {len(states)} retailer(s): {', '.join(st.retailer.describe() for st in states)}; "
              f"{len(cfg.watchlist)} watch item(s); poll every {s.poll_interval_minutes:g} min; "
              f"webhook {'set' if webhook_url else 'NOT set'}")
        return 0

    if a.test_notify:
        if not notifier:
            print("DISCORD_WEBHOOK_URL is not set", file=sys.stderr)
            return 2
        try:
            notifier.text("Deal Monitor test message: webhook works.")
        except DiscordError as e:
            print(e, file=sys.stderr)
            return 1
        print("sent")
        return 0

    store = Store(s.db_path)
    seed = store.is_empty() and not s.notify_on_first_run
    if seed:
        log.info("empty database and notify_on_first_run=false: first poll seeds silently")

    interval = s.poll_interval_minutes * 60
    hl = healthmod.Health(interval, s.health_grace_minutes * 60)
    if not a.once:
        healthmod.serve(hl, int(os.environ.get("HEALTH_PORT", s.health_port)))
        for sig in (signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, lambda *_: _stop.set())

    was_failing = False
    while not _stop.is_set():
        now = time.time()
        totals = {"listings": 0, "matched": 0, "notified": 0, "gone": 0}
        errors: list[str] = []
        for st in states:
            if now < st.next_allowed:
                errors.append(f"{st.retailer.describe()}: backing off until "
                              f"{time.strftime('%H:%M', time.localtime(st.next_allowed))} ({st.last_error})")
                continue
            res = poll_retailer(st, cfg, store, notifier, dry_run=a.dry_run, seed_only=seed)
            for k in totals:
                totals[k] += getattr(res, k)
            errors += [f"{st.retailer.describe()}: {e}" for e in res.errors]
        seed = False
        store.set_meta("last_poll", str(time.time()))

        if errors:
            blocked = [st.next_allowed for st in states if st.next_allowed > time.time()]
            hl.failure("; ".join(errors), max(blocked) if blocked else None)
            healthmod.push(kuma_push, False, errors[0])
            if ops and not was_failing:
                try:
                    ops.text("Deal Monitor is failing:\n" + "\n".join(errors))
                except DiscordError as e:
                    log.warning("ops notify failed: %s", e)
            was_failing = True
        else:
            hl.success(totals)
            store.set_meta("last_success", str(time.time()))
            healthmod.push(kuma_push, True, f"{totals['listings']} listings, {totals['notified']} alerts")
            if ops and was_failing:
                try:
                    ops.text("Deal Monitor recovered.")
                except DiscordError:
                    pass
            was_failing = False
        log.info("poll done: %s%s", totals, f"; errors: {len(errors)}" if errors else "")

        if a.once:
            return 1 if errors else 0

        next_poll = interval + random.uniform(0, s.poll_jitter_seconds)
        pending = [st.next_allowed - time.time() for st in states if st.next_allowed > time.time()]
        # Wake for the regular poll; a retailer in backoff is simply skipped until its time.
        sleep_for = max(60.0, min([next_poll] + [p for p in pending if p < next_poll]))
        log.debug("sleeping %.0f s", sleep_for)
        _stop.wait(sleep_for)
    log.info("stopping")
    return 0


if __name__ == "__main__":
    sys.exit(main())

"""One poll of one retailer: fetch -> record -> match -> decide -> notify."""

from __future__ import annotations

import logging
import random
import time
from dataclasses import dataclass, field

from .config import Config
from .db import Store
from .http import Blocked, Disallowed, FetchError
from .matcher import decide, matches, threshold_failures
from .notifiers import DiscordError, DiscordWebhook
from .retailers import ParseError, Retailer, StoreNotVerified

log = logging.getLogger(__name__)


@dataclass
class RetailerState:
    retailer: Retailer
    failures: int = 0
    next_allowed: float = 0.0
    last_error: str | None = None
    last_ok: float | None = None


@dataclass
class PollResult:
    listings: int = 0
    matched: int = 0
    notified: int = 0
    gone: int = 0
    errors: list[str] = field(default_factory=list)


def backoff_delay(failures: int, cfg: Config, blocked: Blocked | None = None) -> float:
    s = cfg.settings
    d = min(s.backoff_base_seconds * 2 ** max(failures - 1, 0), s.backoff_max_seconds)
    if blocked is not None:
        d = max(d, s.blocked_backoff_seconds, blocked.retry_after or 0)
    return d * random.uniform(0.9, 1.2)


def poll_retailer(st: RetailerState, cfg: Config, store: Store, notifier: DiscordWebhook | None,
                  *, dry_run: bool = False, seed_only: bool = False) -> PollResult:
    res = PollResult()
    r = st.retailer
    try:
        listings = r.fetch()
    except (Blocked, StoreNotVerified, ParseError, Disallowed, FetchError, ValueError) as e:
        st.failures += 1
        blocked = e if isinstance(e, Blocked) else None
        if isinstance(e, (Disallowed, StoreNotVerified, ParseError)):
            # Not transient in the network sense; still back off, but log loudly.
            log.error("%s: %s: %s", r.describe(), type(e).__name__, e)
        else:
            log.warning("%s: %s: %s", r.describe(), type(e).__name__, e)
        delay = backoff_delay(st.failures, cfg, blocked)
        st.next_allowed = time.time() + delay
        st.last_error = f"{type(e).__name__}: {e}"
        log.info("%s: next attempt in %.0f min (failure #%d)", r.describe(), delay / 60, st.failures)
        res.errors.append(st.last_error)
        return res

    st.failures = 0
    st.last_error = None
    st.last_ok = time.time()
    st.next_allowed = 0
    res.listings = len(listings)
    s = cfg.settings

    # Only listings the adapter tied to the configured store get this far.
    store_ids = {l.store_id for l in listings} or {str(r.options.get("store_id", ""))}
    with store.tx():
        seen = set()
        pending = []
        for l in listings:
            assert l.store_verified, "adapter returned an unverified listing"
            seen.add(l.key)
            prev, became_available = store.upsert_seen(l)
            for item in cfg.watchlist:
                if not matches(item, l):
                    continue
                res.matched += 1
                fails = threshold_failures(item, l)
                if fails:
                    log.debug("%s / %s: below threshold: %s", item.name, l.name, "; ".join(fails))
                    continue
                last = store.last_notification(l.key, item.name)
                d = decide(l, last, became_available, prev is None, s)
                if d.notify:
                    pending.append((l, item, d.reason, last["price"] if last else None))
        for sid in store_ids:
            gone = store.mark_missing(r.key, sid, seen, s.missing_polls_before_gone)
            res.gone += len(gone)
            for k in gone:
                log.info("no longer listed (sold out?): %s", k)

    for l, item, reason, prev_price in pending:
        label = f"[{reason}] {item.name}: {l.name} {l.condition.value} ${l.price:.2f}"
        if seed_only:
            store.record_notification(l.key, item.name, "seed", l.price)
            log.info("seeded (first run, no alert): %s", label)
            continue
        if dry_run or notifier is None:
            log.info("WOULD NOTIFY %s", label)
            continue
        try:
            notifier.deal(l, item.name, reason, previous_price=prev_price,
                          lowest_seen=store.lowest_price(l.key))
        except DiscordError as e:
            # Not recorded, so it is retried on the next poll.
            log.error("notify failed for %s: %s", label, e)
            res.errors.append(str(e))
            continue
        store.record_notification(l.key, item.name, reason, l.price)
        res.notified += 1
        log.info("notified %s", label)
    return res

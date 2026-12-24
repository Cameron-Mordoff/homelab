"""Watchlist matching, threshold checks and the "should we alert?" decision."""

from __future__ import annotations

import re
import sqlite3
from dataclasses import dataclass

from .config import Settings, WatchItem
from .models import Listing


def _norm_model(s: str) -> str:
    return re.sub(r"[^A-Z0-9]", "", s.upper())


def matches(item: WatchItem, l: Listing) -> bool:
    if item.retailers and l.retailer not in item.retailers:
        return False
    if l.condition not in item.conditions:
        return False
    name = l.name.lower()
    if any(x in name for x in item.exclude):
        return False
    if item.models:
        wanted = {_norm_model(m) for m in item.models}
        # Model numbers sometimes only appear in the title, so check both.
        listing_model = _norm_model(l.model or "")
        title_tokens = {_norm_model(t) for t in re.split(r"[\s,()/]+", l.name) if t}
        if listing_model not in wanted and not (wanted & title_tokens):
            return False
    if item.keywords and not all(k in name for k in item.keywords):
        return False
    return True


def threshold_failures(item: WatchItem, l: Listing) -> list[str]:
    """Empty list = every configured threshold passes."""
    fails = []
    if item.max_price is not None and l.price > item.max_price:
        fails.append(f"price {l.price:.2f} > max {item.max_price:.2f}")
    if item.min_discount_pct is not None and (l.discount_pct or 0) < item.min_discount_pct:
        fails.append(f"discount {l.discount_pct or 0}% < {item.min_discount_pct}%")
    if item.min_discount_amount is not None and (l.discount_amount or 0) < item.min_discount_amount:
        fails.append(f"discount ${l.discount_amount or 0} < ${item.min_discount_amount}")
    if l.stock is not None and l.stock < item.quantity:
        fails.append(f"stock {l.stock} < wanted {item.quantity}")
    return fails


@dataclass
class Decision:
    notify: bool
    reason: str            # "new", "back_in_stock", "price_drop", or why not


def decide(l: Listing, last_notif: sqlite3.Row | None, became_available: bool,
           first_sighting: bool, s: Settings) -> Decision:
    """Dedup rule: alert once per listing+watch item, then again only if it becomes
    newly available (after selling out) or the price drops by more than the configured
    minimum below the last alerted price."""
    if last_notif is None:
        if became_available and not first_sighting:
            return Decision(True, "back_in_stock")
        return Decision(True, "new")
    drop = last_notif["price"] - l.price
    if drop >= s.price_drop_min_amount and drop / last_notif["price"] * 100 >= s.price_drop_min_pct and drop > 0:
        return Decision(True, "price_drop")
    return Decision(False, "already notified")

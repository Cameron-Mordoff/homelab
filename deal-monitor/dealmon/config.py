"""Load and validate the YAML config. Secrets never live here: they come from the
environment (see .env.example)."""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path

import yaml

from .models import Condition


class ConfigError(ValueError):
    pass


@dataclass
class WatchItem:
    name: str
    models: list[str] = field(default_factory=list)       # exact part numbers (case-insensitive)
    keywords: list[str] = field(default_factory=list)     # all must appear in the product name
    exclude: list[str] = field(default_factory=list)      # none may appear in the product name
    conditions: list[Condition] = field(default_factory=lambda: [Condition.NEW, Condition.OPEN_BOX])
    quantity: int = 1                                     # only alert if at least this many in stock (when known)
    max_price: float | None = None
    min_discount_pct: float | None = None
    min_discount_amount: float | None = None
    retailers: list[str] | None = None                    # None = every enabled retailer


@dataclass
class Settings:
    poll_interval_minutes: float = 60
    poll_jitter_seconds: float = 120
    min_request_interval_seconds: float = 20
    request_timeout_seconds: float = 30
    backoff_base_seconds: float = 300
    backoff_max_seconds: float = 6 * 3600
    blocked_backoff_seconds: float = 6 * 3600   # floor after a 403/429
    price_drop_min_amount: float = 1.00          # re-alert only if price falls by at least this...
    price_drop_min_pct: float = 0.0              # ...and at least this percent
    missing_polls_before_gone: int = 2           # absent this many polls in a row = sold out
    user_agent: str = "dealmon/1.0 (self-hosted personal price watcher; low frequency)"
    health_port: int = 8080
    health_grace_minutes: float = 15
    db_path: str = "/data/dealmon.db"
    notify_on_first_run: bool = True
    log_level: str = "INFO"


@dataclass
class Config:
    settings: Settings
    retailers: dict[str, dict]
    watchlist: list[WatchItem]


def _floats(d: dict, *keys: str) -> None:
    for k in keys:
        if d.get(k) is not None:
            try:
                d[k] = float(d[k])
            except (TypeError, ValueError):
                raise ConfigError(f"{k} must be a number, got {d[k]!r}")


def _list(v) -> list[str]:
    if v is None:
        return []
    if isinstance(v, str):
        return [v]
    return [str(x) for x in v]


def parse_watch_item(raw: dict) -> WatchItem:
    if not isinstance(raw, dict) or not raw.get("name"):
        raise ConfigError(f"watchlist entry needs a name: {raw!r}")
    raw = dict(raw)
    _floats(raw, "max_price", "min_discount_pct", "min_discount_amount")
    conds = []
    for c in _list(raw.get("conditions")) or ["new", "open_box"]:
        try:
            conds.append(Condition(c.lower()))
        except ValueError:
            raise ConfigError(f"{raw['name']}: unknown condition {c!r} (new, open_box, refurbished)")
    item = WatchItem(
        name=str(raw["name"]),
        models=[m.upper() for m in _list(raw.get("models") or raw.get("model"))],
        keywords=[k.lower() for k in _list(raw.get("keywords"))],
        exclude=[k.lower() for k in _list(raw.get("exclude"))],
        conditions=conds,
        quantity=int(raw.get("quantity", 1)),
        max_price=raw.get("max_price"),
        min_discount_pct=raw.get("min_discount_pct"),
        min_discount_amount=raw.get("min_discount_amount"),
        retailers=_list(raw["retailers"]) if raw.get("retailers") else None,
    )
    if not item.models and not item.keywords:
        raise ConfigError(f"{item.name}: give at least one of models / keywords")
    if item.quantity < 1:
        raise ConfigError(f"{item.name}: quantity must be >= 1")
    return item


def load_config(path: str | os.PathLike) -> Config:
    p = Path(path)
    if not p.is_file():
        raise ConfigError(f"config not found: {p} (copy config/watchlist.example.yaml)")
    data = yaml.safe_load(p.read_text(encoding="utf-8")) or {}

    s = dict(data.get("settings") or {})
    known = Settings.__dataclass_fields__
    unknown = set(s) - set(known)
    if unknown:
        raise ConfigError(f"unknown settings: {', '.join(sorted(unknown))}")
    settings = Settings(**s)
    if settings.poll_interval_minutes < 15:
        raise ConfigError("poll_interval_minutes below 15 is not allowed (be a polite client)")
    if settings.min_request_interval_seconds < 5:
        raise ConfigError("min_request_interval_seconds below 5 is not allowed")
    if os.environ.get("DEALMON_DB_PATH"):
        settings.db_path = os.environ["DEALMON_DB_PATH"]

    retailers = data.get("retailers") or {}
    if not isinstance(retailers, dict) or not retailers:
        raise ConfigError("no retailers configured")

    items = [parse_watch_item(r) for r in (data.get("watchlist") or [])]
    if not items:
        raise ConfigError("watchlist is empty")
    return Config(settings=settings, retailers=retailers, watchlist=items)

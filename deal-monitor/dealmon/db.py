"""SQLite persistence: current listing state, inventory/price history, notification log.

Tables
  listings       one row per Listing.key: latest seen price/stock, availability, misses
  price_history  a row whenever a listing's price changes (or it first appears)
  stock_history  a row whenever availability or stock count changes
  notifications  every alert sent; the dedup decision reads the latest per listing
  meta           key/value (schema version, last successful poll)
"""

from __future__ import annotations

import sqlite3
import time
from contextlib import contextmanager
from pathlib import Path

from .models import Listing

SCHEMA_VERSION = 1

SCHEMA = """
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS listings (
    key           TEXT PRIMARY KEY,
    retailer      TEXT NOT NULL,
    store_id      TEXT NOT NULL,
    sku           TEXT NOT NULL,
    condition     TEXT NOT NULL,
    name          TEXT NOT NULL,
    model         TEXT,
    url           TEXT,
    price         REAL,
    regular_price REAL,
    stock         INTEGER,
    available     INTEGER NOT NULL DEFAULT 1,
    missed_polls  INTEGER NOT NULL DEFAULT 0,
    first_seen    REAL NOT NULL,
    last_seen     REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS price_history (
    id INTEGER PRIMARY KEY, key TEXT NOT NULL, ts REAL NOT NULL,
    price REAL NOT NULL, regular_price REAL
);
CREATE INDEX IF NOT EXISTS ix_price_key ON price_history(key, ts);
CREATE TABLE IF NOT EXISTS stock_history (
    id INTEGER PRIMARY KEY, key TEXT NOT NULL, ts REAL NOT NULL,
    available INTEGER NOT NULL, stock INTEGER
);
CREATE INDEX IF NOT EXISTS ix_stock_key ON stock_history(key, ts);
CREATE TABLE IF NOT EXISTS notifications (
    id INTEGER PRIMARY KEY, key TEXT NOT NULL, ts REAL NOT NULL,
    watch_name TEXT NOT NULL, reason TEXT NOT NULL, price REAL NOT NULL,
    -- set when the listing goes unavailable, so a restock re-alerts
    superseded INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS ix_notif_key ON notifications(key, watch_name, ts);
"""


class Store:
    def __init__(self, path: str):
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        self.conn = sqlite3.connect(path, isolation_level=None, check_same_thread=False)
        self.conn.row_factory = sqlite3.Row
        self.conn.execute("PRAGMA journal_mode=WAL")
        self.conn.execute("PRAGMA busy_timeout=5000")
        self.conn.executescript(SCHEMA)
        self.set_meta("schema_version", str(SCHEMA_VERSION))

    @contextmanager
    def tx(self):
        self.conn.execute("BEGIN")
        try:
            yield
            self.conn.execute("COMMIT")
        except BaseException:
            self.conn.execute("ROLLBACK")
            raise

    # -- meta -----------------------------------------------------------------
    def set_meta(self, k: str, v: str) -> None:
        self.conn.execute("INSERT INTO meta(key,value) VALUES(?,?) "
                          "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (k, v))

    def get_meta(self, k: str) -> str | None:
        r = self.conn.execute("SELECT value FROM meta WHERE key=?", (k,)).fetchone()
        return r["value"] if r else None

    def is_empty(self) -> bool:
        return self.conn.execute("SELECT 1 FROM listings LIMIT 1").fetchone() is None

    # -- listings -------------------------------------------------------------
    def get(self, key: str) -> sqlite3.Row | None:
        return self.conn.execute("SELECT * FROM listings WHERE key=?", (key,)).fetchone()

    def upsert_seen(self, l: Listing, now: float | None = None) -> tuple[sqlite3.Row | None, bool]:
        """Record a sighting. Returns (previous row, became_available)."""
        now = now or time.time()
        prev = self.get(l.key)
        if prev is None:
            self.conn.execute(
                "INSERT INTO listings(key,retailer,store_id,sku,condition,name,model,url,price,"
                "regular_price,stock,available,missed_polls,first_seen,last_seen) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,1,0,?,?)",
                (l.key, l.retailer, l.store_id, l.sku, l.condition.value, l.name, l.model, l.url,
                 l.price, l.regular_price, l.stock, now, now))
            self._price_point(l, now)
            self._stock_point(l.key, True, l.stock, now)
            return None, True

        became_available = not prev["available"]
        self.conn.execute(
            "UPDATE listings SET name=?, model=?, url=?, price=?, regular_price=?, stock=?, "
            "available=1, missed_polls=0, last_seen=? WHERE key=?",
            (l.name, l.model, l.url, l.price, l.regular_price, l.stock, now, l.key))
        if prev["price"] != l.price or prev["regular_price"] != l.regular_price:
            self._price_point(l, now)
        if became_available or prev["stock"] != l.stock:
            self._stock_point(l.key, True, l.stock, now)
        return prev, became_available

    def mark_missing(self, scope_retailer: str, scope_store: str, seen_keys: set[str],
                     threshold: int, now: float | None = None) -> list[str]:
        """Bump missed_polls for listings of this retailer/store not seen this poll.
        Returns the keys that just crossed the threshold (now considered sold out)."""
        now = now or time.time()
        gone: list[str] = []
        rows = self.conn.execute(
            "SELECT key, missed_polls FROM listings WHERE retailer=? AND store_id=? AND available=1",
            (scope_retailer, scope_store)).fetchall()
        for r in rows:
            if r["key"] in seen_keys:
                continue
            missed = r["missed_polls"] + 1
            if missed >= threshold:
                self.conn.execute("UPDATE listings SET missed_polls=?, available=0, stock=0 WHERE key=?",
                                  (missed, r["key"]))
                self._stock_point(r["key"], False, 0, now)
                self.conn.execute("UPDATE notifications SET superseded=1 WHERE key=?", (r["key"],))
                gone.append(r["key"])
            else:
                self.conn.execute("UPDATE listings SET missed_polls=? WHERE key=?", (missed, r["key"]))
        return gone

    def _price_point(self, l: Listing, now: float) -> None:
        self.conn.execute("INSERT INTO price_history(key,ts,price,regular_price) VALUES(?,?,?,?)",
                          (l.key, now, l.price, l.regular_price))

    def _stock_point(self, key: str, available: bool, stock: int | None, now: float) -> None:
        self.conn.execute("INSERT INTO stock_history(key,ts,available,stock) VALUES(?,?,?,?)",
                          (key, now, int(available), stock))

    # -- notifications --------------------------------------------------------
    def last_notification(self, key: str, watch_name: str) -> sqlite3.Row | None:
        return self.conn.execute(
            "SELECT * FROM notifications WHERE key=? AND watch_name=? AND superseded=0 "
            "ORDER BY ts DESC LIMIT 1", (key, watch_name)).fetchone()

    def record_notification(self, key: str, watch_name: str, reason: str, price: float,
                            now: float | None = None) -> None:
        self.conn.execute("INSERT INTO notifications(key,ts,watch_name,reason,price) VALUES(?,?,?,?,?)",
                          (key, now or time.time(), watch_name, reason, price))

    def lowest_price(self, key: str) -> float | None:
        r = self.conn.execute("SELECT MIN(price) AS p FROM price_history WHERE key=?", (key,)).fetchone()
        return r["p"] if r else None

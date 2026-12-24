"""Discord webhook notifier. The webhook URL is a secret: it comes from the environment only."""

from __future__ import annotations

import logging
import time

import requests

from ..models import Condition, Listing

log = logging.getLogger(__name__)

_REASON = {
    "new": ("New match", 0x2ECC71),
    "back_in_stock": ("Back in stock", 0x3498DB),
    "price_drop": ("Price drop", 0xE67E22),
}
_COND = {Condition.NEW: "New", Condition.OPEN_BOX: "Open box", Condition.REFURBISHED: "Refurbished"}


class DiscordError(Exception):
    pass


class DiscordWebhook:
    def __init__(self, url: str, username: str = "Deal Monitor", timeout: float = 15):
        if not url.startswith("https://"):
            raise ValueError("Discord webhook URL must be https://")
        self.url = url
        self.username = username
        self.timeout = timeout

    def _post(self, payload: dict) -> None:
        for attempt in range(4):
            try:
                r = requests.post(self.url, json=payload, timeout=self.timeout)
            except requests.RequestException as e:
                err = str(e)
            else:
                if r.status_code in (200, 204):
                    return
                if r.status_code == 429:
                    wait = float(r.json().get("retry_after", 5)) if r.content else 5
                    time.sleep(min(wait, 60))
                    continue
                if 400 <= r.status_code < 500:
                    # 401/404 = webhook deleted or wrong; retrying won't help. Don't log the URL.
                    raise DiscordError(f"Discord rejected the webhook call: HTTP {r.status_code}")
                err = f"HTTP {r.status_code}"
            time.sleep(2 ** attempt)
        raise DiscordError(f"Discord webhook failed after retries: {err}")

    def deal(self, l: Listing, watch_name: str, reason: str, previous_price: float | None = None,
             lowest_seen: float | None = None) -> None:
        title, colour = _REASON.get(reason, (reason, 0x95A5A6))
        price = f"**${l.price:,.2f}**"
        if reason == "price_drop" and previous_price:
            price += f"  (was ${previous_price:,.2f})"
        discount = "—"
        if l.discount_amount:
            discount = f"${l.discount_amount:,.2f} off ({l.discount_pct:g}%) vs ${l.regular_price:,.2f}"
        fields = [
            {"name": "Condition", "value": _COND.get(l.condition, l.condition.value), "inline": True},
            {"name": "Price", "value": price, "inline": True},
            {"name": "Discount", "value": discount, "inline": True},
            {"name": "Store", "value": l.store_name, "inline": True},
            {"name": "Stock", "value": "unknown" if l.stock is None else str(l.stock), "inline": True},
        ]
        if l.model:
            fields.append({"name": "Model", "value": l.model, "inline": True})
        if lowest_seen is not None and lowest_seen < l.price:
            fields.append({"name": "Lowest seen", "value": f"${lowest_seen:,.2f}", "inline": True})
        self._post({
            "username": self.username,
            "embeds": [{
                "title": f"{title}: {l.name}"[:256],
                "url": l.url,
                "color": colour,
                "fields": fields,
                "footer": {"text": f"Watch: {watch_name} · {l.retailer}"},
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            }],
        })

    def text(self, message: str) -> None:
        self._post({"username": self.username, "content": message[:1900]})

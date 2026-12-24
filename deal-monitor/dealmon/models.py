"""Retailer-neutral data model. Every retailer adapter returns Listings; nothing
downstream (matching, storage, notifications) knows which site a listing came from."""

from __future__ import annotations

from dataclasses import dataclass, field
from enum import Enum


class Condition(str, Enum):
    NEW = "new"
    OPEN_BOX = "open_box"
    REFURBISHED = "refurbished"


@dataclass
class Listing:
    retailer: str                 # adapter key, e.g. "microcenter"
    sku: str                      # retailer's product id (stable across polls)
    name: str
    url: str
    condition: Condition
    price: float                  # what you'd pay today for this condition
    regular_price: float | None   # list / non-sale new price, for discount maths
    store_id: str
    store_name: str
    store_verified: bool          # adapter confirmed the page was scoped to this store
    model: str | None = None      # manufacturer part number, e.g. "U7-PRO"
    brand: str | None = None
    category: str | None = None
    stock: int | None = None      # units at this store, None = unknown
    extra: dict = field(default_factory=dict)

    @property
    def key(self) -> str:
        """Identity for dedup/history: one row per product+condition per store."""
        return f"{self.retailer}:{self.store_id}:{self.sku}:{self.condition.value}"

    @property
    def discount_amount(self) -> float | None:
        if self.regular_price and self.regular_price > self.price:
            return round(self.regular_price - self.price, 2)
        return None

    @property
    def discount_pct(self) -> float | None:
        if self.regular_price and self.regular_price > self.price:
            return round((self.regular_price - self.price) / self.regular_price * 100, 1)
        return None

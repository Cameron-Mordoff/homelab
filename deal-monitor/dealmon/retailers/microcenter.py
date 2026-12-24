"""Micro Center adapter: public search-result pages scoped to one store.

How it reads a page
-------------------
Micro Center renders search results server-side. Each product is an
<li class="product_wrapper"> whose product link carries data-* attributes
(data-id, data-name, data-price, data-brand, data-category). The text of the block
carries the rest: "SKU: 123456", "Mfr Part#: U7-PRO", "8 NEW IN STOCK at Tustin Store",
"Open Box from $149.99", a struck-through original price when on sale.

Parsing is regex-over-text on purpose: class names change more often than the wording
customers read. If the layout changes so far that nothing is found, ParseError is
raised and the health check goes red rather than silently reporting "nothing in stock".

Store scoping
-------------
Requests carry storeid=<id> and the storeSelected cookie. A page only counts if the
configured store name appears either in a product's stock line ("... at Tustin Store")
or in the page's store selector. Otherwise StoreNotVerified is raised and every result
from that page is discarded: an all-stores page would produce false alerts.
"""

from __future__ import annotations

import logging
import re
from urllib.parse import urljoin

from bs4 import BeautifulSoup, Tag

from ..models import Condition, Listing
from .base import ParseError, Retailer, StoreNotVerified, register

log = logging.getLogger(__name__)

BASE = "https://www.microcenter.com"
SEARCH_PATH = "/search/search_results.aspx"

_MONEY = r"\$\s*([\d,]+(?:\.\d{2})?)"
RE_SKU = re.compile(r"SKU:?\s*(\d{5,})", re.I)
RE_MODEL = re.compile(r"Mfr\.?\s*Part\s*#?:?\s*([A-Za-z0-9][A-Za-z0-9\-_./+]*)", re.I)
RE_STOCK = re.compile(r"(\d+)\s*\+?\s*(?:NEW\s+)?IN\s+STOCK", re.I)
RE_SOLD_OUT = re.compile(r"SOLD\s+OUT", re.I)
RE_OPEN_BOX = re.compile(r"Open[\s-]*Box[^$]{0,40}?" + _MONEY, re.I)
RE_REFURB = re.compile(r"Refurbished[^$]{0,40}?" + _MONEY, re.I)
RE_WAS = re.compile(r"(?:was|reg(?:ular)?\.?|original(?:\s+price)?|save\s+from)\s*:?\s*" + _MONEY, re.I)
RE_ANY_MONEY = re.compile(_MONEY)


def _money(s: str | None) -> float | None:
    if not s:
        return None
    m = RE_ANY_MONEY.search(s) if "$" in s else re.search(r"([\d,]+(?:\.\d{2})?)", s)
    if not m:
        return None
    try:
        return float(m.group(1).replace(",", ""))
    except ValueError:
        return None


@register("microcenter")
class MicroCenter(Retailer):
    display_name = "Micro Center"

    def __init__(self, options, http):
        super().__init__(options, http)
        self.store_id = str(options.get("store_id") or "")
        self.store_name = str(options.get("store_name") or "")
        if not self.store_id or not self.store_name:
            raise ValueError("microcenter: store_id and store_name are required")
        self.searches = options.get("searches") or []
        if not self.searches:
            raise ValueError("microcenter: at least one search is required")
        self.max_pages = int(options.get("max_pages", 2))

    def describe(self) -> str:
        return f"Micro Center {self.store_name}"

    # -- fetching -------------------------------------------------------------
    def fetch(self) -> list[Listing]:
        out: dict[str, Listing] = {}
        for search in self.searches:
            if isinstance(search, str):
                search = {"query": search}
            for listing in self._run_search(search):
                out.setdefault(listing.key, listing)  # same product can appear in two searches
        return list(out.values())

    def _run_search(self, search: dict) -> list[Listing]:
        url = urljoin(BASE, search.get("url") or SEARCH_PATH)
        params = {"storeid": self.store_id, **(search.get("params") or {})}
        if search.get("query"):
            params["Ntt"] = search["query"]
        results: list[Listing] = []
        for page in range(1, self.max_pages + 1):
            if page > 1:
                params["page"] = str(page)
            r = self.http.get(url, params=params, cookies={"storeSelected": self.store_id})
            found = self.parse(r.text, category=search.get("category"))
            log.info("microcenter %r page %d: %d listings", search.get("query") or url, page, len(found))
            results.extend(found)
            if not self._has_next_page(r.text, page):
                break
        return results

    @staticmethod
    def _has_next_page(html: str, page: int) -> bool:
        return re.search(rf"[?&;]page={page + 1}\b", html) is not None  # & is often &amp;

    # -- parsing (pure; unit-tested against fixtures) ---------------------------
    def parse(self, html: str, category: str | None = None) -> list[Listing]:
        soup = BeautifulSoup(html, "html.parser")
        blocks = soup.select("li.product_wrapper") or soup.select("[class*=product_wrapper]")
        if not blocks:
            if re.search(r"no results|0 items|did not match", soup.get_text(" "), re.I):
                return []
            raise ParseError("no product blocks and no 'no results' message: layout changed?")

        page_store_ok = self._page_names_store(soup)
        listings: list[Listing] = []
        unverified = 0
        for b in blocks:
            try:
                items = self._parse_block(b, page_store_ok, category)
            except ParseError as e:
                log.warning("skipping product block: %s", e)
                continue
            for it in items:
                if it.store_verified:
                    listings.append(it)
                else:
                    unverified += 1
        if unverified and not listings:
            raise StoreNotVerified(
                f"{unverified} listings but none tied to store {self.store_name!r} "
                f"(storeid={self.store_id} not honoured?)")
        if unverified:
            log.warning("dropped %d listings not tied to %s", unverified, self.store_name)
        return listings

    def _page_names_store(self, soup: BeautifulSoup) -> bool:
        name = self.store_name.lower()
        for el in soup.select("[id*=store i], [class*=store i]"):
            if name in el.get_text(" ").lower():
                return True
        return False

    def _parse_block(self, b: Tag, page_store_ok: bool, category: str | None) -> list[Listing]:
        text = " ".join(b.get_text(" ").split())
        link = b.select_one("a[data-id]") or b.select_one("a[href*='/product/']")
        if link is None:
            raise ParseError("no product link")
        sku = link.get("data-id") or (RE_SKU.search(text).group(1) if RE_SKU.search(text) else None)
        name = link.get("data-name") or " ".join(link.get_text(" ").split())
        if not sku or not name:
            raise ParseError("no sku/name")
        url = urljoin(BASE, link.get("href", ""))
        mm = RE_MODEL.search(text)
        model = mm.group(1).upper() if mm else None

        price = _money(link.get("data-price"))
        if price is None:
            pe = b.select_one("[itemprop=price]") or b.select_one(".price")
            price = _money(pe.get("content") or pe.get_text(" ")) if pe else None

        regular = None
        strike = b.select_one("strike, s, del, .standardDiscount, [class*=original i]")
        if strike:
            regular = _money(strike.get_text(" "))
        if regular is None:
            w = RE_WAS.search(text)
            regular = float(w.group(1).replace(",", "")) if w else None
        if regular is not None and price is not None and regular <= price:
            regular = None

        store_ok = page_store_ok or re.search(
            rf"\bat\s+(?:the\s+)?{re.escape(self.store_name)}\b", text, re.I) is not None

        stock = None
        if (sm := RE_STOCK.search(text)):
            stock = int(sm.group(1))
        elif RE_SOLD_OUT.search(text):
            stock = 0

        common = dict(
            retailer=self.key, sku=str(sku), name=name, url=url, store_id=self.store_id,
            store_name=self.store_name, store_verified=store_ok, model=model,
            brand=link.get("data-brand"), category=category or link.get("data-category"),
        )
        out: list[Listing] = []
        if price is not None and stock != 0:
            out.append(Listing(condition=Condition.NEW, price=price, regular_price=regular,
                               stock=stock, **common))
        new_ref = regular or price  # open-box discount is measured against the new price
        if (ob := RE_OPEN_BOX.search(text)):
            out.append(Listing(condition=Condition.OPEN_BOX, price=float(ob.group(1).replace(",", "")),
                               regular_price=new_ref, stock=None, **common))
        if (rf := RE_REFURB.search(text)):
            out.append(Listing(condition=Condition.REFURBISHED, price=float(rf.group(1).replace(",", "")),
                               regular_price=new_ref, stock=None, **common))
        return out

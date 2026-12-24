from pathlib import Path

import pytest

from dealmon.config import ConfigError, Settings, load_config, parse_watch_item
from dealmon.db import Store
from dealmon.http import Blocked
from dealmon.matcher import decide, matches, threshold_failures
from dealmon.models import Condition, Listing
from dealmon.monitor import RetailerState, backoff_delay, poll_retailer
from dealmon.retailers import StoreNotVerified
from dealmon.retailers.microcenter import MicroCenter

FIX = Path(__file__).parent / "fixtures"
EXAMPLE = Path(__file__).parent.parent / "config" / "watchlist.example.yaml"


def mc():
    return MicroCenter({"store_id": "101", "store_name": "Tustin", "searches": ["unifi"]}, http=None)


def listing(**kw):
    base = dict(retailer="microcenter", sku="1", name="Ubiquiti UniFi U7 Pro", url="u",
                condition=Condition.OPEN_BOX, price=150.0, regular_price=189.0,
                store_id="101", store_name="Tustin", store_verified=True, model="U7-PRO", stock=None)
    base.update(kw)
    return Listing(**base)


# -- parser -------------------------------------------------------------------
def test_parse_fixture():
    ls = mc().parse((FIX / "microcenter_search.html").read_text())
    by = {(l.sku, l.condition): l for l in ls}
    u7_new = by[("111111", Condition.NEW)]
    assert u7_new.price == 189.0 and u7_new.stock == 6 and u7_new.model == "U7-PRO"
    assert u7_new.url.startswith("https://www.microcenter.com/product/111111")
    u7_ob = by[("111111", Condition.OPEN_BOX)]
    assert u7_ob.price == 149.99 and u7_ob.regular_price == 189.0 and u7_ob.discount_pct == 20.6
    ucg = by[("222222", Condition.NEW)]
    assert ucg.regular_price == 129.0 and ucg.discount_amount == 19.01 and ucg.stock == 25
    # sold out new, but open box available
    assert ("333333", Condition.NEW) not in by
    assert by[("333333", Condition.OPEN_BOX)].price == 79.99
    assert all(l.store_verified for l in ls)


def test_wrong_store_rejected():
    with pytest.raises(StoreNotVerified):
        mc().parse((FIX / "microcenter_wrong_store.html").read_text())


def test_next_page_detection():
    html = (FIX / "microcenter_search.html").read_text()
    assert MicroCenter._has_next_page(html, 1)
    assert not MicroCenter._has_next_page(html, 2)


# -- config / matching ----------------------------------------------------------
def test_example_config_loads():
    cfg = load_config(EXAMPLE)
    assert cfg.watchlist and "microcenter" in cfg.retailers


def test_config_rejects_aggressive_polling(tmp_path):
    p = tmp_path / "c.yaml"
    p.write_text("settings: {poll_interval_minutes: 1}\nretailers: {microcenter: {}}\n"
                 "watchlist: [{name: x, keywords: [a]}]\n")
    with pytest.raises(ConfigError):
        load_config(p)


def test_match_by_model_and_keywords():
    item = parse_watch_item({"name": "u7", "models": ["u7-pro"], "conditions": ["open_box"]})
    assert matches(item, listing())
    assert not matches(item, listing(condition=Condition.NEW))
    assert not matches(item, listing(model="U7-PRO-MAX", name="UniFi U7 Pro Max"))
    kw = parse_watch_item({"name": "k", "keywords": ["unifi", "u7"], "exclude": ["mount"]})
    assert matches(kw, listing())
    assert not matches(kw, listing(name="UniFi U7 Pro wall mount"))


def test_thresholds():
    item = parse_watch_item({"name": "u7", "models": ["U7-PRO"], "max_price": 160,
                             "min_discount_pct": 15, "quantity": 2})
    assert threshold_failures(item, listing()) == []
    assert threshold_failures(item, listing(price=170.0))
    assert threshold_failures(item, listing(stock=1))
    assert threshold_failures(item, listing(price=159.0, regular_price=165.0))  # only 3.6% off


# -- dedup ----------------------------------------------------------------------
def test_dedup_rules():
    s = Settings(price_drop_min_amount=1.0)
    assert decide(listing(), None, True, True, s).reason == "new"
    last = {"price": 150.0}
    assert not decide(listing(price=150.0), last, False, False, s).notify
    assert not decide(listing(price=149.5), last, False, False, s).notify   # drop under $1
    assert decide(listing(price=140.0), last, False, False, s).reason == "price_drop"
    assert not decide(listing(price=160.0), last, False, False, s).notify   # rise
    assert decide(listing(), None, True, False, s).reason == "back_in_stock"


class FakeRetailer:
    key = "microcenter"
    options = {"store_id": "101"}

    def __init__(self):
        self.batches = []

    def describe(self):
        return "fake"

    def fetch(self):
        b = self.batches.pop(0)
        if isinstance(b, Exception):
            raise b
        return b


class FakeNotifier:
    def __init__(self):
        self.sent = []

    def deal(self, l, watch, reason, **kw):
        self.sent.append((l.price, reason))


def test_end_to_end_dedup(tmp_path):
    cfg = load_config(EXAMPLE)
    cfg.watchlist = [parse_watch_item({"name": "u7", "models": ["U7-PRO"], "conditions": ["open_box"]})]
    store = Store(str(tmp_path / "t.db"))
    r = FakeRetailer()
    st = RetailerState(r)
    n = FakeNotifier()
    r.batches = [[listing()], [listing()], [listing(price=140.0)], [], [], [listing(price=140.0)]]
    for _ in range(6):
        poll_retailer(st, cfg, store, n)
    # new, (dup), price drop, missing, gone, back in stock
    assert n.sent == [(150.0, "new"), (140.0, "price_drop"), (140.0, "back_in_stock")]


def test_failure_sets_backoff_and_keeps_state(tmp_path):
    cfg = load_config(EXAMPLE)
    store = Store(str(tmp_path / "t.db"))
    r = FakeRetailer()
    r.batches = [Blocked("HTTP 403")]
    st = RetailerState(r)
    res = poll_retailer(st, cfg, store, FakeNotifier())
    assert res.errors and st.failures == 1
    assert st.next_allowed - __import__("time").time() >= cfg.settings.blocked_backoff_seconds * 0.85


def test_backoff_grows_and_caps():
    cfg = load_config(EXAMPLE)
    d1, d3 = backoff_delay(1, cfg), backoff_delay(3, cfg)
    assert d3 > d1
    assert backoff_delay(30, cfg) <= cfg.settings.backoff_max_seconds * 1.2

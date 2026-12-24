# Deal Monitor

Watches retailer listings for products on a YAML watchlist and posts to Discord when
something matching appears: open-box stock, a sale price, or a price drop. It ships with
one retailer, **Micro Center**, scoped to a single store. The first configuration watches
the **Tustin** store's UniFi listings.

- Python 3.12 container, SQLite state in `/data`, config in `/config`
- One request at a time, at least 30 s apart, once an hour by default
- Backs off exponentially on errors, and for at least 6 h if the site refuses the app
- `/health` endpoint for an Uptime Kuma HTTP monitor, and optional Kuma Push
- Sends one alert per product and condition. It alerts again only on a further price drop
  or when an item that sold out comes back.

## Site policy and blocking

The app reads only public search-result pages. It checks `robots.txt` before every request
and does not fetch disallowed paths. It sends a User-Agent that says what it is, and its
request rate is far below what a person browsing generates.

**Micro Center uses bot protection.** A test request from a workstation got `HTTP 403`. If
the site refuses the app, the app treats that as final for the moment:

- it logs `Blocked`
- it waits at least `blocked_backoff_seconds` (6 h by default) before trying again
- `/health` returns 503 with `"status": "blocked"`, so Uptime Kuma alerts you

The app does not get around blocks. It doesn't rotate User-Agents or IPs, solve
challenges, or run a headless browser. If Micro Center keeps blocking it, that's the
site's answer. Check their terms of use before running it. If they forbid automated
access, disable the retailer.

## Layout

```text
deal-monitor/
  dealmon/
    __main__.py          loop, CLI flags, health and ops wiring
    config.py            YAML loading and validation (rejects polling faster than 15 min)
    http.py              polite client: robots.txt, per-host pacing, Blocked detection
    models.py            Listing: the retailer-neutral record everything else uses
    matcher.py           watchlist matching, thresholds, dedup decision
    monitor.py           one poll: fetch > record > match > decide > notify
    db.py                SQLite: listings, price_history, stock_history, notifications
    health.py            /health and /metrics, Kuma push
    notifiers/discord.py webhook embeds, 429 handling
    retailers/
      base.py            Retailer interface and registry
      microcenter.py     Micro Center search-page adapter
  config/watchlist.example.yaml
  tests/                 pytest, run against fixture HTML
  Dockerfile  docker-compose.yml  .env.example
```

## Install on Unraid

On the server, as root:

```bash
mkdir -p /mnt/user/appdata/deal-monitor/{src,data,config}
chown -R 99:100 /mnt/user/appdata/deal-monitor/data
```

From the workstation, copy the source. Use Windows OpenSSH so the ssh-agent key works:

```powershell
scp -r C:\src\homelab\deal-monitor\* root@<unraid-host>:/mnt/user/appdata/deal-monitor/src/
```

Back on the server, create the config and the secrets file:

```bash
cd /mnt/user/appdata/deal-monitor
cp src/config/watchlist.example.yaml config/watchlist.yaml
cp src/.env.example deal-monitor.env
chmod 600 deal-monitor.env
nano deal-monitor.env          # paste DISCORD_WEBHOOK_URL
nano config/watchlist.yaml     # your products and thresholds
```

Validate the config, test the webhook, then do one dry run:

```bash
cd /mnt/user/appdata/deal-monitor/src
docker compose build
docker compose run --rm deal-monitor python -m dealmon --check-config
docker compose run --rm deal-monitor python -m dealmon --test-notify
docker compose run --rm deal-monitor python -m dealmon --once --dry-run
```

In the dry run's output, check for:

- `microcenter 'ubiquiti unifi' page 1: N listings` with N above 0
- `WOULD NOTIFY ...` lines for items that pass your thresholds
- no `Blocked`, `StoreNotVerified` or `ParseError`

If any of those appear, see [Troubleshooting](#troubleshooting) before you start the
service. Once the dry run is clean, start it:

```bash
docker compose up -d
docker logs -f deal-monitor
```

Unraid's Docker tab shows Compose containers. They aren't Community Applications templates,
so you update them with Compose, not with the tab's "update" link:

```bash
cd /mnt/user/appdata/deal-monitor/src
docker compose up -d --build
```

### Uptime Kuma

Use one of these, not both:

| Monitor type | Setting |
|---|---|
| **HTTP(s) - Json Query** (recommended) | URL `http://<unraid-ip>:8089/health`, JSON query `$.status`, expected value `ok`, interval 300 s, retries 2 |
| HTTP(s) | Same URL. Kuma reads 200 as up and 503 as down |
| Push | Create the monitor, put its URL in `UPTIME_KUMA_PUSH_URL`, and set the heartbeat interval longer than `poll_interval_minutes` plus jitter (for example 75 min) |

Uptime Kuma runs without the Docker socket, so use the host IP, not the container name.
"Secondary" is the right group: a stalled deal watcher isn't critical.

`/health` reports `starting` until the first poll finishes. After that it returns 200 while
the last fully successful poll is newer than `poll_interval_minutes` + `health_grace_minutes`.
`/metrics` returns the same JSON with a 200 status every time, for use with curl.

## Configuration

`config/watchlist.yaml` has the full list of options, each with a comment. The key points:

**Watch items.** A listing matches when all of these hold:

- the condition is in `conditions` (`new`, `open_box`, `refurbished`)
- if `models` is set, the part number equals one of them; case and punctuation are ignored,
  so `U7-PRO` matches `u7pro`
- every word in `keywords` appears in the product name
- no word in `exclude` appears in it

It then has to pass every threshold that is set:

| Threshold | Meaning |
|---|---|
| `max_price` | Price at or below this |
| `min_discount_pct` | Percent below the regular price |
| `min_discount_amount` | Dollars below the regular price |
| `quantity` | Store shows at least this many units. Skipped when stock is unknown, which is usual for open box |

The regular price is the struck-through price on a sale. For open-box and refurbished
items it's the new price.

**Dedup rules.** These are stored in the `notifications` table:

| Situation | Alert? |
|---|---|
| First time a listing passes a watch item | yes, `New match` |
| Same listing, same price or higher | no |
| Price below the last alerted price by at least `price_drop_min_amount` and `price_drop_min_pct` | yes, `Price drop` |
| Listing missing for `missing_polls_before_gone` polls in a row, then back | yes, `Back in stock` |
| Discord call failed | not recorded, so it's retried on the next poll |

`notify_on_first_run: false` makes the first poll on an empty database record what's
already listed without alerting.

**Secrets** go only in environment variables, in `deal-monitor.env` (chmod 600, outside the
repo):

| Variable | Required | Purpose |
|---|---|---|
| `DISCORD_WEBHOOK_URL` | yes | Deal alerts |
| `DISCORD_OPS_WEBHOOK_URL` | no | One message when polling starts failing and one when it recovers (#warnings) |
| `UPTIME_KUMA_PUSH_URL` | no | Kuma Push monitor |
| `LOG_LEVEL`, `DRY_RUN` | no | `DEBUG`; `true` logs alerts without sending them |

**Finding a store ID.** Micro Center store IDs appear as `storeid=` in the store-picker
links on microcenter.com. The example uses `101` for Tustin. Check it in a browser: open
`https://www.microcenter.com/search/search_results.aspx?Ntt=unifi&storeid=101` and confirm
the page says Tustin. `store_name` must match the wording on the page ("... at Tustin
Store"), or the app discards the results.

## Adding a retailer or a category

A new **category** at an existing retailer is only config: add a search under
`retailers.microcenter.searches` and watch items that match it.

A new **retailer**:

1. Create `dealmon/retailers/<name>.py` with a `Retailer` subclass decorated with
   `@register("<name>")`. Its `fetch()` returns `Listing` objects, all fetched through
   `self.http`, so they get robots.txt checks, pacing and block detection.
2. Set `store_verified=True` only when the page proves it is scoped to the configured store.
   Raise `StoreNotVerified` when it doesn't, and `ParseError` when the layout isn't recognised.
3. Import it in `dealmon/retailers/__init__.py`.
4. Add `retailers: <name>: {...}` to the YAML. The adapter receives that block as `options`.
5. Add a fixture page and a parser test under `tests/`.

Prefer a retailer's official API or affiliate product feed over HTML when there is one.
Matching, storage, dedup and notifications don't need any changes for a new retailer.

## Updating the parser

`tests/fixtures/microcenter_search.html` is a **synthetic** page modelled on Micro Center's
markup. The selectors haven't been checked against a live page, because the site returned
403 to the test request. Once you can load a results page:

1. Save it from a normal browser session (Ctrl+S, "HTML only") to
   `tests/fixtures/microcenter_real.html`. The page has no account data unless you're signed
   in, and the repo is public, so check before committing it.
2. Add a test that parses it and checks a few products you can see on the page.
3. Fix the regexes at the top of `retailers/microcenter.py` until it passes.

Run the tests:

```bash
python -m venv .venv && . .venv/bin/activate   # Windows: .venv\Scripts\Activate.ps1
pip install -r requirements-dev.txt
pytest -q
```

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `Blocked: HTTP 403 ...` or `bot challenge / block page returned` | The site refused the app. It backs off on its own. Don't lower the backoff or change the User-Agent to get around it. If the block persists for days, disable the retailer |
| `Blocked: robots.txt returned 403` | Same: the site refuses even robots.txt, and RFC 9309 says to treat that as disallowed |
| `Disallowed: robots.txt disallows ...` | The search URL or params you configured are disallowed. Use a different search |
| `StoreNotVerified` | The page wasn't scoped to your store. Check `store_id` and that `store_name` matches the page's wording. Results are discarded, so you get no false alerts |
| `ParseError: no product blocks ...` | The layout changed. See [Updating the parser](#updating-the-parser) |
| `0 listings` but no error | The search matched nothing at that store. Check the same URL in a browser |
| Alerts never arrive | Run `--test-notify`. A 401/404 means the webhook was deleted or the URL is wrong. Check thresholds with `LOG_LEVEL=DEBUG`, which logs `below threshold: ...` |
| Duplicate alerts | Check whether `/data` is persistent (`docker inspect deal-monitor`). Without a volume, every restart is a first run |
| `/health` returns 503 `stale` | The loop is stuck or polls keep failing. Check `docker logs deal-monitor` and `last_error` in `/metrics` |
| `sqlite3.OperationalError: unable to open database` | Run `chown -R 99:100 /mnt/user/appdata/deal-monitor/data` |

Inspect the history:

```bash
sqlite3 /mnt/user/appdata/deal-monitor/data/dealmon.db \
  "SELECT datetime(ts,'unixepoch','localtime'), key, price FROM price_history ORDER BY ts DESC LIMIT 20;"
sqlite3 /mnt/user/appdata/deal-monitor/data/dealmon.db \
  "SELECT datetime(ts,'unixepoch','localtime'), watch_name, reason, price, key FROM notifications ORDER BY ts DESC LIMIT 20;"
```

To reset the dedup memory without losing history, stop the container and run
`DELETE FROM notifications;`.

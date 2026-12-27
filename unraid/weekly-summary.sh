#!/bin/bash
# =============================================================================
# weekly-summary.sh - "the week on the server" recap card for a Discord channel
#
# Companion to health-report.sh: that one says whether anything is wrong, this
# one says what was watched. It covers the last full week, Monday to Sunday:
#   - hours watched, plays and how many people watched (never who)
#   - hours per day, movies and TV
#   - the five most watched movies and shows, as posters
#   - how much was added and requested
# Only the Movies and TV Shows libraries count, so home videos stay private.
#
# The card is an image: a small HTML page drawn by the Grafana image renderer,
# which is a headless browser. The page is served for a few seconds on Docker's
# own network, where only containers can reach it. If drawing fails, the same
# facts are posted as text.
#
# A week is posted once. Running it again does nothing unless you pass --again,
# so a failed Monday run can simply be repeated any day that week.
#
#   bash weekly-summary.sh --print    # draw to CACHE_DIR/card.png, post nothing
#   bash weekly-summary.sh --again    # post this week even if it was posted already
#
# Schedule from the User Scripts plugin, after the health report: 10 9 * * 1
# Webhook URL goes in CONF_FILE (never in this repo). Anything in CONFIG below can
# be overridden there too:
#   DISCORD_WEEKLY_WEBHOOK="https://discord.com/api/webhooks/..."
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
CONF_FILE="${CONF_FILE:-/boot/config/plugins/user.scripts/weekly-summary.conf}"
STATE_FILE="/boot/config/plugins/user.scripts/weekly-summary/last.json"    # last week posted
CACHE_DIR="/tmp/weekly-summary"
LOGO_FILE="/boot/config/plugins/user.scripts/discord-status/logo.png"      # optional, square

HOST_IP="192.168.1.10"
TAUTULLI_URL="http://$HOST_IP:8181"
TAUTULLI_CONFIG="/mnt/user/appdata/tautulli/config.ini"
PLEX_URL="http://$HOST_IP:32400"                  # local requests need no token
MOVIE_SECTION=4; TV_SECTION=5
SEERR_URL="http://$HOST_IP:5055"
SEERR_SETTINGS="/mnt/user/appdata/seerr/settings.json"
RENDERER_CONTAINER="grafana-renderer"
RENDERER_URL="http://127.0.0.1:8082/render"
# -----------------------------------------------------------------------------

[ -f "$CONF_FILE" ] && . "$CONF_FILE"
command -v python3 >/dev/null || { echo "python3 not found"; exit 1; }
mkdir -p "$CACHE_DIR"
exec 9> "$CACHE_DIR/lock"; flock -n 9 || { echo "already running"; exit 0; }

TAUTULLI_KEY=$(sed -n 's/^api_key *= *//p' "$TAUTULLI_CONFIG" 2>/dev/null | head -1)
SEERR_KEY=$(jq -r '.main.apiKey // empty' "$SEERR_SETTINGS" 2>/dev/null)
RENDER_TOKEN=$(docker inspect "$RENDERER_CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n 's/^AUTH_TOKEN=//p')
BRIDGE_IP=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null)
SERVER_NAME=$(hostname)
export DISCORD_WEEKLY_WEBHOOK STATE_FILE CACHE_DIR LOGO_FILE TAUTULLI_URL TAUTULLI_KEY PLEX_URL MOVIE_SECTION TV_SECTION \
       SEERR_URL SEERR_KEY RENDERER_URL RENDER_TOKEN BRIDGE_IP SERVER_NAME

python3 - "$@" <<'PY'
import base64, html, http.server, json, os, sys, threading, time, urllib.error, urllib.parse, urllib.request, uuid
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from datetime import date, datetime, timedelta
from pathlib import Path

E = os.environ
CYAN, VIOLET = "#22a7b8", "#8f6bff"           # movies, TV
TOP = 5
e = lambda v: html.escape(str(v))
unknown = [a for a in sys.argv[1:] if a not in ("--print", "--again")]
if unknown:
    raise SystemExit(f"unknown option: {unknown[0]}")
PRINT, AGAIN = "--print" in sys.argv, "--again" in sys.argv


def get(url, headers=None, timeout=60):
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers or {}), timeout=timeout) as r:
        return r.read()


def tautulli(cmd, **params):
    return get(f"{E['TAUTULLI_URL']}/api/v2?" + urllib.parse.urlencode({"apikey": E["TAUTULLI_KEY"], "cmd": cmd, **params}))


def count(n, one, many=None):
    return f"{n:,} {one if n == 1 else many or one + 's'}"


def spent(seconds):
    return f"{round(seconds / 60)} min" if seconds < 3570 else f"{seconds / 3600:.1f} h"


# ----------------------------- the week --------------------------------------
today = date.today()
end = today - timedelta(days=today.weekday())                 # this week's Monday, not included
start = end - timedelta(days=7)
since, until = (datetime(d.year, d.month, d.day).timestamp() for d in (start, end))
last = end - timedelta(days=1)
WEEK = f"{start:%B} {start.day} – {'' if last.month == start.month else f'{last:%B} '}{last.day}"

try:
    done = json.loads(Path(E["STATE_FILE"]).read_text())
except (OSError, ValueError):
    done = {}
if not PRINT:
    if not E.get("DISCORD_WEEKLY_WEBHOOK"):
        raise SystemExit("DISCORD_WEEKLY_WEBHOOK is not set in the conf file")
    if done.get("week") == str(start) and not AGAIN:
        print(f"{WEEK} was already posted (message {done.get('message')}), --again posts it anyway")
        sys.exit()

# ----------------------------- what was watched ------------------------------
for attempt in range(3):
    try:
        # One library at a time: home videos are "movies" to Plex too, and must never be named here
        history = [h for section in (E["MOVIE_SECTION"], E["TV_SECTION"]) for h in json.loads(tautulli(
            "get_history", section_id=section, after=start - timedelta(days=1), before=end, length=10000))["response"]["data"]["data"]]
        break
    except (OSError, ValueError, KeyError, TypeError) as err:
        if attempt == 2:
            raise SystemExit(f"Tautulli's history can't be read: {err}") from None
        time.sleep(15)
history = [h for h in history if since <= int(h["date"]) < until and h["media_type"] in ("movie", "episode")]

seconds = sum(h["play_duration"] or 0 for h in history)
plays, viewers = len(history), len({h["user_id"] for h in history})
days = [{"name": f"{start + timedelta(days=i):%a}", "movie": 0, "episode": 0} for i in range(7)]
for h in history:
    days[(date.fromtimestamp(int(h["date"])) - start).days][h["media_type"]] += h["play_duration"] or 0


def most_watched(kind):
    """Grouped by title, so something deleted and added again counts once."""
    time_spent, keys = defaultdict(int), defaultdict(list)
    for h in sorted(history, key=lambda h: -int(h["date"])):
        if h["media_type"] == kind:
            title = (h["title"], h["year"]) if kind == "movie" else (h["grandparent_title"], None)
            key = h["rating_key"] if kind == "movie" else h["grandparent_rating_key"]
            time_spent[title] += h["play_duration"] or 0
            if key and key not in keys[title]:
                keys[title].append(key)
    ranked = sorted((t for t in time_spent if time_spent[t] > 0), key=lambda t: -time_spent[t])[:TOP]
    return [{"title": t[0], "seconds": time_spent[t], "keys": keys[t][:3]} for t in ranked]


def poster(item):
    for key in item["keys"]:
        try:
            data = tautulli("pms_image_proxy", img=f"/library/metadata/{key}/thumb", width=400, height=600, img_format="jpg")
        except OSError:
            continue
        if data[:3] == b"\xff\xd8\xff":
            return base64.b64encode(data).decode()
    return ""


movies, shows = most_watched("movie"), most_watched("episode")

# ----------------------------- what was added --------------------------------
def added(section, kind):
    query = f"type={kind}&addedAt%3E%3E={int(since)}&addedAt%3C%3C={int(until)}&X-Plex-Container-Start=0&X-Plex-Container-Size=0"
    box = json.loads(get(f"{E['PLEX_URL']}/library/sections/{section}/all?{query}", {"Accept": "application/json"}))["MediaContainer"]
    return int(box.get("totalSize", box.get("size", 0)))


facts = []
try:
    new = [count(n, word) for n, word in ((added(E["MOVIE_SECTION"], 1), "movie"), (added(E["TV_SECTION"], 4), "episode")) if n]
    facts.append(" and ".join(new) + " added" if new else "Nothing new added")
except (OSError, ValueError, KeyError) as err:
    print(f"additions left out: {err}")
try:
    rows = json.loads(get(f"{E['SEERR_URL']}/api/v1/request?take=100&skip=0&filter=all&sort=added", {"X-Api-Key": E["SEERR_KEY"]}))["results"]
    asked = [r for r in rows if since <= datetime.fromisoformat(r["createdAt"].replace("Z", "+00:00")).timestamp() < until]
    ready = sum((r.get("media") or {}).get("status") == 5 for r in asked)
    if asked:
        how_many = ("" if len(asked) == 1 else "all ") if ready == len(asked) else f"{ready} " if ready else "none "
        facts.append(f"{count(len(asked), 'request')}, " + ("not ready yet" if len(asked) == 1 and not ready else f"{how_many}ready to watch"))
except (OSError, ValueError, KeyError) as err:
    print(f"requests left out: {err}")

# ----------------------------- draw ------------------------------------------
CSS = """
*{box-sizing:border-box;margin:0}html{background:#090d1a}
body{width:1080px;padding:44px;font-family:Inter,sans-serif;color:#f3f6ff}
body::before{content:"";position:absolute;z-index:-1;left:0;top:0;width:1080px;height:620px;background:
 radial-gradient(900px 420px at 88% -12%,#33246d99,transparent 70%),
 radial-gradient(800px 420px at 0% 0%,#0d4a5c88,transparent 65%)}
.row{display:flex;align-items:center}.sub{font-size:26px;color:#a3aeca}
.eyebrow{font-size:25px;font-weight:600;letter-spacing:.2em;color:#67e8f0}
h1{font-size:46px;font-weight:700;letter-spacing:-.02em;line-height:1.2}
h2{font-size:30px;font-weight:650;margin:34px 0 16px}
.stats{display:flex;gap:84px;margin:40px 0 34px}.stats b{display:block;font-size:84px;font-weight:700;letter-spacing:-.03em;line-height:1;margin-bottom:8px}
.tile{background:#0f1526;border:1px solid #1f2942;border-radius:22px;padding:26px 28px}
.key{gap:10px;margin-left:28px}.key i{width:20px;height:20px;border-radius:5px}
.days{display:flex;height:290px;margin-top:6px}.day{flex:1;display:flex;flex-direction:column;align-items:center;justify-content:flex-end}
.peak{font-size:26px;font-weight:600;margin-bottom:8px}.col{width:46px;display:flex;flex-direction:column;gap:3px;border-radius:6px 6px 0 0;overflow:hidden}
.col i{display:block;flex:none}.day .sub{margin-top:12px}
.wall{display:grid;grid-template-columns:repeat(5,1fr);gap:18px}.wall>div{min-width:0}
.wall img,.none{width:100%;aspect-ratio:2/3;object-fit:cover;border-radius:14px;display:block}
.none{background:#0f1526;border:1px solid #1f2942;padding:20px;font-size:26px;font-weight:600;line-height:1.3;display:flex;align-items:center;text-align:center;justify-content:center;overflow:hidden;overflow-wrap:anywhere}
.under{display:flex;justify-content:space-between;margin-top:12px;font-size:27px;font-weight:600}.under span:first-child{color:#a3aeca;font-weight:500}
"""


def chart():
    top, tall = max(d["movie"] + d["episode"] for d in days), 190
    peak = next(d for d in days if d["movie"] + d["episode"] == top)
    out = ""
    for d in days:
        parts = "".join(f'<i style="height:{max(3, round(d[k] / top * tall))}px;background:{c}"></i>'
                        for k, c in (("movie", CYAN), ("episode", VIOLET)) if d[k])
        label = f'<div class="peak">{spent(top)}</div>' if d is peak else ""
        out += f'<div class="day">{label}<div class="col">{parts}</div><div class="sub">{e(d["name"])}</div></div>'
    keys = "".join(f'<span class="row sub key"><i style="background:{c}"></i>{n}</span>' for n, c in (("Movies", CYAN), ("TV", VIOLET)))
    return (f'<div class="tile"><div class="row"><span style="font-size:26px;font-weight:600;margin-right:auto">Watched per day</span>{keys}</div>'
            f'<div class="days">{out}</div></div>')


def wall(heading, items):
    if not items:
        return ""
    out = ""
    for i, item in enumerate(items, 1):
        art = f'<img src="data:image/jpeg;base64,{item["poster"]}">' if item["poster"] else f'<div class="none">{e(item["title"])}</div>'
        out += f'<div>{art}<div class="under"><span>{i}</span><span>{spent(item["seconds"])}</span></div></div>'
    return f'<h2>{heading}</h2><div class="wall">{out}</div>'


def draw():
    with ThreadPoolExecutor(5) as pool:
        for item, art in zip(movies + shows, pool.map(poster, movies + shows)):
            item["poster"] = art
    logo = ""
    if os.path.isfile(E["LOGO_FILE"]):
        raw = base64.b64encode(Path(E["LOGO_FILE"]).read_bytes()).decode()
        logo = f'<img src="data:image/png;base64,{raw}" width="96" height="96" style="border-radius:50%;margin-right:24px">'
    hours = round(seconds / 3600)
    stats = ((f"{hours:,}", "hour watched" if hours == 1 else "hours watched"), (f"{plays:,}", "play" if plays == 1 else "plays"),
             (viewers, "person watching" if viewers == 1 else "people watching"))
    page = (f'<!doctype html><meta charset="utf-8"><style>{CSS}</style><div class="row">{logo}<div>'
            f'<div class="eyebrow">THE WEEK ON {e(E["SERVER_NAME"].upper())}</div><h1>{e(WEEK)}</h1></div></div>'
            f'<div class="stats">{"".join(f"<div><b>{v}</b><span class=sub>{t}</span></div>" for v, t in stats)}</div>'
            f'{chart()}{wall("Most watched movies", movies)}{wall("Most watched shows", shows)}').encode()

    class Page(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200 if self.path == "/" else 404)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            if self.path == "/":
                self.wfile.write(page)

        def log_message(self, *_):
            pass

    srv = http.server.ThreadingHTTPServer((E["BRIDGE_IP"], 0), Page)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    query = urllib.parse.urlencode({"url": f"http://{E['BRIDGE_IP']}:{srv.server_port}/", "width": 1080, "height": -1,
                                    "deviceScaleFactor": 1, "timeout": 30, "encoding": "png"})
    png = get(f"{E['RENDERER_URL']}?{query}", {"X-Auth-Token": E["RENDER_TOKEN"]})
    srv.shutdown()
    if not png.startswith(b"\x89PNG"):
        raise ValueError("the renderer did not return an image")
    return png


png = b""
if history:
    try:
        png = draw()
    except (OSError, ValueError, KeyError) as err:
        print(f"drawing the card failed, using text: {err}")

# ----------------------------- post ------------------------------------------
def plain(text):
    return "".join("\\" + c if c in "\\*_~`|>#[]" else c for c in str(text))


def listed(items, sep, fmt):
    return sep.join(fmt.format(i=i, title=x["title"], t=spent(x["seconds"])) for i, x in enumerate(items, 1))


summary = (f"{spent(seconds)} watched, {count(plays, 'play')}, {count(viewers, 'person', 'people')} watching"
           if history else "A quiet week: nothing was watched.")
if png:
    alt = f"The week on {E['SERVER_NAME']}, {WEEK}. {summary}." + "".join(
        f" Most watched {name}: {listed(items, ', ', '{title} ({t})')}." for name, items in (("movies", movies), ("shows", shows)) if items)
    parts = [{"type": 12, "items": [{"media": {"url": "attachment://week.png"}, "description": alt[:1024]}]}]
else:
    parts = [{"type": 10, "content": f"### The week on {plain(E['SERVER_NAME'])}\n{WEEK}\n{summary}"}]
    parts += [{"type": 10, "content": f"**Most watched {name}**\n" + listed([{**x, "title": plain(x["title"])} for x in items], "\n", "{i}. {title}, {t}")}
              for name, items in (("movies", movies), ("shows", shows)) if items]
if facts:
    parts.append({"type": 10, "content": "-# " + " · ".join(facts)})
payload = {"flags": 1 << 15, "allowed_mentions": {"parse": []}, "attachments": [{"id": 0, "filename": "week.png"}] if png else [],
           "components": [{"type": 17, "accent_color": int(CYAN[1:], 16), "components": parts}]}

if PRINT:
    print(json.dumps(payload, indent=1, ensure_ascii=False))
    if png:
        card = Path(E["CACHE_DIR"]) / "card.png"
        card.write_bytes(png)
        print(f"card: {card} ({len(png) // 1024} KB)")
    sys.exit()

edge = uuid.uuid4().hex
body = (f'--{edge}\r\nContent-Disposition: form-data; name="payload_json"\r\nContent-Type: application/json\r\n\r\n{json.dumps(payload)}\r\n').encode()
if png:
    body += (f'--{edge}\r\nContent-Disposition: form-data; name="files[0]"; filename="week.png"\r\nContent-Type: image/png\r\n\r\n').encode() + png + b"\r\n"
body += f"--{edge}--\r\n".encode()
req = urllib.request.Request(E["DISCORD_WEEKLY_WEBHOOK"] + "?wait=true&with_components=true", data=body, headers={
    "Content-Type": f"multipart/form-data; boundary={edge}", "User-Agent": "DiscordBot (https://github.com, 1.0)"})   # urllib's default is blocked
for attempt in range(3):
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            message = json.load(r)["id"]
        break
    except urllib.error.HTTPError as err:
        # Only errors where Discord surely didn't take the message: retrying after a
        # timeout could post the week twice.
        if attempt == 2 or err.code not in (429, 502, 503):
            raise SystemExit(f"posting the recap failed: HTTP {err.code} {err.read()[:300].decode(errors='replace')}") from None
        time.sleep(min(float(err.headers.get("Retry-After") or 5), 30))
Path(E["STATE_FILE"]).parent.mkdir(parents=True, exist_ok=True)
Path(E["STATE_FILE"]).write_text(json.dumps({"week": str(start), "message": message}) + "\n")
print(f"{WEEK} posted{'' if png else ' as text'}, message {message}")
PY

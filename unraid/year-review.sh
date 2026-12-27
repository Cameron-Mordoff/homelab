#!/bin/bash
# =============================================================================
# year-review.sh - "the year on the server" as a set of cards for Discord
#
# The yearly companion to weekly-summary.sh. One message with five images:
#   1. cover    hours, plays and people, over a wall of the year's posters
#   2. shows    the five most watched
#   3. movies   the five most watched
#   4. taste    what the most people watched, and hours per genre
#   5. when     hours per month, the usual hours of the week, and a few records
#
# It never says who watched what. With PERSONAL=true, everyone who has a Discord ID
# in Seerr also gets their own version as a private message from the bot.
# Only the libraries in SECTIONS count, so home videos stay private.
#
# Watch time is capped at the runtime of the video, like in plex-history.sh: a
# forgotten player can stay "playing" for days.
#
# The images are small HTML pages drawn by the Grafana image renderer, served for a
# few seconds on Docker's own network. Tautulli's database is only ever read.
#
# Each year and each person is posted once. A failed run posts nothing half
# finished and can simply be repeated, which is what the schedule does.
#
#   bash year-review.sh --print              # draw last year to CACHE_DIR, post nothing
#   bash year-review.sh --print --year 2026  # another year, or this one so far
#   bash year-review.sh --print --user 1     # the personal version of one Seerr user
#   bash year-review.sh --again              # post even if it was posted already
#   bash year-review.sh --year 2025          # post an older year, any time (otherwise only in January)
#
# Schedule from the User Scripts plugin, first week of January: 0 10 1-7 1 *
# Secrets go in CONF_FILE (never in this repo). Anything in CONFIG below can be
# overridden there too:
#   DISCORD_YEAR_WEBHOOK="https://discord.com/api/webhooks/..."
#   DISCORD_BOT_TOKEN="..."                  # only for PERSONAL and --user
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
CONF_FILE="${CONF_FILE:-/boot/config/plugins/user.scripts/year-review.conf}"
STATE_FILE="/boot/config/plugins/user.scripts/year-review/posted.json"
CACHE_DIR="/tmp/year-review"
LOGO_FILE="/boot/config/plugins/user.scripts/discord-status/logo.png"      # optional, square

PERSONAL=false              # true = also send everyone their own version
PERSONAL_MIN_HOURS=5        # less than this makes a dull card, so none is sent

HOST_IP="192.168.1.10"
TAUTULLI_DB="/mnt/user/appdata/tautulli/tautulli.db"
TAUTULLI_URL="http://$HOST_IP:8181"
TAUTULLI_CONFIG="/mnt/user/appdata/tautulli/config.ini"
SECTIONS="4 5"              # library ids that count: Movies and TV Shows
SEERR_URL="http://$HOST_IP:5055"
SEERR_SETTINGS="/mnt/user/appdata/seerr/settings.json"
RENDERER_CONTAINER="grafana-renderer"
RENDERER_URL="http://127.0.0.1:8082/render"
# -----------------------------------------------------------------------------

[ -f "$CONF_FILE" ] && . "$CONF_FILE"
command -v python3 >/dev/null || { echo "python3 not found"; exit 1; }
[ -r "$TAUTULLI_DB" ] || { echo "can't read $TAUTULLI_DB"; exit 1; }
mkdir -p "$CACHE_DIR"; chmod 700 "$CACHE_DIR"
exec 9> "$CACHE_DIR/lock"; flock -n 9 || { echo "already running"; exit 0; }

TAUTULLI_KEY=$(sed -n 's/^api_key *= *//p' "$TAUTULLI_CONFIG" 2>/dev/null | head -1)
SEERR_KEY=$(jq -r '.main.apiKey // empty' "$SEERR_SETTINGS" 2>/dev/null)
RENDER_TOKEN=$(docker inspect "$RENDERER_CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n 's/^AUTH_TOKEN=//p')
BRIDGE_IP=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null)
SERVER_NAME=$(hostname)
export DISCORD_YEAR_WEBHOOK DISCORD_BOT_TOKEN STATE_FILE CACHE_DIR LOGO_FILE PERSONAL PERSONAL_MIN_HOURS TAUTULLI_DB TAUTULLI_URL \
       TAUTULLI_KEY SECTIONS SEERR_URL SEERR_KEY RENDERER_URL RENDER_TOKEN BRIDGE_IP SERVER_NAME

python3 - "$@" <<'PY'
import argparse, base64, html, http.server, json, os, re, sqlite3, threading, time, urllib.error, urllib.parse, urllib.request, uuid
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from datetime import date, datetime, timedelta
from pathlib import Path

E = os.environ
CYAN, VIOLET, GOLD = "#22a7b8", "#8f6bff", "#e3a13f"          # movies, TV, both together
SEEN = 5 / 60                                 # hours before something counts as watched
DISCORD = "https://discord.com/api/v10"
AGENT = {"User-Agent": "DiscordBot (https://github.com, 1.0)"}      # urllib's default is blocked
GENRES = {"Science Fiction": "Sci-Fi", "Children": "Family", "Kids": "Family", "Musical": "Music"}      # one name for the same thing
NOT_GENRES = {"Mini-Series", "TV Movie", "Short", "Politics"}
e = lambda v: html.escape(str(v))

cli = argparse.ArgumentParser(prog="year-review.sh")
cli.add_argument("--print", action="store_true", dest="show")
cli.add_argument("--again", action="store_true")
cli.add_argument("--year", type=int)
cli.add_argument("--user", type=int, help="Seerr user id")
ARGS = cli.parse_args()
TODAY = date.today()
YEAR = ARGS.year or TODAY.year - 1
OVER = YEAR < TODAY.year
if not OVER and not ARGS.show:
    raise SystemExit(f"{YEAR} isn't over yet, --print shows it so far")
if not ARGS.show and not ARGS.year and TODAY.month != 1:        # a stray click must not post an old year
    raise SystemExit(f"{YEAR} is only posted by itself in January, --year {YEAR} posts it now")


def get(url, headers=None, timeout=60):
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers or {}), timeout=timeout) as r:
        return r.read()


def count(n, one, many=None):
    return f"{n:,} {one if n == 1 else many or one + 's'}"


def spent(hours):
    return f"{round(hours):,} h" if hours >= 9.95 else f"{hours:.1f} h" if hours >= 0.995 else f"{round(hours * 60)} min"


def day_name(d):
    return f"{d:%B} {d.day}"


# ----------------------------- what was watched ------------------------------
SQL = """
select h.id, h.reference_id, h.started, h.user_id, h.media_type as kind,
       (h.stopped - h.started - coalesce(h.paused_counter, 0)) / 3600.0 as hours, m.duration / 3600000.0 as runtime,
       h.rating_key, h.grandparent_rating_key, m.title, m.grandparent_title, m.year, m.genres
from session_history h join session_history_metadata m on m.id = h.id
where h.started >= ? and h.started < ? and h.media_type in ('movie', 'episode') and h.section_id in ({})
order by h.started
"""


class Play:
    def __init__(self, r):
        self.movie = r["kind"] == "movie"
        self.at, self.user = datetime.fromtimestamp(r["started"]), r["user_id"]
        self.hours = max(0.0, min(r["hours"], r["runtime"] or 6))
        self.first = r["id"] == r["reference_id"]       # a resumed play is linked to its first part
        self.episode = r["rating_key"]
        self.released = int(r["year"]) if str(r["year"] or "").isdigit() else 0
        self.name = r["title"] if self.movie else r["grandparent_title"] or r["title"]
        self.title = (self.movie, self.name, self.released if self.movie else 0)
        self.key = r["rating_key"] if self.movie else r["grandparent_rating_key"]
        # "War & Politics" and "War" are the same genre from two sources
        names = {g.strip() for g in re.split(r";| & ", r["genres"] or "") if g.strip()}
        self.genres = {GENRES.get(g, g) for g in names} - NOT_GENRES


sections = [int(s) for s in E["SECTIONS"].split()]
db = sqlite3.connect(f"file:{E['TAUTULLI_DB']}?mode=ro", uri=True, timeout=10)
db.row_factory = sqlite3.Row
everything = [Play(r) for r in db.execute(SQL.format(",".join("?" * len(sections))),
                                          (datetime(YEAR, 1, 1).timestamp(), datetime(YEAR + 1, 1, 1).timestamp(), *sections))]
db.close()
if not everything:
    raise SystemExit(f"nothing was watched in {YEAR}")

# Plex adds the year to a show's name at some point: "Bluey" and "Bluey (2018)" are one show,
# unless two different years share the name
short = lambda name: re.sub(r" \(\d{4}\)$", "", name)
variants = defaultdict(set)
for p in everything:
    if not p.movie and short(p.name) != p.name:
        variants[short(p.name)].add(p.name)
for p in everything:
    if not p.movie and len(variants[short(p.name)]) < 2:
        p.name = short(p.name)
        p.title = (False, p.name, 0)


class Stats:
    def __init__(self, plays, personal):
        self.personal, self.plays = personal, sum(p.first for p in plays)
        self.hours = sum(p.hours for p in plays)
        self.months = [[0.0, 0.0] for _ in range(12)]           # movies, TV
        self.clock = [[0.0] * 24 for _ in range(7)]
        titles, people = {}, defaultdict(lambda: defaultdict(float))
        days, genres, episodes, watchers = (defaultdict(float) for _ in range(4))
        binges, crowd, decades = defaultdict(lambda: defaultdict(float)), defaultdict(lambda: defaultdict(float)), defaultdict(float)
        for p in plays:
            t = titles.setdefault(p.title, {"name": p.name, "movie": p.movie, "released": p.released, "hours": 0.0, "plays": 0, "keys": []})
            t["hours"] += p.hours
            t["plays"] += p.first
            if p.key:
                t["keys"] = [p.key] + [k for k in t["keys"] if k != p.key]      # newest first, older ones may be deleted
            people[p.title][p.user] += p.hours
            watchers[p.user] += p.hours
            self.months[p.at.month - 1][not p.movie] += p.hours
            days[p.at.date()] += p.hours
            crowd[p.at.date()][p.user] += p.hours
            if p.released:
                decades[p.released // 10 * 10] += p.hours
            for g in p.genres:
                genres[g] += p.hours
            if not p.movie:
                episodes[p.episode] += p.hours
                binges[p.user, p.at.date(), p.name][p.episode] += p.hours
            at, left = p.at, p.hours
            while left > 1e-6:                                  # spread over the hours it really covered
                part = min(left, 1 - (at.minute * 60 + at.second) / 3600)
                self.clock[at.weekday()][at.hour] += part
                at, left = at + timedelta(hours=part, milliseconds=1), left - part
        for key, t in titles.items():
            t["people"] = sum(h >= SEEN for h in people[key].values())
        ranked = sorted((t for t in titles.values() if t["hours"] >= SEEN), key=lambda t: -t["hours"])
        self.movies, self.shows = [t for t in ranked if t["movie"]], [t for t in ranked if not t["movie"]]
        self.shared = sorted((t for t in ranked if t["people"] > 1), key=lambda t: (-t["people"], -t["hours"]))[:5]
        self.genres = sorted(genres.items(), key=lambda g: -g[1])[:7]
        self.decades = [(d, decades[d]) for d in range(min(decades), max(decades) + 1, 10)] if decades else []
        self.people = sum(h >= SEEN for h in watchers.values())
        self.episodes = sum(h >= SEEN for h in episodes.values())
        self.records = self.find_records(days, binges, {d: sum(h >= SEEN for h in v.values()) for d, v in crowd.items()})

    def find_records(self, days, binges, crowd):
        out = []
        # For everyone the busiest day goes by people: one player left running overnight beats any real day in hours
        best = max(days, key=days.get if self.personal else lambda d: (crowd[d], days[d]))
        most = spent(days[best]) if self.personal else count(crowd[best], "person", "people")
        out.append((most, "on the busiest day", f"{best:%A}, {day_name(best)}"))
        seen = {k: sum(h >= SEEN for h in v.values()) for k, v in binges.items()}
        top = max(seen, key=seen.get, default=None)
        if top and seen[top] > 2:
            out.append((count(seen[top], "episode"), "of one show in a day", f"{top[2]}, {day_name(top[1])}"))
        again = max(self.movies, key=lambda t: (t["plays"], t["hours"]), default=None)
        if again and again["plays"] > 2:
            out.append((count(again["plays"], "play"), "of the same movie", again["name"]))
        old = min((t for t in self.movies if t["released"] and t["hours"] >= 0.5), key=lambda t: t["released"], default=None)
        if old and old["released"] < YEAR - 20:
            out.append((old["released"], "oldest movie watched", old["name"]))
        length = ((date(YEAR, 12, 31) if OVER else TODAY) - date(YEAR, 1, 1)).days + 1
        out.append((count(sum(h >= SEEN for h in days.values()), "day"), "with something playing", f"out of {length}"))
        out.append((count(len(self.shows), "show"), f"and {count(len(self.movies), 'movie')}", f"{count(self.episodes, 'different episode')}"))
        return out


# ----------------------------- artwork ---------------------------------------
def picture(item, kind, width, height):
    for key in item["keys"][:3]:
        try:
            data = get(f"{E['TAUTULLI_URL']}/api/v2?" + urllib.parse.urlencode({
                "apikey": E["TAUTULLI_KEY"], "cmd": "pms_image_proxy", "img": f"/library/metadata/{key}/{kind}",
                "width": width, "height": height, "img_format": "jpg"}))
        except OSError:
            continue
        if data[:3] == b"\xff\xd8\xff":
            return "data:image/jpeg;base64," + base64.b64encode(data).decode()
    return ""


# ----------------------------- pages -----------------------------------------
CSS = """
*{box-sizing:border-box;margin:0}html{background:#090d1a}
body{width:1080px;padding:44px;font-family:Inter,sans-serif;color:#f3f6ff;position:relative;overflow:hidden}
body::before{content:"";position:absolute;z-index:-1;left:0;top:0;width:1080px;height:620px;background:
 radial-gradient(900px 420px at 88% -12%,#33246d99,transparent 70%),radial-gradient(800px 420px at 0% 0%,#0d4a5c88,transparent 65%)}
.row{display:flex;align-items:center}.sub{font-size:26px;color:#a3aeca}
.eyebrow{font-size:25px;font-weight:600;letter-spacing:.2em;color:#67e8f0}
h1{font-size:46px;font-weight:700;letter-spacing:-.02em;line-height:1.2;margin:6px 0 28px}
.tile{background:#0f1526;border:1px solid #1f2942;border-radius:22px;padding:26px 28px}.tile+.tile,.wall+.tile{margin-top:24px}
.head{font-size:28px;font-weight:600;margin-right:auto}
/* cover */
.bleed{padding:0}.cover{position:relative;height:800px;overflow:hidden}.posters{position:absolute;left:-70px;top:-120px;width:1240px;display:grid;grid-template-columns:repeat(8,1fr);gap:14px;transform:rotate(-7deg)}
.posters img{width:100%;aspect-ratio:2/3;object-fit:cover;border-radius:10px;display:block}
.shade{position:absolute;inset:0;background:linear-gradient(180deg,#090d1a26 0%,#090d1a73 32%,#090d1aeb 62%,#090d1a 100%)}
.front{position:absolute;left:44px;right:44px;bottom:44px}.front .eyebrow{text-shadow:0 2px 14px #090d1a}
.year{font-size:250px;font-weight:800;letter-spacing:-.055em;line-height:.86;margin:14px 0 40px -10px;text-shadow:0 8px 60px #090d1a}
.stats{display:flex;gap:72px}.stats b{display:block;font-size:78px;font-weight:700;letter-spacing:-.03em;line-height:1;margin-bottom:8px}
/* most watched */
.first{position:relative;height:500px;border-radius:22px;overflow:hidden;background:#0f1526}.first>img{width:100%;height:100%;object-fit:cover;display:block}
.first::after{content:"";position:absolute;inset:0;background:linear-gradient(180deg,transparent 30%,#090d1ad9 78%,#090d1af7 100%)}
.first>div{position:absolute;z-index:1;left:34px;right:34px;bottom:30px}.first b{display:block;font-size:60px;font-weight:750;letter-spacing:-.025em;line-height:1.2;padding-bottom:4px;margin-bottom:4px;
 display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}.first .sub{font-size:30px;color:#d5dcf0}
.wall{display:grid;gap:18px;margin-top:22px}.wall>div{min-width:0}
.wall img,.none{width:100%;aspect-ratio:2/3;object-fit:cover;border-radius:14px;display:block}
.none{background:#0f1526;border:1px solid #1f2942;padding:20px;font-size:26px;font-weight:600;line-height:1.3;display:flex;align-items:center;text-align:center;justify-content:center;overflow:hidden;overflow-wrap:anywhere}
.under{display:flex;justify-content:space-between;margin-top:12px;font-size:28px;font-weight:600}.under span:first-child{color:#a3aeca;font-weight:500}
/* genres */
.bar{display:grid;grid-template-columns:230px 1fr;align-items:center;margin-top:20px;font-size:28px}
.bar i{display:block;height:26px;border-radius:0 6px 6px 0;background:#e3a13f}.bar b{margin-left:16px;font-weight:600;white-space:nowrap}
/* months and hours */
.key{gap:10px;margin-left:28px}.key i{width:20px;height:20px;border-radius:5px}
.months{display:flex;height:300px;margin-top:6px}.month{flex:1;display:flex;flex-direction:column;align-items:center;justify-content:flex-end}
.peak{font-size:26px;font-weight:600;margin-bottom:8px;white-space:nowrap}.col{width:44px;display:flex;flex-direction:column;gap:3px;border-radius:6px 6px 0 0;overflow:hidden}
.col i{display:block;flex:none}.month .sub{margin-top:12px}
.clock{display:grid;grid-template-columns:66px repeat(24,1fr);gap:4px;margin-top:20px;align-items:center}
.clock i{aspect-ratio:1;border-radius:6px}.clock .sub{font-size:23px;white-space:nowrap}
/* records */
.facts{display:grid;grid-template-columns:1fr 1fr;gap:18px;margin-top:24px}.facts .tile{margin:0;padding:24px 28px}
.facts b{display:block;font-size:44px;font-weight:700;letter-spacing:-.02em;line-height:1.1}.facts span{display:block;font-size:26px;margin-top:6px}
.facts .sub{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
"""


def page(body, cls=""):
    return f'<!doctype html><meta charset="utf-8"><style>{CSS}</style><body class="{cls}">{body}'.encode()


def titled(eyebrow, heading):
    return f'<div class="eyebrow">{e(eyebrow)}</div><h1>{e(heading)}</h1>'


def art(item, src):
    return f'<img src="{src}">' if src else f'<div class="none">{e(item["name"])}</div>'


def wall(items, pictures, label, start):
    cells = "".join(f'<div>{art(t, src)}<div class="under"><span>{n or ""}</span><span>{e(label(t))}</span></div></div>'
                    for n, (t, src) in enumerate(zip(items, pictures), start))
    return f'<div class="wall" style="grid-template-columns:repeat({max(4, len(items))},1fr)">{cells}</div>'


def cover(s, pool):
    # Shows and movies in turn, so neither fills the wall alone
    mixed = [t for pair in zip(s.shows[:40], s.movies[:40]) for t in pair] or (s.shows + s.movies)[:40]
    posters = [p for p in pool.map(lambda t: picture(t, "thumb", 240, 360), mixed[:44]) if p][:32]
    posters = (posters * 32)[:32] if posters else []
    logo = ""
    if os.path.isfile(E["LOGO_FILE"]):
        logo = f'<img src="data:image/png;base64,{base64.b64encode(Path(E["LOGO_FILE"]).read_bytes()).decode()}" width="72" height="72" style="border-radius:50%;margin-right:20px">'
    name = f"{'YOUR' if s.personal else 'THE'} YEAR ON {E['SERVER_NAME'].upper()}{'' if OVER else ', SO FAR'}"
    stats = [(f"{round(s.hours):,}", "hours watched"), (f"{s.plays:,}", "play" if s.plays == 1 else "plays")]
    if s.personal:
        stats += [(f"{len(s.movies):,}", "movie" if len(s.movies) == 1 else "movies"), (f"{len(s.shows):,}", "show" if len(s.shows) == 1 else "shows")]
    else:
        stats += [(s.people, "person watching" if s.people == 1 else "people watching")]
    return page(f'<div class="cover"><div class="posters">{"".join(f"<img src={chr(34)}{p}{chr(34)}>" for p in posters)}</div><div class="shade"></div>'
                f'<div class="front"><div class="row">{logo}<div class="eyebrow">{e(name)}</div></div><div class="year">{YEAR}</div>'
                f'<div class="stats">{"".join(f"<div><b>{v}</b><span class=sub>{t}</span></div>" for v, t in stats)}</div></div></div>', "bleed")


def most_watched(s, pool, items, kind):
    items = items[:5]
    first, rest = items[0], items[1:]
    back = picture(first, "art", 1280, 720)
    posters = list(pool.map(lambda t: picture(t, "thumb", 480, 720), rest))
    detail = f"{spent(first['hours'])} · {count(first['plays'], 'play')}"
    return page(titled(f"{'YOUR ' if s.personal else ''}{YEAR}", f"Most watched {kind}")
                + f'<div class="first">{f"<img src={chr(34)}{back}{chr(34)}>" if back else ""}<div><b>{e(first["name"])}</b><span class="sub">{e(detail)}</span></div></div>'
                + (wall(rest, posters, lambda t: spent(t["hours"]), 2) if rest else ""))


def taste(s, pool):
    top = s.genres[0][1]
    bars = "".join(f'<div class="bar"><span>{e(g)}</span><div class="row"><i style="width:{max(4, round(h / top * 540))}px"></i><b>{spent(h)}</b></div></div>' for g, h in s.genres)
    bars = f'<div class="tile"><div class="head">Hours per genre</div>{bars}<div class="sub" style="font-size:23px;margin-top:22px">Most titles count for more than one genre.</div></div>'
    if s.personal or len(s.shared) < 3:
        most = max((h for _, h in s.decades), default=0)
        cols = "".join(f'<div class="month">{f"<div class=peak>{spent(h)}</div>" if h == most else ""}<div class="col" style="width:64px">'
                       f'<i style="height:{max(3, round(h / most * 200)) if h else 0}px;background:{GOLD}"></i></div><div class="sub">{d}s</div></div>' for d, h in s.decades)
        return page(titled(f"{'YOUR ' if s.personal else ''}{YEAR}", "Favorite genres and decades") + bars
                    + (f'<div class="tile"><div class="head">Hours by release date</div><div class="months">{cols}</div></div>' if most else ""))
    posters = list(pool.map(lambda t: picture(t, "thumb", 400, 600), s.shared))
    return page(titled(YEAR, "What the most people watched") + wall(s.shared, posters, lambda t: count(t["people"], "person", "people"), 1) + bars)


def when(s, _):
    top = max(map(sum, s.months))
    peak = next(i for i, m in enumerate(s.months) if sum(m) == top)
    months = ""
    for i, m in enumerate(s.months):
        parts = "".join(f'<i style="height:{max(3, round(h / top * 200))}px;background:{c}"></i>' for h, c in zip(m, (CYAN, VIOLET)) if h)
        label = f'<div class="peak">{spent(top)}</div>' if i == peak else ""
        months += f'<div class="month">{label}<div class="col">{parts}</div><div class="sub">{date(YEAR, i + 1, 1):%b}</div></div>'
    keys = "".join(f'<span class="row sub key"><i style="background:{c}"></i>{n}</span>' for n, c in (("Movies", CYAN), ("TV", VIOLET)))
    most = max(map(max, s.clock))
    day, hour = next((d, h) for d in range(7) for h in range(24) if s.clock[d][h] == most)
    clock_name = lambda h: f"{h % 12 or 12} {'AM' if h < 12 else 'PM'}"
    weekday = lambda d, style: f"{date(2024, 1, 1) + timedelta(days=d):{style}}"       # a Monday
    cells = ""
    for d in range(7):
        cells += f'<span class="sub">{weekday(d, "%a")}</span>'
        cells += "".join(f'<i style="background:color-mix(in oklab,#ffc861 {round(h / most * 100)}%,#2a241f)"></i>' for h in s.clock[d])
    cells += "<span></span>" + "".join(f'<span class="sub" style="grid-column:span 6">{clock_name(h)}</span>' for h in (0, 6, 12, 18))
    facts = "".join(f'<div class="tile"><b>{e(v)}</b><span>{e(t)}</span><span class="sub">{e(d)}</span></div>' for v, t, d in s.records)
    return page(titled(f"{'YOUR ' if s.personal else ''}{YEAR}", f"Busiest on {weekday(day, '%A')}s at {clock_name(hour)}")
                + f'<div class="tile"><div class="row"><span class="head">Hours of the week</span><span class="sub">brighter = more watched</span></div><div class="clock">{cells}</div></div>'
                + f'<div class="tile"><div class="row"><span class="head">Hours per month</span>{keys}</div><div class="months">{months}</div></div>'
                + f'<div class="facts">{facts}</div>')


def draw(pages):
    class Page(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            n = self.path.strip("/")
            found = n.isdigit() and int(n) < len(pages)
            self.send_response(200 if found else 404)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            if found:
                self.wfile.write(pages[int(n)])

        def log_message(self, *_):
            pass

    srv = http.server.ThreadingHTTPServer((E["BRIDGE_IP"], 0), Page)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    images = []
    try:
        for n in range(len(pages)):                     # one at a time, the renderer fails on several at once
            query = urllib.parse.urlencode({"url": f"http://{E['BRIDGE_IP']}:{srv.server_port}/{n}", "width": 1080, "height": -1,
                                            "deviceScaleFactor": 1, "timeout": 30, "encoding": "png"})
            for attempt in range(3):
                try:
                    png = get(f"{E['RENDERER_URL']}?{query}", {"X-Auth-Token": E["RENDER_TOKEN"]})
                    if png.startswith(b"\x89PNG"):
                        break
                    raise ValueError("the renderer did not return an image")
                except (OSError, ValueError) as err:
                    if attempt == 2:
                        raise SystemExit(f"drawing image {n + 1} failed, nothing posted: {err}") from None
                    time.sleep(5)
            images.append(png)
    finally:
        srv.shutdown()
    return images


def build(s):
    """The images and the message for one set of statistics."""
    listed = lambda items, f: ", ".join(f"{t['name']} ({f(t)})" for t in items[:5])
    hours = lambda t: spent(t["hours"])
    with ThreadPoolExecutor(6) as pool:
        todo = [(cover(s, pool), f"{'Your' if s.personal else 'The'} year on {E['SERVER_NAME']}, {YEAR}: {spent(s.hours)} watched, {count(s.plays, 'play')}"
                 + ("" if s.personal else f", {count(s.people, 'person', 'people')} watching"))]
        if s.shows:
            todo.append((most_watched(s, pool, s.shows, "shows"), f"Most watched shows: {listed(s.shows, hours)}"))
        if s.movies:
            todo.append((most_watched(s, pool, s.movies, "movies"), f"Most watched movies: {listed(s.movies, hours)}"))
        if s.genres:
            shared = "" if s.personal or len(s.shared) < 3 else f"Watched by the most people: {listed(s.shared, lambda t: t['people'])}. "
            todo.append((taste(s, pool), shared + "Hours per genre: " + ", ".join(f"{g} {spent(h)}" for g, h in s.genres)))
        todo.append((when(s, pool), "Hours per month, hours of the week and records. " + "; ".join(f"{v} {t} ({d})" for v, t, d in s.records)))
    images = draw([p for p, _ in todo])
    name = lambda n: f"{YEAR}-{n + 1}.png"
    parts = [{"type": 12, "items": [{"media": {"url": f"attachment://{name(n)}"}, "description": alt[:1024]}]} for n, (_, alt) in enumerate(todo)]
    if s.personal:
        parts.append({"type": 10, "content": "-# Only you were sent this."})
    payload = {"flags": 1 << 15, "allowed_mentions": {"parse": []}, "attachments": [{"id": n, "filename": name(n)} for n in range(len(images))],
               "components": [{"type": 17, "accent_color": int(CYAN[1:], 16), "components": parts}]}
    return payload, images


# ----------------------------- post ------------------------------------------
def post(url, payload, images, headers=None):
    edge = uuid.uuid4().hex
    body = f'--{edge}\r\nContent-Disposition: form-data; name="payload_json"\r\nContent-Type: application/json\r\n\r\n{json.dumps(payload)}\r\n'.encode()
    for n, png in enumerate(images):
        body += (f'--{edge}\r\nContent-Disposition: form-data; name="files[{n}]"; filename="{payload["attachments"][n]["filename"]}"\r\n'
                 f"Content-Type: image/png\r\n\r\n").encode() + png + b"\r\n"
    body += f"--{edge}--\r\n".encode()
    return send(url, body, {"Content-Type": f"multipart/form-data; boundary={edge}", **(headers or {})})["id"]


def send(url, body, headers):
    for attempt in range(3):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, data=body, headers={**AGENT, **headers}), timeout=90) as r:
                return json.load(r)
        except urllib.error.HTTPError as err:
            # Only errors where Discord surely didn't take the message, a retry must not post twice
            if attempt == 2 or err.code not in (429, 502, 503):
                raise RuntimeError(f"HTTP {err.code} {err.read()[:300].decode(errors='replace')}") from None
            time.sleep(min(float(err.headers.get("Retry-After") or 5), 30))


def seerr(path):
    return json.loads(get(f"{E['SEERR_URL']}/api/v1/{path}", {"X-Api-Key": E["SEERR_KEY"]}))


def personal(user):
    return Stats([p for p in everything if p.user == user["plexId"]], True)


def save(name, payload, images):
    folder = Path(E["CACHE_DIR"])
    for old in folder.glob(f"{name}*"):
        old.unlink()
    (folder / f"{name}.json").write_text(json.dumps(payload, indent=1, ensure_ascii=False))
    for n, png in enumerate(images, 1):
        (folder / f"{name}-{n}.png").write_bytes(png)
        print(f"{folder}/{name}-{n}.png  {len(png) // 1024} KB")


if ARGS.show:
    if ARGS.user is None:
        save("everyone", *build(Stats(everything, False)))
    else:
        found = personal(seerr(f"user/{ARGS.user}"))
        if not found.hours:
            raise SystemExit(f"Seerr user {ARGS.user} watched nothing in {YEAR}")
        save(f"user-{ARGS.user}", *build(found))
    raise SystemExit()

state_file, state = Path(E["STATE_FILE"]), {}
if state_file.is_file():
    state = json.loads(state_file.read_text())          # unreadable = stop, rather than post everything again
done = state.setdefault(str(YEAR), {"message": None, "people": {}})


def remember():
    state_file.parent.mkdir(parents=True, exist_ok=True)
    fresh = state_file.with_suffix(".new")
    fresh.write_text(json.dumps(state) + "\n")
    fresh.replace(state_file)


failed = []
if ARGS.user is None:
    if done["message"] and not ARGS.again:
        print(f"{YEAR} was already posted (message {done['message']})")
    elif not E.get("DISCORD_YEAR_WEBHOOK"):
        raise SystemExit("DISCORD_YEAR_WEBHOOK is not set in the conf file")
    else:
        try:
            done["message"] = post(E["DISCORD_YEAR_WEBHOOK"] + "?wait=true&with_components=true", *build(Stats(everything, False)))
            remember()
            print(f"{YEAR} posted, message {done['message']}")
        except (OSError, RuntimeError) as err:
            failed.append(f"the server's review: {err}")

if E["PERSONAL"] == "true" or ARGS.user is not None:
    if not E.get("DISCORD_BOT_TOKEN"):
        raise SystemExit("DISCORD_BOT_TOKEN is not set in the conf file")
    bot = {"Authorization": f"Bot {E['DISCORD_BOT_TOKEN']}"}
    ids = [ARGS.user] if ARGS.user is not None else [u["id"] for u in seerr("user?take=1000")["results"]]
    for n in ids:
        user = seerr(f"user/{n}")
        settings = user.get("settings") or {}
        discord = (settings.get("discordIds") or [settings.get("discordId")])[0]
        if str(n) in done["people"] and not ARGS.again:
            print(f"Seerr user {n}: already sent")
            continue
        if not discord or not user.get("plexId"):
            print(f"Seerr user {n}: no Discord ID or Plex account, skipped")
            continue
        own = personal(user)
        if own.hours < float(E["PERSONAL_MIN_HOURS"]):
            print(f"Seerr user {n}: watched too little, skipped")
            continue
        try:
            channel = send(f"{DISCORD}/users/@me/channels", json.dumps({"recipient_id": discord}).encode(), {"Content-Type": "application/json", **bot})["id"]
            done["people"][str(n)] = post(f"{DISCORD}/channels/{channel}/messages", *build(own), bot)
            remember()
            print(f"Seerr user {n}: sent")
        except (OSError, RuntimeError) as err:
            failed.append(f"Seerr user {n}: {err}")

if failed:
    raise SystemExit("not sent, the next run tries again:\n  " + "\n  ".join(failed))
PY

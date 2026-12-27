#!/bin/bash
# =============================================================================
# desktop-status.sh - what Plex is playing and what comes next, for the desktop widgets
#
# Asks Tautulli every 15 seconds, and Sonarr and Radarr every 20 minutes. The answers go
# in their own small InfluxDB 1.8 database, so a widget on a PC can show them without
# holding any of the keys.
#
#   status    streams  how many are playing, kbps = their total bandwidth
#             ok       1, or 0 when Tautulli did not answer
#   playing   one point per stream: title, subtitle, who, device, state, position
#   upcoming  the next episode of each show, and movies still missing: title, detail,
#             kind, at (unix time, 0 = no date yet)
#   posters   a small JPEG as base64, by id; stored when needed, not every time
#
# InfluxDB drops everything here after an hour or two: this is "now", not a history
# (plex-history.sh keeps that). InfluxDB has no login, so anything on the LAN that
# can reach it can read this too.
#
#   bash desktop-status.sh --print    # show what would be stored, write nothing
#
# Schedule from the User Scripts plugin: * * * * *
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
export TAUTULLI_URL="http://192.168.1.10:8181"
export TAUTULLI_CONFIG="/mnt/cache/appdata/tautulli/config.ini"
export SONARR_URL="http://localhost:8989"
export SONARR_CONFIG="/mnt/user/appdata/sonarr/config.xml"
export RADARR_URL="http://localhost:7878"
export RADARR_CONFIG="/mnt/user/appdata/radarr/config.xml"
export INFLUX_URL="http://127.0.0.1:8086"
export INFLUX_DB="desktop"
export KEEP="1h"
export STATE_FILE="/tmp/desktop-status.json"     # posters stored lately, last look ahead
export EVERY=15                                  # seconds between looks
export RUNS=4                                    # looks per run; 4 x 15 s fills the minute
export POSTER_AGAIN=1500                         # seconds; store a poster again before it expires
export UPCOMING_EVERY=1200                       # seconds between looks at Sonarr and Radarr
export UPCOMING_DAYS=240                         # how far ahead to look for episodes
export UPCOMING_MAX=8                            # titles to store
# -----------------------------------------------------------------------------

command -v python3 >/dev/null || { echo "python3 not found"; exit 1; }
[ -r "$TAUTULLI_CONFIG" ] || { echo "can't read $TAUTULLI_CONFIG"; exit 1; }
exec 9> /tmp/desktop-status.lock; flock -n 9 || { echo "already running"; exit 0; }

python3 - "$@" <<'PY'
import base64, hashlib, json, os, re, sys, time, urllib.error, urllib.parse, urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

E = os.environ
unknown = [a for a in sys.argv[1:] if a != "--print"]
if unknown:
    raise SystemExit(f"unknown option: {unknown[0]}")
PRINT = "--print" in sys.argv

key = re.search(r"^api_key\s*=\s*(\S+)", Path(E["TAUTULLI_CONFIG"]).read_text(), re.M)
if not key:
    raise SystemExit("no api_key in the Tautulli config")
KEY = key[1].strip('"')


def tautulli(cmd, timeout=10, **params):
    query = urllib.parse.urlencode({"apikey": KEY, "cmd": cmd, **params})
    with urllib.request.urlopen(f"{E['TAUTULLI_URL']}/api/v2?{query}", timeout=timeout) as r:
        return r.read()


def influx(path, params, body):
    url = f"{E['INFLUX_URL']}/{path}?{urllib.parse.urlencode(params)}"
    with urllib.request.urlopen(urllib.request.Request(url, data=body), timeout=10) as r:
        return r.read()


def store(lines):
    body = "\n".join(lines).encode()
    for attempt in (1, 2):
        try:
            return influx("write", {"db": E["INFLUX_DB"], "precision": "s"}, body)
        except urllib.error.HTTPError as err:
            reason = err.read().decode(errors="replace")[:300]
            if attempt == 1 and "database not found" in reason:
                influx("query", {"q": f'CREATE DATABASE "{E["INFLUX_DB"]}" WITH DURATION {E["KEEP"]} REPLICATION 1 SHARD DURATION 1h NAME "autogen"'}, b"")
                continue
            raise SystemExit(f"InfluxDB refused the data: {reason}")
        except OSError as err:
            raise SystemExit(f"InfluxDB is not answering: {err}")


def text(value):
    """A line protocol string: one line, quotes and backslashes escaped."""
    value = " ".join(str(value or "").split())
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def number(value):
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return 0


def describe(s):
    kind = s.get("media_type") or ""
    if number(s.get("live")):
        return s.get("grandparent_title") or s.get("title"), "Live TV", s.get("grandparent_thumb") or s.get("thumb")
    if kind == "episode":
        season, episode = s.get("parent_media_index"), s.get("media_index")
        code = f"S{season} E{episode}" if season and episode else ""
        return s.get("grandparent_title"), " · ".join(filter(None, (code, s.get("title")))), s.get("grandparent_thumb") or s.get("thumb")
    if kind == "track":
        artist = s.get("original_title") or s.get("grandparent_title")
        return s.get("title"), artist, s.get("parent_thumb") or s.get("thumb")
    return s.get("title"), s.get("year"), s.get("thumb")


try:
    state = json.loads(Path(E["STATE_FILE"]).read_text())
except (OSError, ValueError):
    state = {}
posters = state.get("posters", {})
looked_ahead = state.get("upcoming", 0)


def poster_lines(poster, fetch, now):
    """The picture as a line to store, unless it was stored a short while ago."""
    if not poster or now - posters.get(poster, 0) <= int(E["POSTER_AGAIN"]):
        return []
    try:
        jpg = fetch()
    except OSError:
        return []
    coded = base64.b64encode(jpg).decode()
    if jpg[:3] != b"\xff\xd8\xff" or len(coded) >= 64000:                 # InfluxDB's limit for a string
        return []
    posters[poster] = now
    return [f'posters,id={poster} jpg="{coded}" {now}']


def look():
    now = int(time.time())
    try:
        data = json.loads(tautulli("get_activity"))["response"]["data"]
        sessions = data["sessions"]
    except (OSError, ValueError, KeyError, TypeError):
        return [f"status ok=0i,streams=0i,kbps=0i {now}"]

    lines = [f"status ok=1i,streams={len(sessions)}i,kbps={number(data.get('total_bandwidth'))}i {now}"]
    for slot, s in enumerate(sessions):
        title, subtitle, art = describe(s)
        poster = hashlib.sha1(art.encode()).hexdigest()[:16] if art else ""
        lines += poster_lines(poster, lambda: tautulli("pms_image_proxy", 20, img=art, width=160, height=240, img_format="jpg"), now)
        lines.append(f"playing,slot={slot} " + ",".join((
            f"title={text(title)}", f"subtitle={text(subtitle)}", f"who={text(s.get('friendly_name'))}",
            f"device={text(s.get('player') or s.get('product'))}", f"state={text(s.get('state'))}",
            f"method={text(s.get('transcode_decision'))}", f"poster={text(poster)}",
            f"position={number(s.get('view_offset')) // 1000}i", f"length={number(s.get('duration')) // 1000}i")) + f" {now}")
    return lines


# ----------------------------- coming up --------------------------------------
def arr(app):
    """A function that asks Sonarr or Radarr for a path and returns the raw answer."""
    found = re.search(r"<ApiKey>(.+?)</ApiKey>", Path(E[f"{app}_CONFIG"]).read_text())
    if not found:
        raise ValueError(f"no ApiKey in {E[f'{app}_CONFIG']}")

    def ask(path):
        request = urllib.request.Request(f"{E[f'{app}_URL']}/api/v3/{path}", headers={"X-Api-Key": found[1]})
        with urllib.request.urlopen(request, timeout=10) as r:
            return r.read()
    return ask


def unix(value):
    return int(datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp())


def episodes(ask, now):
    day = lambda d: (datetime.fromtimestamp(now, timezone.utc) + timedelta(days=d)).strftime("%Y-%m-%dT%H:%M:%SZ")
    seen = set()
    for e in sorted(json.loads(ask(f"calendar?start={day(0)}&end={day(int(E['UPCOMING_DAYS']))}&unmonitored=false&includeSeries=true")),
                    key=lambda e: e.get("airDateUtc") or "9"):
        if e["seriesId"] in seen or not e.get("airDateUtc") or e.get("hasFile"):
            continue
        seen.add(e["seriesId"])
        season, number = e["seasonNumber"], e["episodeNumber"]
        if number == 1 and season:
            detail = "Series premiere" if season == 1 else f"Season {season} premiere"
        elif e.get("finaleType") in ("season", "series"):
            detail = f"S{season} E{number} · {e['finaleType'].capitalize()} finale"
        else:
            name = e.get("title") or ""
            detail = " · ".join(filter(None, (f"S{season} E{number}", "" if name in ("TBA", "TBD") else name)))
        yield {"kind": "tv", "title": e["series"]["title"], "detail": detail, "at": unix(e["airDateUtc"]), "id": e["seriesId"]}


def movies(ask, now):
    for m in json.loads(ask("wanted/missing?page=1&pageSize=200&monitored=true"))["records"]:
        dates = {name: unix(m[field]) for name, field in (("Digital release", "digitalRelease"), ("Disc release", "physicalRelease"),
                                                          ("In theaters", "inCinemas")) if m.get(field)}
        home = [(at, name) for name, at in dates.items() if name != "In theaters" and at > now]
        out = any(at <= now for name, at in dates.items() if name != "In theaters")
        if home:
            at, detail = min(home)
        elif out:
            continue                    # already released, so it is being searched for, not awaited
        elif dates.get("In theaters", 0) > now:
            at, detail = dates["In theaters"], "In theaters"
        else:
            at, detail = 0, "In theaters now" if dates else "Announced"
        yield {"kind": "movie", "title": m["title"], "detail": detail, "at": at, "id": m["id"]}


def look_ahead():
    now, found, asks = int(time.time()), [], {}
    for app, source in (("SONARR", episodes), ("RADARR", movies)):
        asks[app] = arr(app)
        found += [{**item, "app": app} for item in source(asks[app], now)]
    found.sort(key=lambda i: (i["at"] == 0, i["at"], i["title"]))
    lines = []
    for slot, i in enumerate(found[:int(E["UPCOMING_MAX"])]):
        poster = hashlib.sha1(f"{i['app']}{i['id']}{i['title']}".encode()).hexdigest()[:16]
        lines += poster_lines(poster, lambda: asks[i["app"]](f"mediacover/{i['id']}/poster-250.jpg"), now)
        lines.append(f"upcoming,slot={slot} kind={text(i['kind'])},title={text(i['title'])},detail={text(i['detail'])},"
                     f"poster={text(poster)},at={i['at']}i {now}")
    return lines


if PRINT:
    for line in look() + look_ahead():
        print(re.sub(r'jpg="(.{12}).*"', lambda m: f'jpg="{m[1]}..." ({len(m[0])} characters)', line))
    sys.exit()

def save():
    Path(E["STATE_FILE"]).write_text(json.dumps({"upcoming": looked_ahead, "posters": {k: t for k, t in posters.items() if time.time() - t < 7200}}))


start = time.time()
for turn in range(int(E["RUNS"])):
    time.sleep(max(0, start + turn * int(E["EVERY"]) - time.time()))
    lines = look()
    store(lines)
    save()

# Last, so a slow answer from Sonarr or Radarr never delays what is playing
if time.time() - looked_ahead >= int(E["UPCOMING_EVERY"]):
    try:
        ahead = look_ahead()
    except (OSError, ValueError, KeyError, TypeError) as err:
        print(f"nothing new about what comes next: {err}")               # the next run tries again
    else:
        if ahead:
            store(ahead)
        looked_ahead = int(time.time())
        save()
print("last: " + lines[0])
PY

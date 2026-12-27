#!/bin/bash
# =============================================================================
# desktop-status.sh - what Plex is playing right now, for the desktop widgets
#
# Asks Tautulli every 15 seconds and stores the answer in its own small InfluxDB 1.8
# database, so a widget on a PC can show it without holding a Plex or Tautulli key.
#
#   status    streams  how many are playing, kbps = their total bandwidth
#             ok       1, or 0 when Tautulli did not answer
#   playing   one point per stream: title, subtitle, who, device, state, position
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
export INFLUX_URL="http://127.0.0.1:8086"
export INFLUX_DB="desktop"
export KEEP="1h"
export STATE_FILE="/tmp/desktop-status.json"     # posters stored lately
export EVERY=15                                  # seconds between looks
export RUNS=4                                    # looks per run; 4 x 15 s fills the minute
export POSTER_AGAIN=1500                         # seconds; store a poster again before it expires
# -----------------------------------------------------------------------------

command -v python3 >/dev/null || { echo "python3 not found"; exit 1; }
[ -r "$TAUTULLI_CONFIG" ] || { echo "can't read $TAUTULLI_CONFIG"; exit 1; }
exec 9> /tmp/desktop-status.lock; flock -n 9 || { echo "already running"; exit 0; }

python3 - "$@" <<'PY'
import base64, hashlib, json, os, re, sys, time, urllib.error, urllib.parse, urllib.request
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
    posters = json.loads(Path(E["STATE_FILE"]).read_text())
except (OSError, ValueError):
    posters = {}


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
        if poster and now - posters.get(poster, 0) > int(E["POSTER_AGAIN"]):
            try:
                jpg = tautulli("pms_image_proxy", 20, img=art, width=160, height=240, img_format="jpg")
            except OSError:
                jpg = b""
            coded = base64.b64encode(jpg).decode()
            if jpg[:3] == b"\xff\xd8\xff" and len(coded) < 64000:       # InfluxDB's limit for a string
                lines.append(f'posters,id={poster} jpg="{coded}" {now}')
                posters[poster] = now
        lines.append(f"playing,slot={slot} " + ",".join((
            f"title={text(title)}", f"subtitle={text(subtitle)}", f"who={text(s.get('friendly_name'))}",
            f"device={text(s.get('player') or s.get('product'))}", f"state={text(s.get('state'))}",
            f"method={text(s.get('transcode_decision'))}", f"poster={text(poster)}",
            f"position={number(s.get('view_offset')) // 1000}i", f"length={number(s.get('duration')) // 1000}i")) + f" {now}")
    return lines


if PRINT:
    for line in look():
        print(re.sub(r'jpg="(.{12}).*"', lambda m: f'jpg="{m[1]}..." ({len(m[0])} characters)', line))
    sys.exit()

start = time.time()
for turn in range(int(E["RUNS"])):
    time.sleep(max(0, start + turn * int(E["EVERY"]) - time.time()))
    lines = look()
    store(lines)
    Path(E["STATE_FILE"]).write_text(json.dumps({k: t for k, t in posters.items() if time.time() - t < 7200}))
print("last: " + lines[0])
PY

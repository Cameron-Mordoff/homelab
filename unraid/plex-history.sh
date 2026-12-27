#!/bin/bash
# =============================================================================
# plex-history.sh - copy Tautulli's play history into InfluxDB for Grafana
#
# Tautulli keeps every play since it was installed, but Grafana can't read it.
# This copies plays into their own InfluxDB 1.8 database, one point per play
# session, with everything worth grouping by as a tag: who, what, year, weekday,
# hour, device, quality, transcoding, home or away. IP addresses are not copied.
#
# Tautulli's database is only ever read. Each run adds the plays that are new
# since the last one, so a missed run catches up by itself, and the InfluxDB
# copy can be deleted and rebuilt at any time.
#
# Watch time is capped at the runtime of the video. A stuck or forgotten player
# can stay "playing" for days, which otherwise adds over a thousand fake hours.
#
# Home or away is decided by the address, not only by Plex's own label. Plex calls
# home devices remote whenever its "LAN Networks" setting doesn't match the network.
#
# A renamed user or an edited history only shows up after --rebuild.
#
#   bash plex-history.sh --print      # say what would be copied, write nothing
#   bash plex-history.sh --rebuild    # empty the InfluxDB copy and load it all again
#
# Schedule from the User Scripts plugin: */15 * * * *
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
export TAUTULLI_DB="/mnt/user/appdata/tautulli/tautulli.db"
export INFLUX_URL="http://127.0.0.1:8086"
export INFLUX_DB="plex"
export MAX_HOURS=6          # cap for a play whose runtime is unknown
# -----------------------------------------------------------------------------

command -v python3 >/dev/null || { echo "python3 not found"; exit 1; }
[ -r "$TAUTULLI_DB" ] || { echo "can't read $TAUTULLI_DB"; exit 1; }
exec 9> /tmp/plex-history.lock; flock -n 9 || { echo "already running"; exit 0; }

python3 - "$@" <<'PY'
import ipaddress, json, os, sqlite3, sys, urllib.error, urllib.parse, urllib.request
from datetime import datetime

E = os.environ
DB, BATCH = E["INFLUX_DB"], 4000
unknown = [a for a in sys.argv[1:] if a not in ("--print", "--rebuild")]
if unknown:
    raise SystemExit(f"unknown option: {unknown[0]}")
PRINT, REBUILD = "--print" in sys.argv, "--rebuild" in sys.argv

TYPES = {"movie": "Movies", "episode": "TV", "track": "Music"}
METHODS = {"direct play": "Direct play", "copy": "Direct stream", "transcode": "Transcode"}
QUALITY = {"4k": "4K", "1080p": "1080p", "1080i": "1080p", "720p": "720p", "576p": "SD", "480p": "SD", "sd": "SD"}

# 172.16.0.0/12 is left out on purpose: that is Docker, where a reverse proxy hides remote viewers
HOME = [ipaddress.ip_network(n) for n in ("192.168.0.0/16", "10.0.0.0/8")]

SQL = """
select h.id, h.reference_id, h.started,
       (h.stopped - h.started - coalesce(h.paused_counter, 0)) / 3600.0 as hours,
       coalesce(nullif(u.friendly_name, ''), h.user) as person,
       h.platform, h.location, h.ip_address, m.media_type, m.title, m.grandparent_title, m.year, m.genres,
       m.duration / 3600000.0 as runtime, i.transcode_decision, i.video_full_resolution
from session_history h
join session_history_metadata m on m.id = h.id
join session_history_media_info i on i.id = h.id
left join users u on u.user_id = h.user_id
where h.id > ? order by h.id
"""


def request(path, params, body=None):
    url = f"{E['INFLUX_URL']}/{path}?{urllib.parse.urlencode(params)}"
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data=body), timeout=30) as r:
            return r.read()
    except urllib.error.HTTPError as err:
        raise SystemExit(f"InfluxDB refused {path}: {err.read().decode(errors='replace')[:300]}")
    except OSError as err:
        raise SystemExit(f"InfluxDB is not answering: {err}")


def query(q, change=False):
    # InfluxDB wants a POST for anything that changes data
    result = json.loads(request("query", {"db": DB, "q": q}, b"" if change else None))["results"][0]
    if "error" in result:
        if "database not found" in result["error"]:
            return []
        raise SystemExit(f"InfluxDB: {result['error']}")
    return result.get("series", [])


def tag(value):
    text = " ".join(str(value or "Unknown").split()).rstrip("\\") or "Unknown"
    return text.replace(",", "\\,").replace("=", "\\=").replace(" ", "\\ ")


def string(value):
    return '"' + " ".join(str(value or "").split()).replace("\\", "\\\\").replace('"', '\\"') + '"'


def at_home(r):
    if r["location"] == "lan":
        return True
    try:
        address = ipaddress.ip_address(r["ip_address"] or "")
    except ValueError:
        return False
    return any(address in n for n in HOME)


def points(r):
    when = datetime.fromtimestamp(r["started"])
    limit = r["runtime"] if r["runtime"] else float(E["MAX_HOURS"])
    hours = max(0.0, min(r["hours"], limit))
    kind = TYPES.get(r["media_type"], "Other")
    title = r["title"] if kind == "Movies" else r["grandparent_title"] or r["title"]
    year = int(r["year"]) if str(r["year"] or "").isdigit() else 0
    # The play ID as nanoseconds keeps two plays from the same second apart
    stamp = r["started"] * 10**9 + r["id"]
    who = {"person": r["person"], "type": kind, "year": when.year}
    tags = {**who, "title": title, "weekday": when.isoweekday(), "hour": f"{when.hour:02d}", "device": r["platform"],
            "method": METHODS.get(r["transcode_decision"], "Unknown"),
            "quality": QUALITY.get(str(r["video_full_resolution"] or "").lower(), "Other"),
            "place": "Home" if at_home(r) else "Away", "decade": f"{year // 10 * 10}s" if year else "Unknown"}
    # Tautulli links a resumed play to its first part, so only the first part counts as a play
    fields = f'hours={hours:.5f},plays={int(r["id"] == r["reference_id"])}i,id={r["id"]}i,what={string(title)},who={string(r["person"])}'
    pack = lambda t: ",".join(f"{k}={tag(v)}" for k, v in t.items())
    yield f"plays,{pack(tags)} {fields} {stamp}"
    for genre in sorted({g.strip() for g in (r["genres"] or "").split(";") if g.strip()}):
        yield f"genres,{pack({**who, 'genre': genre})} hours={hours:.5f} {stamp}"


if REBUILD:
    last = 0
else:
    found = query('SELECT max("id") FROM "plays"')
    last = int(found[0]["values"][0][1]) if found else 0

con = sqlite3.connect(f"file:{E['TAUTULLI_DB']}?mode=ro", uri=True, timeout=10)
con.row_factory = sqlite3.Row
rows = con.execute(SQL, (last,)).fetchall()
con.close()

if PRINT:
    lines = [p for r in rows for p in points(r)]
    print(f"would copy {len(rows)} plays after #{last} as {len(lines)} points")
    print("\n".join(lines[-4:]))
    sys.exit()

query(f'CREATE DATABASE "{DB}" WITH DURATION INF REPLICATION 1 SHARD DURATION 52w NAME "autogen"', change=True)
if REBUILD:
    for name in ("plays", "genres"):
        query(f'DROP MEASUREMENT "{name}"', change=True)

# In order of ID, so a run that is cut off carries on from the last batch written
for n in range(0, len(rows), BATCH):
    body = "\n".join(p for r in rows[n:n + BATCH] for p in points(r))
    request("write", {"db": DB, "precision": "ns"}, body.encode())
print(f"{datetime.now():%F %T} copied {len(rows)} new plays after #{last}")
PY

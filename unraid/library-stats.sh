#!/bin/bash
# =============================================================================
# library-stats.sh - how the movie and TV library grew, for Grafana
#
# Reads Radarr, Sonarr, Plex and Tautulli once a day and stores the result in its
# own InfluxDB 1.8 database. It changes nothing in any of them.
#
#   totals   one point per day and kind: files, titles, size, minutes
#   items    one point per movie or episode in the library today, placed on the
#            day it arrived; rewritten on every run
#
# Radarr and Sonarr can't say when something really arrived: importing a library
# again gives every file a new date. So each file gets the earliest date there is
# proof of: Radarr or Sonarr, Plex's "added" date, or the first time it was played.
#
# The first run fills in "totals" back to START from what is in the library now, so
# anything deleted before that day is missing. From then on each day is measured,
# and deletions show as a drop. --rebuild guesses the past again and loses those.
#
#   bash library-stats.sh --print      # show the result, write nothing
#   bash library-stats.sh --rebuild    # start "totals" over
#
# Schedule from the User Scripts plugin: 30 5 * * *
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
HOST_IP="192.168.1.10"
export APPDATA="/mnt/user/appdata"
export RADARR="radarr|http://$HOST_IP:7878|Movies
radarr-4k|http://$HOST_IP:7879|Movies 4K"        # appdata folder | address | name on the charts
export SONARR="sonarr|http://$HOST_IP:8989|TV"
export PLEX_URL="http://$HOST_IP:32400"           # local requests need no token
export MOVIE_SECTION=4 TV_SECTION=5
export TAUTULLI_DB="$APPDATA/tautulli/tautulli.db"
export INFLUX_URL="http://127.0.0.1:8086"
export INFLUX_DB="library"
export START="2018-08-01"                         # anything older counts as here from the start
# -----------------------------------------------------------------------------

command -v python3 >/dev/null || { echo "python3 not found"; exit 1; }
exec 9> /tmp/library-stats.lock; flock -n 9 || { echo "already running"; exit 0; }

python3 - "$@" <<'PY'
import json, os, re, sqlite3, sys, time, urllib.error, urllib.parse, urllib.request
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from datetime import date, datetime, timedelta
from pathlib import Path

E = os.environ
unknown = [a for a in sys.argv[1:] if a not in ("--print", "--rebuild")]
if unknown:
    raise SystemExit(f"unknown option: {unknown[0]}")
PRINT, REBUILD = "--print" in sys.argv, "--rebuild" in sys.argv
NOW, START = time.time(), datetime.fromisoformat(E["START"]).timestamp()
CODECS = {"x265": "HEVC", "h265": "HEVC", "hevc": "HEVC", "x264": "H.264", "h264": "H.264", "avc": "H.264", "av1": "AV1"}

# ---------------------------------------------------------------- helpers


def get(url, headers=None):
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers={"Accept": "application/json", **(headers or {})}), timeout=60) as r:
            return json.load(r)
    except (OSError, ValueError) as err:
        raise SystemExit(f"{urllib.parse.urlsplit(url).netloc} did not answer: {err}")


def arr(line):
    folder, address, kind = line.strip().split("|")
    key = re.search(r"<ApiKey>(\w+)</ApiKey>", Path(E["APPDATA"], folder, "config.xml").read_text())[1]
    return kind, lambda path: get(f"{address}/api/v3/{path}", {"X-Api-Key": key})


def when(text):
    return datetime.fromisoformat(re.sub(r"\.\d+", "", text).replace("Z", "+00:00")).timestamp() if text else None


def minutes(info):
    seconds = 0
    for part in ((info or {}).get("runTime") or "0").split(":"):
        seconds = seconds * 60 + float(part)
    return seconds / 60


name = lambda path: path.replace("\\", "/").rsplit("/", 1)[-1].lower()
plain = lambda text: re.sub(r"[^a-z0-9]", "", (text or "").lower())
decade = lambda year: f"{year // 10 * 10}s" if year else "Unknown"
codec = lambda info: CODECS.get(((info or {}).get("videoCodec") or "").lower(), "Other")


def quality(file):
    height = file["quality"]["quality"].get("resolution") or 0
    return {2160: "4K", 1080: "1080p", 720: "720p"}.get(height, "SD")


# ---------------------------------------------------------------- Plex and Tautulli: older dates, and what was played

plex = {}
for section, extra in ((E["MOVIE_SECTION"], ""), (E["TV_SECTION"], "?type=4")):
    for item in get(f"{E['PLEX_URL']}/library/sections/{section}/all{extra}")["MediaContainer"].get("Metadata", []):
        for media in item.get("Media", []):
            for part in media.get("Part", []):
                plex[name(part["file"])] = item


def episode(show, season, number, title):
    """An episode is known by its number and by its title, because shows get renumbered."""
    names = [(plain(show), str(season), str(number))]
    if not re.fullmatch(r"(episode|part|chapter)?\W*\d*|tba", (title or "").lower()):
        names.append((plain(show), "title", plain(title)))
    return names


con = sqlite3.connect(f"file:{E['TAUTULLI_DB']}?mode=ro", uri=True, timeout=10)
first_play = {}
# Plex IDs change when a library is imported again, so older plays are matched by name as well
for key, started, kind, title, show, season, number, year in con.execute("""
        select h.rating_key, min(h.started), m.media_type, m.title, m.grandparent_title, m.parent_media_index, m.media_index, m.year
        from session_history h join session_history_metadata m on m.id = h.id where m.media_type in ('movie', 'episode')
        group by h.rating_key, m.media_type, m.title, m.grandparent_title, m.parent_media_index, m.media_index, m.year"""):
    names = [(plain(title), str(year))] if kind == "movie" else episode(show, season, number, title)
    for k in (str(key), *names):
        first_play[k] = min(started, first_play.get(k, started))
con.close()


def evidence(filename):
    """Plex's added date and the first play of a file, and whether anyone ever played it."""
    item = plex.get(name(filename))
    if not item:
        return [], "Unknown"
    if item["type"] == "movie":
        names = [(plain(item["title"]), str(item.get("year")))]
    else:
        names = episode(item.get("grandparentTitle"), item.get("parentIndex"), item.get("index"), item["title"])
    plays = [first_play[k] for k in (str(item["ratingKey"]), *names) if k in first_play]
    return [item.get("addedAt"), *plays], "Played" if plays else "Never played"


def arrived(dates):
    dates = [d for d in dates if d and d <= NOW]
    return max(START, min(dates)) if dates else NOW


# ---------------------------------------------------------------- Radarr and Sonarr

items = []


def keep(kind, title, year, file, dates):
    older, played = evidence(file["relativePath"])
    at = int(arrived([*dates, *older]))
    items.append({"kind": kind, "title": title, "decade": decade(year), "quality": quality(file), "codec": codec(file.get("mediaInfo")),
                  "played": played, "at": at, "year": date.fromtimestamp(at).year, "size": file["size"], "minutes": minutes(file.get("mediaInfo"))})


for line in E["RADARR"].splitlines():
    kind, api = arr(line)
    imported = {}
    for event in api("history/since?date=2000-01-01&eventType=downloadFolderImported"):
        imported[event["movieId"]] = min(when(event["date"]), imported.get(event["movieId"], NOW))
    for movie in api("movie"):
        if not movie.get("hasFile"):
            continue
        added, file = when(movie["added"]), movie["movieFile"]
        released = [when(movie[k]) for k in ("digitalRelease", "physicalRelease") if movie.get(k)]
        if not released and movie.get("inCinemas"):
            released = [when(movie["inCinemas"]) + 90 * 86400]
        # A movie that was already out arrives when it is added. One that wasn't arrives with its first import.
        out = not released or min(released) <= added
        keep(kind, f"{movie['title']} ({movie.get('year')})", movie.get("year"), file, [when(file["dateAdded"]), imported.get(movie["id"]), added if out else None])

for line in E["SONARR"].splitlines():
    kind, api = arr(line)
    shows = [s for s in api("series") if s["statistics"]["episodeFileCount"]]
    with ThreadPoolExecutor(4) as pool:
        for show, files in zip(shows, pool.map(lambda s: api(f"episodefile?seriesId={s['id']}"), shows)):
            for file in files:
                keep(kind, show["title"], show.get("year"), file, [when(file["dateAdded"])])

kinds = [line.strip().split("|")[2] for line in (E["RADARR"] + "\n" + E["SONARR"]).splitlines()]
missing = [k for k in kinds if not any(i["kind"] == k for i in items)]
if missing:
    raise SystemExit(f"nothing found for {', '.join(missing)}, so nothing was changed")

# ---------------------------------------------------------------- totals per day

items.sort(key=lambda i: i["at"])
today = date.today()
days = defaultdict(list)
for i in items:
    days[date.fromtimestamp(i["at"])].append(i)


def totals():
    sums = {k: {"files": 0, "size": 0, "minutes": 0.0, "titles": set()} for k in kinds}
    day = date.fromtimestamp(START)
    while day <= today:
        for i in days.get(day, []):
            s = sums[i["kind"]]
            s["files"] += 1
            s["size"] += i["size"]
            s["minutes"] += i["minutes"]
            s["titles"].add(i["title"])
        for k, s in sums.items():
            yield day, k, s["files"], len(s["titles"]), s["size"], s["minutes"]
        day += timedelta(days=1)


history = list(totals())

if PRINT:
    for k in kinds:
        mine = [i for i in items if i["kind"] == k]
        states = {p: sum(i["played"] == p for i in mine) for p in ("Played", "Never played", "Unknown")}
        print(f"{k}: {len(mine)} files, {len({i['title'] for i in mine})} titles, {sum(i['size'] for i in mine) / 1e12:.2f} TB, {sum(i['minutes'] for i in mine) / 1440:.0f} days, {states}")
        big = sorted(((len([1 for i in v if i['kind'] == k]), str(d)) for d, v in days.items()), reverse=True)[:4]
        print("   at each year end, TB: " + "  ".join(f"{d.year}: {size / 1e12:.2f}" for d, kind, _, _, size, _ in history if kind == k and (d.month, d.day) == (12, 31) or kind == k and d == today))
        print("   busiest days: " + "  ".join(f"{d}: {n}" for n, d in big if n))
    sys.exit()

# ---------------------------------------------------------------- InfluxDB


def influx(path, params, body):
    url = f"{E['INFLUX_URL']}/{path}?{urllib.parse.urlencode({'db': E['INFLUX_DB'], **params})}"
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data=body), timeout=60) as r:
            return r.read()
    except urllib.error.HTTPError as err:
        raise SystemExit(f"InfluxDB refused {path}: {err.read().decode(errors='replace')[:300]}")
    except OSError as err:
        raise SystemExit(f"InfluxDB is not answering: {err}")


def query(q):
    result = json.loads(influx("query", {"q": q}, b""))["results"][0]
    if "error" in result:
        raise SystemExit(f"InfluxDB: {result['error']}")
    return result.get("series", [])


def write(lines):
    for n in range(0, len(lines), 4000):
        influx("write", {"precision": "ns"}, "\n".join(lines[n:n + 4000]).encode())


tag = lambda v: str(v or "Unknown").replace("\\", "").replace(",", "\\,").replace("=", "\\=").replace(" ", "\\ ")
stamp = lambda day: int(datetime(day.year, day.month, day.day).timestamp()) * 10**9

query(f'CREATE DATABASE "{E["INFLUX_DB"]}" WITH DURATION INF REPLICATION 1 SHARD DURATION 52w NAME "autogen"')
first_run = REBUILD or not query('SELECT last("files") FROM "totals"')
if REBUILD:
    query('DROP MEASUREMENT "totals"')
write([f"totals,kind={tag(k)} files={files}i,titles={titles}i,size={size}i,minutes={mins:.1f} {stamp(day)}"
       for day, k, files, titles, size, mins in history if first_run or day == today])

# The library changes every day, so the list of files is replaced as a whole
query('DROP MEASUREMENT "items"')
write([f"items,{','.join(f'{t}={tag(i[t])}' for t in ('kind', 'title', 'decade', 'quality', 'codec', 'played', 'year'))} "
       f"size={i['size']}i,minutes={i['minutes']:.1f},files=1i {i['at'] * 10**9 + n}" for n, i in enumerate(items)])
print(f"{datetime.now():%F %T} stored {len(items)} files" + (f" and {len(history)} daily totals" if first_run else ""))
PY

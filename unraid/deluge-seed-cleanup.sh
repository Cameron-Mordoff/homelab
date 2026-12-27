#!/bin/bash
# =============================================================================
# deluge-seed-cleanup.sh - remove torrents that have met their tracker's seed time
#
# Private trackers want a minimum seed time (TorrentLeech: 8 days), after which
# the torrent is just sitting in Deluge. Neither Deluge (ratio-only queue rules)
# nor Radarr/Sonarr (seed-time removal isn't supported for Deluge) clean these up.
#
# A torrent is removed WITH its data only when ALL of these hold:
#   - its tracker matches TRACKER_RE
#   - it has finished and has seeded >= MIN_SEED_DAYS (Deluge's own seeding
#     time - only counts time actually seeding, so it errs on the long side)
#   - it carries an arr label (ARR_LABELS) - unlabeled = manual grab, never touched
#   - every video file over 50 MB has a hardlink elsewhere (st_nlink > 1), i.e.
#     Radarr/Sonarr imported it. Removing the data then only drops the torrent's
#     copy of the link; the library file stays.
# Anything that passes the seed time but is NOT imported (RAR'd release, failed
# import, ...) is left alone and reported to Discord once.
#
# The Discord cards use the title and poster Radarr/Sonarr know the torrent by,
# or the release name when they don't answer.
#
# VPN OUTAGES: Deluge keeps counting seeding time while the VPN is down, but
# the tracker sees none of it. Each run records whether VPN_CONTAINER is healthy
# in OUTAGE_FILE; time inside an outage window is not credited. An outage is
# assumed to start right after the last healthy run (errs toward keeping).
# A window can be added by hand: {"start": <epoch>, "end": <epoch|null>}.
#
# DRY_RUN defaults to true here; the live switch is DRY_RUN=false in CONF_FILE.
#
# Discord webhook goes in CONF_FILE (never in this repo):
#   DISCORD_SEED_WEBHOOK="https://discord.com/api/webhooks/..."
# Schedule from the User Scripts plugin: custom cron "40 6 * * *".
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
DELUGE_CONTAINER="binhex-deluge"
TRACKER_RE='torrentleech\.org|tleechreload\.org'
MIN_SEED_DAYS="${MIN_SEED_DAYS:-8}"
ARR_LABELS="radarr,radarr-4k,tv-sonarr"
MAX_ACTIONS=25              # removals per run (circuit breaker)

DRY_RUN="${DRY_RUN:-true}"  # true = decide + post to Discord, change nothing

CONF_FILE="/boot/config/plugins/user.scripts/deluge-seed-cleanup.conf"
STATE_FILE="/mnt/user/appdata/deluge-seed-cleanup/notified.json"
VPN_CONTAINER="gluetun"     # "" = don't track VPN outages
OUTAGE_FILE="/mnt/user/appdata/deluge-seed-cleanup/vpn-outages.json"
# label|name|url|config.xml (for the API key), one per line: titles and posters on the cards
APPS="radarr|Radarr|http://localhost:7878|/mnt/user/appdata/radarr/config.xml
radarr-4k|Radarr 4K|http://localhost:7879|/mnt/user/appdata/radarr-4k/config.xml
tv-sonarr|Sonarr|http://localhost:8989|/mnt/user/appdata/sonarr/config.xml"
HC_KEY_FILE="/boot/config/plugins/user.scripts/healthchecks.key"
HC_SLUG="deluge-seed-cleanup"
# -----------------------------------------------------------------------------

set -uo pipefail

log() { echo "[$(date '+%F %T')] $*"; }
hc()  { [[ -r "$HC_KEY_FILE" ]] || return 0
        curl -fsS -m 10 --retry 3 -o /dev/null "https://hc-ping.com/$(<"$HC_KEY_FILE")/$HC_SLUG$1?create=1" || true; }

command -v jq >/dev/null || { log "FATAL: jq not found"; hc /fail; exit 1; }
DISCORD_SEED_WEBHOOK=""
# shellcheck source=/dev/null
[[ -r "$CONF_FILE" ]] && . "$CONF_FILE"

log "===== Run start (DRY_RUN=$DRY_RUN, MIN_SEED_DAYS=$MIN_SEED_DAYS) ====="

# VPN outage ledger: {"last_up": epoch, "windows": [{"start": epoch, "end": epoch|null}]}
OUTAGES='[]'
if [[ -n "$VPN_CONTAINER" ]]; then
    mkdir -p "$(dirname "$OUTAGE_FILE")"
    O=$(jq -c '.windows //= [] | .' "$OUTAGE_FILE" 2>/dev/null) || O='{"last_up":null,"windows":[]}'
    NOW=$(date +%s)
    VPN_STATE=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
                  "$VPN_CONTAINER" 2>/dev/null) || VPN_STATE=missing
    OPEN=$(jq '(.windows | length > 0) and (.windows[-1].end == null)' <<<"$O")
    if [[ "$VPN_STATE" == healthy ]]; then
        if [[ "$OPEN" == true ]]; then
            O=$(jq -c --argjson n "$NOW" '.windows[-1].end = $n' <<<"$O")
            log "VPN healthy again - outage window closed"
        fi
        O=$(jq -c --argjson n "$NOW" '.last_up = $n' <<<"$O")
    else
        [[ "$OPEN" == true ]] || O=$(jq -c --argjson n "$NOW" '.windows += [{start: (.last_up // $n), end: null}]' <<<"$O")
        log "VPN container '$VPN_CONTAINER' is $VPN_STATE - seeding time during the outage is not credited"
    fi
    echo "$O" > "$OUTAGE_FILE"
    OUTAGES=$(jq -c .windows <<<"$O")
fi

# The Deluge client library lives in the container, so the decision + removal
# runs there. It prints one JSON object per candidate torrent.
OUT=$(docker exec -i \
        -e TRACKER_RE="$TRACKER_RE" -e MIN_SEED_DAYS="$MIN_SEED_DAYS" -e ARR_LABELS="$ARR_LABELS" \
        -e MAX_ACTIONS="$MAX_ACTIONS" -e DRY_RUN="$DRY_RUN" -e OUTAGES="$OUTAGES" \
        "$DELUGE_CONTAINER" python3 - <<'PY'
import json, os, re, sys, time
from deluge.ui.client import client
from twisted.internet import reactor, defer

TRACKER = re.compile(os.environ["TRACKER_RE"], re.I)
MIN_SECS = float(os.environ["MIN_SEED_DAYS"]) * 86400
LABELS = set(os.environ["ARR_LABELS"].split(","))
MAX_ACTIONS = int(os.environ["MAX_ACTIONS"])
DRY = os.environ["DRY_RUN"] == "true"
VIDEO = re.compile(r"\.(mkv|mp4|avi|m2ts|ts|wmv|mov)$", re.I)
FIELDS = ["name", "tracker_host", "seeding_time", "is_finished", "label", "save_path", "files",
          "total_size", "total_uploaded"]

OUTAGES = json.loads(os.environ.get("OUTAGES") or "[]")

def credited(seed):
    """Seeding seconds minus any overlap with a VPN outage window."""
    now = time.time()
    fin = now - seed
    for w in OUTAGES:
        end = w.get("end") or now
        seed -= max(0.0, min(end, now) - max(w["start"], fin))
    return seed

def emit(**kw):
    print(json.dumps(kw), flush=True)

def imported(s):
    """(ok, why) - every video file > 50 MB is hardlinked elsewhere."""
    vids = [f for f in s["files"] if VIDEO.search(f["path"]) and f["size"] > 50e6
            and "sample" not in f["path"].lower()]
    if not vids:
        return False, "no video files (RAR'd or extras-only release?)"
    for f in vids:
        p = os.path.join(s["save_path"], f["path"])
        try:
            if os.stat(p).st_nlink < 2:
                return False, "not hardlinked into the library: " + f["path"]
        except FileNotFoundError:
            return False, "file missing on disk: " + f["path"]
    return True, ""

@defer.inlineCallbacks
def main():
    try:
        user, pw = open("/config/auth").readline().strip().split(":")[:2]
        yield client.connect("127.0.0.1", 58846, user, pw)
        torrents = yield client.core.get_torrents_status({}, FIELDS)
        actions = 0
        for h, s in sorted(torrents.items(), key=lambda x: -x[1]["seeding_time"]):
            if not TRACKER.search(s["tracker_host"] or "") or not s["is_finished"]:
                continue
            seed = credited(s["seeding_time"])
            if seed < MIN_SECS:
                continue
            base = dict(hash=h, name=s["name"], days=round(seed / 86400, 1), label=s["label"],
                        size=s["total_size"], uploaded=s["total_uploaded"])
            if s["label"] not in LABELS:
                emit(action="skip", why="no arr label (manual grab)", **base); continue
            ok, why = imported(s)
            if not ok:
                emit(action="notify", why=why, **base); continue
            if actions >= MAX_ACTIONS:
                emit(action="capped", why="action cap reached - next run", **base); continue
            if not DRY:
                yield client.core.remove_torrent(h, True)
            actions += 1
            emit(action="remove", why="", **base)
    except Exception as e:
        emit(action="error", why=repr(e), hash="", name="", days=0, label="")
    finally:
        reactor.stop()

reactor.callWhenRunning(main)
reactor.run()
PY
)
RC=$?

FAILED=0
[[ $RC -ne 0 ]] && { log "docker exec failed (rc=$RC) - is $DELUGE_CONTAINER running?"; FAILED=1; }

mkdir -p "$(dirname "$STATE_FILE")"
NOTIFIED=$(jq -c . "$STATE_FILE" 2>/dev/null) || NOTIFIED='[]'
WAS_NOTIFIED=$NOTIFIED
CARDS=()                    # one JSON per torrent to post
REMOVED=0

while IFS= read -r L; do
    [[ -z "$L" ]] && continue
    A=$(jq -r .action <<<"$L"); H=$(jq -r .hash <<<"$L")
    LINE="$(jq -r '"`\(.name)` (\(.days)d, \(.label // "-"))"' <<<"$L")"
    WHY=$(jq -r .why <<<"$L")
    case "$A" in
        remove)
            VERB="removed"; [[ "$DRY_RUN" == true ]] && VERB="would remove"
            log "  $VERB $LINE"; REMOVED=$((REMOVED+1))
            CARDS+=("$L") ;;
        notify)
            log "  NOT IMPORTED $LINE - $WHY"
            if ! jq -e --arg h "$H" 'index($h)' <<<"$NOTIFIED" >/dev/null; then
                CARDS+=("$L")
                NOTIFIED=$(jq -c --arg h "$H" '. + [$h]' <<<"$NOTIFIED")
            fi ;;
        skip|capped) log "  SKIP $LINE - $WHY" ;;
        error) log "  ERROR: $WHY"; FAILED=1 ;;
    esac
done <<<"$OUT"

# Keep notified hashes only while they're still candidates (dry runs don't
# record removals, so they'd otherwise repost daily).
STILL=$(jq -Rsc '[split("\n")[] | select(length>0) | fromjson | select(.action=="notify") | .hash]' <<<"$OUT" 2>/dev/null || echo '[]')
jq -c --argjson s "$STILL" '[.[] | select(IN($s[]))]' <<<"$NOTIFIED" > "$STATE_FILE"

if (( ${#CARDS[@]} > 0 )); then
    if [[ -z "$DISCORD_SEED_WEBHOOK" ]]; then
        log "No DISCORD_SEED_WEBHOOK in $CONF_FILE - Discord post skipped"
    else
        ITEMS=$(printf '%s\n' "${CARDS[@]}") APPS="$APPS" DRY_RUN="$DRY_RUN" WEBHOOK="$DISCORD_SEED_WEBHOOK" python3 - <<'CARD'
import json, os, re, time, urllib.error, urllib.request
from pathlib import Path

E = os.environ
DRY = E["DRY_RUN"] == "true"
AMBER, GREY = 0xFFB648, 0x5B6680
APPS = {line.split("|")[0]: line.split("|")[1:] for line in E["APPS"].splitlines()}


def call(url, body=None, headers=None):
    req = urllib.request.Request(url, data=json.dumps(body).encode() if body else None,
                                 headers={"Content-Type": "application/json", "User-Agent": "DiscordBot (https://github.com, 1.0)", **(headers or {})})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read() or "null")


def md(text):
    return re.sub(r"([\\*_~`|>#\[\]])", r"\\\1", str(text or ""))


def known(item):
    """(title, year, poster) from the app that asked for this torrent, else from the release name."""
    try:
        _, url, config = APPS[item["label"]]
        key = re.search(r"<ApiKey>(.+?)</ApiKey>", Path(config).read_text())[1]
        found = call(f"{url}/api/v3/history?downloadId={item['hash'].upper()}&pageSize=1&includeSeries=true&includeMovie=true", headers={"X-Api-Key": key})["records"][0]
        t = found.get("series") or found["movie"]
        poster = next((i.get("remoteUrl") for i in t.get("images") or [] if i.get("coverType") == "poster"), None)
        return t["title"], t.get("year"), poster and poster.replace("/t/p/original/", "/t/p/w342/")
    except (OSError, ValueError, KeyError, IndexError, TypeError):
        name = re.sub(r"\.(mkv|mp4|avi)$", "", item["name"], flags=re.I)
        m = re.match(r"(.+?)[. _]S\d\d", name, re.I) or re.match(r"(.+)[. _]((?:19|20)\d\d)(?=[. _]|$)", name)
        title = re.sub(r"[._]", " ", m[1] if m else name)
        return title, int(m[2]) if m and m.lastindex == 2 else None, None


def numbers(word, found):
    """[1, 2, 3, 5] -> Episodes 1–3, 5"""
    runs = []
    for n in sorted(found):
        if runs and runs[-1][1] + 1 == n:
            runs[-1][1] = n
        else:
            runs.append([n, n])
    return f"{word}{'' if len(found) == 1 else 's'} " + ", ".join(str(a) if a == b else f"{a}–{b}" for a, b in runs)


def which(items):
    """Season and episodes in words, from the release names."""
    seasons = {}
    for i in items:
        if m := re.search(r"[. _]S(\d\d)((?:-?E\d\d+)*)(?=[. _-]|$)", i["name"], re.I):
            eps = [int(n) for n in re.findall(r"\d+", m[2])]
            seasons.setdefault(int(m[1]), set()).update(range(eps[0], eps[-1] + 1) if eps else [])
    return "; ".join(f"Season {s}" + (" · " + numbers("Episode", eps) if eps else "") for s, eps in sorted(seasons.items()))


def seeded(items):
    days = min(i["days"] for i in items)
    ratio = sum(i["uploaded"] for i in items) / max(1, sum(i["size"] for i in items))
    return f"Seeded for {days:.0f} days · ratio {ratio:.2f}"


def reason(item):
    why, _, file = item["why"].partition(": ")
    app = APPS.get(item["label"], ["Radarr or Sonarr"])[0]
    said = {"not hardlinked into the library": f"`{file.split('/')[-1]}` isn’t in the library", "file missing on disk": f"`{file.split('/')[-1]}` is missing"}
    return f"{said.get(why, 'It has no video file, so it’s probably packed in a RAR')}. Import it in {app}, or remove it in Deluge."


def card(titles, kept):
    label = f"-# TORRENT{'S' if sum(len(t['items']) for t in titles) > 1 else ''} · " + ("NOT IMPORTED" if kept else "CLEANED UP") + (" · DRY RUN, nothing removed" if DRY else "")
    poster = None
    if len(titles) == 1:
        t = titles[0]
        poster = t["poster"]
        lines = [label, f"### {t['name']}", which(t["items"]), seeded(t["items"])]
        lines += [f"**Finished seeding, but it isn’t in the library.** {reason(t['items'][0])}" if kept else "-# The library keeps its copy"]
    else:
        lines = [label, f"### {len(titles)} titles"]
        lines += ["- " + " · ".join(x for x in (f"**{t['name']}**", which(t["items"]), reason(t["items"][0]) if kept else seeded(t["items"]).replace("Seeded for ", "")) if x) for t in titles]
        lines += ["-# They finished seeding, but aren’t in the library" if kept else "-# The library keeps its copies"]
    body = {"type": 10, "content": "\n".join(x for x in lines if x)[:3900]}
    if poster:
        body = {"type": 9, "components": [body], "accessory": {"type": 11, "media": {"url": poster}}}
    return {"type": 17, "accent_color": AMBER if kept else GREY, "components": [body]}


groups = {}
for line in E["ITEMS"].splitlines():
    item = json.loads(line)
    title, year, poster = known(item)
    kept = item["action"] == "notify"
    name = md(title) + (f" ({year})" if year and not re.search(r"\(\d{4}\)$", title) else "")
    groups.setdefault(kept, {}).setdefault(name, {"name": name, "poster": poster, "items": []})["items"].append(item)

for kept, titles in sorted(groups.items()):
    for attempt in range(3):
        try:
            call(E["WEBHOOK"] + "?wait=true&with_components=true", {"flags": 32768, "allowed_mentions": {"parse": []}, "components": [card(list(titles.values()), kept)]})
            break
        except urllib.error.HTTPError as err:
            if attempt == 2 or err.code not in (429, 502, 503):
                raise SystemExit(f"Discord: HTTP {err.code}")
            time.sleep(min(float(err.headers.get("Retry-After") or 3), 15))
        except OSError as err:
            raise SystemExit(f"Discord: {err}")
CARD
        # shellcheck disable=SC2181
        [[ $? -eq 0 ]] || { log "Discord post failed"; FAILED=1; echo "$WAS_NOTIFIED" > "$STATE_FILE"; }   # report those again next run
    fi
fi

if [[ "$FAILED" -ne 0 ]]; then hc /fail; log "===== Run end (with errors) ====="; exit 1; fi
hc ""
log "===== Run end ($REMOVED removal(s)$([[ "$DRY_RUN" == true ]] && echo ', dry run')) ====="

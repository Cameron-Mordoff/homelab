#!/bin/bash
# =============================================================================
# arr-health.sh - one Discord card per lasting Radarr/Sonarr problem
#
# Replaces the apps' own health notifications. Those post every hiccup, once per
# app and again when it clears: 92 of 99 messages in a month, nearly all an
# indexer that came back by itself within 15 minutes.
#
# This reads /api/v3/health from every app and:
#   - posts only when a problem has lasted (GRACE below)
#   - posts it once, naming all the apps that see it
#   - edits that same card when it clears, so nothing pings a second time
#   - ignores "update available" (Diun reports container updates)
#
# An app that doesn't answer is skipped, not reported: Uptime Kuma does that.
#
#   bash arr-health.sh --print    # show what each app reports, post and save nothing
#
# Schedule from the User Scripts plugin: */10 * * * *
# Webhook URL goes in CONF_FILE (never in this repo). Anything in CONFIG below can
# be overridden there too:
#   DISCORD_HEALTH_WEBHOOK="https://discord.com/api/webhooks/..."
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
CONF_FILE="${CONF_FILE:-/boot/config/plugins/user.scripts/arr-health.conf}"
STATE_FILE="/mnt/user/appdata/arr-health/state.json"      # rewritten often - not flash
# name|url|config.xml (for the API key), one per line
APPS="Radarr|http://localhost:7878|/mnt/user/appdata/radarr/config.xml
Radarr 4K|http://localhost:7879|/mnt/user/appdata/radarr-4k/config.xml
Sonarr|http://localhost:8989|/mnt/user/appdata/sonarr/config.xml"
IGNORE="UpdateCheck"          # health check names, space separated
GRACE_INDEXER_MIN=360         # one indexer down: the others cover for it
GRACE_MIN=30                  # anything else; also sits out the weekly backup
CLEAR_MIN=30                  # gone this long before it counts as solved (indexers flap)
PING_URL=""                   # opened after every good run, so something notices when this stops
                              # (an Uptime Kuma push monitor, healthchecks.io, ...)
# -----------------------------------------------------------------------------

[ -f "$CONF_FILE" ] && . "$CONF_FILE"
[ "$1" = "--print" ] || [ -n "$DISCORD_HEALTH_WEBHOOK" ] || { echo "DISCORD_HEALTH_WEBHOOK not set in $CONF_FILE"; exit 1; }
mkdir -p "$(dirname "$STATE_FILE")"
exec 9> "$STATE_FILE.lock"; flock -n 9 || { echo "already running"; exit 0; }
export DISCORD_HEALTH_WEBHOOK STATE_FILE APPS IGNORE GRACE_INDEXER_MIN GRACE_MIN CLEAR_MIN

python3 - "$@" <<'PY'
import json, os, re, sys, time, urllib.error, urllib.request
from pathlib import Path

E = os.environ
PRINT = "--print" in sys.argv
NOW = int(time.time())
AMBER, GREEN = 0xFFB648, 0x35D399


def call(method, url, body=None, headers=None):
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Content-Type": "application/json", "User-Agent": "DiscordBot (https://github.com, 1.0)", **(headers or {})})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read() or "null")


def both(names):
    names = sorted(names)
    return names[0] if len(names) == 1 else ", ".join(names[:-1]) + " and " + names[-1]


def lasted(seconds):
    d, h, m = seconds // 86400, seconds // 3600 % 24, seconds // 60 % 60
    return " ".join([f"{d} day{'' if d == 1 else 's'}"] * (d > 0) + [f"{h} h"] * (h > 0) + [f"{m} min"] * (d == 0 and (m > 0 or h == 0)))


def problems(entry):
    """One health entry -> [(key, subject)]. The same fault gets the same key in every app."""
    text = entry["message"]
    if m := re.match(r"Indexers unavailable due to failures[^:]*: (.+)", text):
        return [("indexer", re.sub(r" \(Prowlarr\)$", "", n.strip())) for n in m[1].split(",")]
    if re.match(r"All (rss-capable |search-capable )?indexers are (temporarily )?unavailable", text, re.I):
        return [("indexers", "all")]
    if m := re.match(r"Unable to communicate with ([^.]+)\.|Download clients unavailable due to failures: (.+)", text):
        return [("client", n.strip()) for n in (m[1] or m[2]).split(",")]
    return [("other", text)]


def card(key, p):
    kind, subject = key.split(":", 1)
    apps = both(p["apps"])
    if kind == "indexer":
        title = f"{subject} has stopped answering"
        text = f"{apps} can’t search it. Your other indexers still work. Check the site or its login in Prowlarr."
    elif kind == "indexers":
        title, text = "No indexer is answering", f"{apps} can’t find anything new. Check Prowlarr and the internet connection."
    elif kind == "client":
        title, text = f"{subject} can’t be reached", f"{apps} can’t send it downloads, so new ones are waiting. Check that its container is running."
    else:
        title, text = f"{apps} reports a problem", subject[:1500]
    return {"title": title[:250], "description": text, "color": AMBER, "footer": {"text": apps}, "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(p["first"]))}


def discord(method, path, embed):
    base = E["DISCORD_HEALTH_WEBHOOK"]
    for attempt in range(3):
        try:
            return call(method, base + path, {"embeds": [embed], "allowed_mentions": {"parse": []}})
        except urllib.error.HTTPError as err:
            if err.code == 404 and method == "PATCH":
                return {}                                    # card was deleted, nothing to update
            if attempt == 2 or err.code not in (429, 502, 503):
                raise
            time.sleep(min(float(err.headers.get("Retry-After") or 3), 15))


try:
    state = json.loads(Path(E["STATE_FILE"]).read_text())
except (OSError, ValueError):
    state = {}

failed, silent = [], []
seen = {}
for line in E["APPS"].splitlines():
    name, url, config = line.split("|")
    try:
        api_key = re.search(r"<ApiKey>(.+?)</ApiKey>", Path(config).read_text())[1]
        entries = call("GET", f"{url}/api/v3/health", headers={"X-Api-Key": api_key})
    except urllib.error.HTTPError as err:
        failed.append(f"{name}: HTTP {err.code}")
        silent.append(name)
        continue
    except (OSError, ValueError, TypeError) as err:
        print(f"{name} skipped: {err}")
        silent.append(name)
        continue
    for entry in entries:
        ignored = entry["source"] in E["IGNORE"].split() or entry["type"] in ("ok", "notice")
        if PRINT:
            print(f"{name}: {entry['source']} ({entry['type']}){' - ignored' if ignored else ''}: {entry['message']}")
        if not ignored:
            for kind, subject in problems(entry):
                seen.setdefault(f"{kind}:{subject}", set()).add(name)

for key, apps in seen.items():
    p = state.setdefault(key, {"first": NOW})
    p["apps"], p["last"] = sorted(apps | set(p.get("apps", []))), NOW

for key, p in list(state.items()):
    if key not in seen and set(p["apps"]) & set(silent):
        p["last"] = NOW                                      # can't tell while one of its apps is silent
        continue
    grace = int(E["GRACE_INDEXER_MIN"] if key.startswith("indexer:") else E["GRACE_MIN"]) * 60
    try:
        if key in seen:
            if p.get("message") or NOW - p["first"] < grace:
                continue
            print(f"posting: {card(key, p)['title']}")
            if not PRINT:
                p["message"] = discord("POST", "?wait=true", card(key, p))["id"]
        elif NOW - p["last"] >= int(E["CLEAR_MIN"]) * 60:
            print(f"solved: {card(key, p)['title']}")
            if not PRINT:
                if p.get("message"):
                    was = card(key, p)
                    discord("PATCH", f"/messages/{p['message']}", {**was, "title": f"Solved: {was['title']}", "color": GREEN,
                                                                   "description": f"It lasted {lasted(p['last'] - p['first'])}."})
                del state[key]
    except (OSError, ValueError, KeyError) as err:
        failed.append(f"Discord: {err}")

if not PRINT:
    tmp = Path(E["STATE_FILE"] + ".tmp")
    tmp.write_text(json.dumps(state, indent=1))
    tmp.replace(E["STATE_FILE"])
print(f"{len(state)} open, {sum('message' in p for p in state.values())} posted")
if failed:
    raise SystemExit("; ".join(failed))
PY
rc=$?
[ $rc = 0 ] && [ "$1" != "--print" ] && [ -n "$PING_URL" ] && curl -fsS -m 10 --retry 3 -o /dev/null "$PING_URL"
exit $rc

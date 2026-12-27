#!/bin/bash
# =============================================================================
# download-cards.sh - what Radarr and Sonarr added, upgraded or removed
#
# Replaces the Discord connection built into the apps. That one posts once per
# episode, with a fixed layout: a season is ten tall cards in a row.
#
# Every run reads the history of each app and keeps one card per title:
#
#   TV SHOW · ADDED
#   Harry Potter (2026)                                 [poster]
#   Season 1 · Episodes 1–2
#   1080p WEB-DL · 7.6 GB · Lup1n and playWEB
#   Episode 1: 720p WEB-DL → 1080p WEB-DL
#   Usenet and torrent
#
# Episodes that follow within SAME_CARD_HOURS are added to the card that's
# already there. An upgrade says what it replaced.
#
# Radarr and Sonarr forget a title's history when the title is deleted, so
# removals come from comparing the list of titles with the one before, every
# TITLES_MIN minutes.
#
#   bash download-cards.sh --print [days]   # the cards for the last days, posts and saves nothing
#
# The first run only remembers where things stand. If Discord or an app is down,
# the next run picks up what was missed.
#
# Schedule from the User Scripts plugin: */5 * * * *
# Webhook URL goes in CONF_FILE (never in this repo). Anything in CONFIG below can
# be overridden there too:
#   DISCORD_DOWNLOADS_WEBHOOK="https://discord.com/api/webhooks/..."
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
CONF_FILE="${CONF_FILE:-/boot/config/plugins/user.scripts/download-cards.conf}"
STATE_DIR="/mnt/user/appdata/download-cards"              # rewritten often - not flash
# name|kind|url|config.xml (for the API key), one per line; kind = movie or tv
APPS="Radarr|movie|http://localhost:7878|/mnt/user/appdata/radarr/config.xml
Radarr 4K|movie|http://localhost:7879|/mnt/user/appdata/radarr-4k/config.xml
Sonarr|tv|http://localhost:8989|/mnt/user/appdata/sonarr/config.xml"
SAME_CARD_HOURS=6             # later episodes join the card for this long after the last one
TITLES_MIN=30                 # how often to look for removed titles
MEDIA_IN_APP="/data"          # the same folder as the apps see it ...
MEDIA_ON_HOST="/mnt/user/data"      # ... and as this script does, to tell if the files are gone too
PING_URL=""                   # opened after every good run, so something notices when this stops
                              # (an Uptime Kuma push monitor, healthchecks.io, ...)
# -----------------------------------------------------------------------------

[ -f "$CONF_FILE" ] && . "$CONF_FILE"
[ "$1" = "--print" ] || [ -n "$DISCORD_DOWNLOADS_WEBHOOK" ] || { echo "DISCORD_DOWNLOADS_WEBHOOK not set in $CONF_FILE"; exit 1; }
if [ "$1" != "--print" ]; then
    mkdir -p "$STATE_DIR"
    exec 9> "$STATE_DIR/lock"; flock -n 9 || { echo "already running"; exit 0; }
fi
export DISCORD_DOWNLOADS_WEBHOOK STATE_DIR APPS SAME_CARD_HOURS TITLES_MIN MEDIA_IN_APP MEDIA_ON_HOST

python3 - "$@" <<'PY'
import json, os, re, sys, time, urllib.error, urllib.parse, urllib.request
from calendar import timegm
from pathlib import Path

E = os.environ
PRINT = "--print" in sys.argv
NOW = int(time.time())
LOOK_BACK = 2 * 3600            # read a little more than needed: an upgrade is two events, and clocks differ
CYAN, VIOLET, GREY = 0x22A7B8, 0x8F6BFF, 0x5B6680      # movie, TV, removed


def call(method, url, body=None, headers=None):
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Content-Type": "application/json", "User-Agent": "DiscordBot (https://github.com, 1.0)", **(headers or {})})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read() or "null")


def discord(method, path, card):
    """Posts or edits one card. None = the card to edit is gone."""
    for attempt in range(4):
        try:
            return call(method, f"{E['DISCORD_DOWNLOADS_WEBHOOK']}{path}with_components=true",
                        {"flags": 32768, "allowed_mentions": {"parse": []}, "components": [card]})
        except urllib.error.HTTPError as err:
            if err.code == 404 and method == "PATCH":
                return None
            if attempt == 3 or err.code not in (429, 502, 503):
                raise
            time.sleep(min(float(err.headers.get("Retry-After") or 3), 15))


def load(name, default):
    try:
        return json.loads(Path(E["STATE_DIR"], name).read_text())
    except (OSError, ValueError):
        return default


def save(name, data):
    if not PRINT:
        tmp = Path(E["STATE_DIR"], name + ".tmp")
        tmp.write_text(json.dumps(data))
        tmp.replace(Path(E["STATE_DIR"], name))


# ----------------------------- words -----------------------------------------
def md(text):
    return re.sub(r"([\\*_~`|>#\[\]])", r"\\\1", str(text or ""))


def both(names):
    names = list(dict.fromkeys(names))
    return names[0] if len(names) == 1 else ", ".join(names[:-1]) + " and " + names[-1]


def size(b):
    gb = b / 1024 ** 3
    return f"{gb / 1024:.1f} TB" if gb >= 1000 else f"{gb:.0f} GB" if gb >= 100 else f"{gb:.1f} GB" if gb >= 1 else f"{b / 1024 ** 2:.0f} MB"


def numbers(word, found):
    """[1, 2, 3, 5] -> Episodes 1–3, 5"""
    runs = []
    for n in sorted(set(found)):
        if runs and runs[-1][1] + 1 == n:
            runs[-1][1] = n
        else:
            runs.append([n, n])
    return f"{word}{'' if len(set(found)) == 1 else 's'} " + ", ".join(str(a) if a == b else f"{a}–{b}" for a, b in runs)


def quality(event):
    q = event["quality"]["quality"]
    name, height = q["name"], q.get("resolution") or 0
    source = next((said for part, said in (("remux", "Blu-ray remux"), ("bluray", "Blu-ray"), ("webdl", "WEB-DL"), ("webrip", "WEBRip"),
                                           ("tv", "TV"), ("dvd", "DVD")) if part in name.lower()), "" if height else md(name))
    # the apps put what's in the file in its name: [Bluray-2160p][DV HDR10][TrueHD Atmos 7.1]
    tags = re.findall(r"\[(DV|HDR|HLG|PQ)([^\]]*)\]", (event["data"].get("importedPath") or event.get("sourceTitle") or "").split("/")[-1])
    colour = "" if not tags else "Dolby Vision" if tags[0][0] == "DV" else "HDR10+" if "Plus" in tags[0][1] else "HDR"
    return " ".join(x for x in ({2160: "4K"}.get(height, f"{height}p" if height else ""), source, colour) if x)


def source(event):
    client = (event["data"].get("downloadClientName") or event["data"].get("downloadClient") or "").lower()
    return "Usenet" if "sab" in client or "nzb" in client else "torrent" if re.search("deluge|torrent|transmission", client) else "manual import"


def named(title, year):
    return md(title) + (f" ({year})" if year and not re.search(r"\(\d{4}\)$", title) else "")


# ----------------------------- cards -----------------------------------------
def box(colour, text, poster=None):
    body = {"type": 10, "content": text}
    if poster:
        body = {"type": 9, "components": [body], "accessory": {"type": 11, "media": {"url": poster}}}
    return {"type": 17, "accent_color": colour, "components": [body]}


def where(items):
    """The episodes on a card in words."""
    seasons = {}
    for i in items:
        seasons.setdefault(i["s"], set()).add(i["e"])
    said = [("Specials" if s == 0 else f"Season {s}") + " · " + numbers("Episode", eps) for s, eps in sorted(seasons.items())]
    if len(said) <= 3:
        return "\n".join(said)
    return numbers("Season", seasons) + f" · {sum(map(len, seasons.values()))} episodes"


def replaced(items, tv):
    """What the upgrades on a card replaced, one line for each kind of change."""
    kinds = {}
    for i in items:
        if i["old"]:
            what = (f"{i['old']['q']} → {i['q']}" if i["old"]["q"] != i["q"] else "Newer version from the same group" if i["old"]["group"] == i["group"]
                    else f"Replaces the {i['old']['group']} release" if i["old"]["group"] else "Replaces an earlier release")
            kinds.setdefault(what, []).append(i)
    lines, several = [], len({i["s"] for i in items}) > 1
    for what, found in list(kinds.items())[:4]:
        if not tv and found[0]["old"]["size"]:
            what += f", was {size(found[0]['old']['size'])}"
        elif len(found) < len(items):                           # say which ones, unless it's all of them
            what = (numbers("Episode", [i["e"] for i in found]) if not several else f"{len(found)} episodes" if len(found) > 1
                    else f"Season {found[0]['s']} episode {found[0]['e']}") + f": {what}"
        lines.append(what)
    return lines


def render(card):
    items = sorted(card["items"].values(), key=lambda i: (i["s"], i["e"]))
    tv = card["kind"] == "tv"
    files = {i["file"]: i["size"] for i in items}               # two episodes can share one file
    labels, groups = list(dict.fromkeys(i["q"] for i in items)), list(dict.fromkeys(i["group"] for i in items if i["group"]))
    facts = [both(labels) if len(labels) < 4 else f"{len(labels)} qualities", size(sum(files.values())),
             (both(groups) if len(groups) < 4 else f"{len(groups)} release groups") if groups else ""]
    first, last = min(i["at"] for i in items), max(i["at"] for i in items)
    via = both(i["via"] for i in items)
    label = ("TV SHOW" if tv else "4K MOVIE" if "4K" in card["app"] else "MOVIE") + " · " + ("ADDED" if any(i["new"] for i in items) else "UPGRADED")
    lines = [f"-# {label}", f"### {named(card['title'], card['year'])}", where(items) if tv else "", " · ".join(f for f in facts if f),
             *replaced(items, tv), f"-# {via[0].upper()}{via[1:]}" + (f" · <t:{first}:t> to <t:{last}:t>" if last - first > 600 else "")]
    return box(VIOLET if tv else CYAN, "\n".join(x for x in lines if x), card["poster"])


def on_disk(path):
    """Are there still videos in a title's folder? None = this script can't see it."""
    if not path.startswith(E["MEDIA_IN_APP"] + "/") or not os.path.isdir(E["MEDIA_ON_HOST"]):
        return None
    return any(f.is_file() and f.stat().st_size > 50 * 1024 ** 2 for f in Path(E["MEDIA_ON_HOST"] + path[len(E["MEDIA_IN_APP"]):]).rglob("*"))


def removed(app, kind, gone):
    what = "TV SHOW" if kind == "tv" else "4K MOVIE" if "4K" in app else "MOVIE"
    for t in gone:
        t["kept"] = on_disk(t["path"]) if t["size"] else None
    if len(gone) == 1:
        t = gone[0]
        said = ("It had no files." if not t["size"] else f"Removed from {app}, its files are still on the server ({size(t['size'])})." if t["kept"]
                else f"Removed from {app} (it had {size(t['size'])})." if t["kept"] is None else f"Deleted with its files ({size(t['size'])}).")
        return box(GREY, f"-# {what} · REMOVED\n### {named(t['title'], t['year'])}\n{said}", t["poster"])
    lines = [f"- {named(t['title'], t['year'])}" + (f" · {size(t['size'])}" if t["size"] else "") + (", files kept" if t["kept"] else "") for t in gone[:25]]
    if len(gone) > 25:
        lines.append(f"- and {len(gone) - 25} more")
    return box(GREY, f"-# {what}S · REMOVED\n### {len(gone)} titles\n" + "\n".join(lines))


# ----------------------------- the apps --------------------------------------
def poster(images):
    url = next((i.get("remoteUrl") for i in images or [] if i.get("coverType") == "poster"), None)
    return url.replace("/t/p/original/", "/t/p/w342/") if url and url.startswith("http") else None


def stamp(text):
    return timegm(time.strptime(text[:19], "%Y-%m-%dT%H:%M:%S"))


def history(api, kind, since):
    want = "includeSeries=true&includeEpisode=true" if kind == "tv" else "includeMovie=true"
    date = urllib.parse.quote(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(since)))
    return sorted(api(f"history/since?date={date}&{want}"), key=lambda e: (stamp(e["date"]), e["id"]))


def imports(kind, events):
    """History -> one item per imported episode or movie, with the file it replaced."""
    of = "episodeId" if kind == "tv" else "movieId"
    waiting = {}
    for e in events:
        if e["eventType"].endswith("FileDeleted") and e["data"].get("reason") == "Upgrade":
            waiting[e[of]] = e
        elif e["eventType"] == "downloadFolderImported":
            old = waiting.pop(e[of], None)
            title, episode = e.get("series" if kind == "tv" else "movie"), e.get("episode") or {}
            if not title or (kind == "tv" and not episode):
                continue
            if old and stamp(e["date"]) - stamp(old["date"]) > 900:
                old = None
            yield e, title, {
                "s": episode.get("seasonNumber", 0), "e": episode.get("episodeNumber", 0), "at": stamp(e["date"]), "q": quality(e),
                "size": int(e["data"].get("size") or 0), "group": md(e["data"].get("releaseGroup")), "file": e["data"].get("fileId") or str(e["id"]),
                "via": source(e), "new": not old,
                "old": old and {"q": quality(old), "size": int(old["data"].get("size") or 0), "group": md(old["data"].get("releaseGroup"))}}


def add(card, item):
    key = f"{item['s']}:{item['e']}"
    before = card["items"].get(key)
    if before:                                                  # upgraded while its card is still open
        item = {**item, "new": before["new"] or item["new"], "old": before["old"] or item["old"]}
    card["items"][key] = item


state, titles = load("state.json", {"apps": {}, "cards": {}}), load("titles.json", {})
cards, failed, sent = state["cards"], [], 0
days = float(next((a for a in sys.argv[1:] if not a.startswith("--")), 2)) if PRINT else 0
if PRINT:
    state, cards = {"apps": {}, "cards": {}}, {}

for line in E["APPS"].splitlines():
    app, kind, url, config = line.split("|")
    try:
        key = re.search(r"<ApiKey>(.+?)</ApiKey>", Path(config).read_text())[1]

        def api(path, url=url, key=key):
            return call("GET", f"{url}/api/v3/{path}", headers={"X-Api-Key": key})

        mine = state["apps"].get(app)
        events = history(api, kind, NOW - days * 86400 if PRINT else (mine["ok"] if mine else NOW) - LOOK_BACK)
        if not mine:                                            # first run: only what comes from here on
            mine = state["apps"][app] = {"seen": [] if PRINT else [e["id"] for e in events], "ok": NOW}
        seen = set(mine["seen"])

        # ---- added and upgraded: collect per card, then post or edit each once
        batches, latest = [], {}
        for event, title, item in imports(kind, events):
            if event["id"] in seen:
                continue
            slot = f"{app}:{event['seriesId' if kind == 'tv' else 'movieId']}"
            card = latest[slot]["card"] if slot in latest else cards.get(slot)
            if not card or item["at"] - max(i["at"] for i in card["items"].values()) > float(E["SAME_CARD_HOURS"]) * 3600:
                latest.pop(slot, None)
                card = {"app": app, "kind": kind, "title": title["title"], "year": title.get("year"), "poster": poster(title.get("images")), "items": {}}
            if slot not in latest:
                latest[slot] = {"slot": slot, "card": card, "ids": [], "items": []}
                batches.append(latest[slot])
            add(card, item)
            latest[slot]["ids"].append(event["id"])
            latest[slot]["items"].append(item)
        for b in batches:
            card = b["card"]
            if PRINT:
                print(json.dumps(render(card), ensure_ascii=False))
                continue
            if card.get("message") and discord("PATCH", f"/messages/{card['message']}?", render(card)) is None:
                del card["message"]                             # someone deleted it: start over with what's new
                card["items"] = {}
                for item in b["items"]:
                    add(card, item)
            if not card.get("message"):
                card["message"] = discord("POST", "?wait=true&", render(card))["id"]
            print(f"{card['title']}: {len(b['ids'])} new, card {card['message']}")
            cards[b["slot"]] = card
            mine["seen"] += b["ids"]                            # after each card, so an error posts nothing twice
            save("state.json", state)
            sent += 1
        if not PRINT:
            mine["ok"], mine["seen"] = NOW, [e["id"] for e in events]

        # ---- removed: titles that were in the list before
        before = titles.get(app)
        if not PRINT and (not before or NOW - before["at"] >= float(E["TITLES_MIN"]) * 60 - 30):
            now = {str(t["tvdbId" if kind == "tv" else "tmdbId"]): {
                "title": t["title"], "year": t.get("year"), "path": t.get("path") or "", "poster": poster(t.get("images")),
                "size": t.get("sizeOnDisk") or (t.get("statistics") or {}).get("sizeOnDisk") or 0} for t in api("series" if kind == "tv" else "movie")}
            if before and before["titles"] and not now:
                raise ValueError("the list of titles is empty")
            gone = [t for n, t in before["titles"].items() if n not in now] if before else []
            if gone:
                discord("POST", "?wait=true&", removed(app, kind, gone))
                print(f"{app}: {len(gone)} removed")
                sent += 1
            titles[app] = {"at": NOW, "titles": now}
            save("titles.json", titles)
    except (OSError, ValueError, KeyError, TypeError) as err:
        failed.append(f"{app}: {err!r}")

for slot in [s for s, c in cards.items() if NOW - max(i["at"] for i in c["items"].values()) > float(E["SAME_CARD_HOURS"]) * 3600 + 86400]:
    del cards[slot]
save("state.json", state)
if not PRINT:
    print(f"{sent} cards posted or edited")
if failed:
    raise SystemExit("; ".join(failed))
PY
rc=$?
[ $rc = 0 ] && [ "$1" != "--print" ] && [ -n "$PING_URL" ] && curl -fsS -m 10 --retry 3 -o /dev/null "$PING_URL"
exit $rc

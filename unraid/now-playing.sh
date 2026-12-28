#!/bin/bash
# =============================================================================
# now-playing.sh - live cards for what is playing on Plex
#
# Replaces Tautulli's "playback start" webhook. That one posts once per play and
# never changes: a finished film looks the same as a running one, and an evening
# of short episodes is a wall of cards.
#
# Here every viewer has one card per title, and it keeps itself up to date:
#
#   playing    a wide picture (the title's own artwork and logo, who is watching),
#              the episode, a progress bar, when it ends, device and quality
#   paused     the same card, grey, with how long ago
#   finished   shrinks to a few lines with the poster: what, who, from when to when
#
# The next episode of the same show joins the card that's already there.
#
# The picture is an HTML page drawn once per card by grafana-image-renderer (a
# container that already runs for Grafana). Without it, the card is text only.
#
#   bash now-playing.sh --print    # the cards for what's playing now, posts and saves nothing
#
# If Tautulli doesn't answer, nothing changes: a card isn't closed because of an outage.
#
# Schedule from the User Scripts plugin: * * * * *   (it looks twice a minute)
# Webhook URL goes in CONF_FILE (never in this repo). Anything in CONFIG below can
# be overridden there too:
#   DISCORD_NOW_PLAYING_WEBHOOK="https://discord.com/api/webhooks/..."
# The cards name who watches what, so keep the channel private.
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
CONF_FILE="${CONF_FILE:-/boot/config/plugins/user.scripts/now-playing.conf}"
STATE_DIR="/mnt/user/appdata/now-playing"          # rewritten often - not flash
TAUTULLI_URL="http://localhost:8181"
TAUTULLI_CONFIG="/mnt/user/appdata/tautulli/config.ini"    # API key and Plex token are read from here
PLEX_URL="http://localhost:32400"                  # only for the title's logo and facts
RENDERER_CONTAINER="grafana-renderer"              # its AUTH_TOKEN is read from the container; "" = text only
RENDERER_URL="http://localhost:8082/render"
LOOKS=2                       # looks per run ...
EVERY=30                      # ... and the seconds between them
SHOW_AFTER=25                 # seconds a stream must last before it gets a card (skips "oops, wrong one")
GONE_AFTER=100                # seconds without the stream before its card is closed
JOIN_MIN=20                   # the same title on the same device within this time joins the card again
WATCHED_PCT=85                # from here on it counts as watched, as in Tautulli
LOCAL_NAME="Someone at home"  # Tautulli calls a player that isn't signed in to Plex "Local"
PING_URL=""                   # opened after every good run, so something notices when this stops
# -----------------------------------------------------------------------------

[ -f "$CONF_FILE" ] && . "$CONF_FILE"
[ "$1" = "--print" ] || [ -n "$DISCORD_NOW_PLAYING_WEBHOOK" ] || { echo "DISCORD_NOW_PLAYING_WEBHOOK not set in $CONF_FILE"; exit 1; }
[ "$1" = "--print" ] && STATE_DIR=/tmp/now-playing-preview
mkdir -p "$STATE_DIR"
exec 9> "$STATE_DIR/lock"; flock -n 9 || { echo "already running"; exit 0; }

BRIDGE_IP=$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null)
RENDER_TOKEN=$([ -n "$RENDERER_CONTAINER" ] && docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$RENDERER_CONTAINER" 2>/dev/null | sed -n 's/^AUTH_TOKEN=//p')
export DISCORD_NOW_PLAYING_WEBHOOK STATE_DIR TAUTULLI_URL TAUTULLI_CONFIG PLEX_URL RENDERER_URL BRIDGE_IP RENDER_TOKEN \
       LOOKS EVERY SHOW_AFTER GONE_AFTER JOIN_MIN WATCHED_PCT LOCAL_NAME

python3 - "$@" <<'PY'
import base64, hashlib, html, http.server, json, os, re, sys, threading, time, urllib.error, urllib.parse, urllib.request, uuid
from pathlib import Path

E = os.environ
PRINT = "--print" in sys.argv
CYAN, VIOLET, GREY = 0x22A7B8, 0x8F6BFF, 0x5B6680          # movie, TV, not running
STEPS = 14                                                 # squares in the progress bar: fits a phone together with the time
DIR = Path(E["STATE_DIR"])

ini = Path(E["TAUTULLI_CONFIG"]).read_text()
secret = {k: (re.search(rf"^{k}\s*=\s*(\S+)", ini, re.M) or ["", ""])[1].strip('"') for k in ("api_key", "pms_token")}


# ----------------------------- asking ----------------------------------------
def fetch(url, headers=None, timeout=15):
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers or {}), timeout=timeout) as r:
        return r.read()


def tautulli(cmd, **params):
    return fetch(f"{E['TAUTULLI_URL']}/api/v2?{urllib.parse.urlencode({'apikey': secret['api_key'], 'cmd': cmd, **params})}", timeout=25)


def picture_of(path, width, height, kind="jpg"):
    """Artwork as Plex has it, resized. None if there isn't any."""
    if not path:
        return None
    try:
        data = tautulli("pms_image_proxy", img=path, width=width, height=height, img_format=kind)
    except (OSError, ValueError):
        return None
    return data if data[:3] == b"\xff\xd8\xff" or data[:4] == b"\x89PNG" else None


def facts_of(key):
    """What Plex knows about a film or show. Empty if it doesn't answer: the card then has less to say."""
    try:
        raw = fetch(f"{E['PLEX_URL']}/library/metadata/{key}", {"X-Plex-Token": secret["pms_token"], "Accept": "application/json"})
        return json.loads(raw)["MediaContainer"]["Metadata"][0]
    except (OSError, ValueError, KeyError, IndexError):
        return {}


def num(value):
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return 0


# ----------------------------- words -----------------------------------------
def md(text):
    return re.sub(r"([\\*_~`|>#\[\]()])", r"\\\1", str(text or ""))


def dots(*parts):
    return " · ".join(str(p) for p in parts if p)


def runtime(seconds):
    h, m = divmod(round(seconds / 60), 60)
    return f"{h} h {m} min" if h and m else f"{h} h" if h else f"{m} min" if m else ""


def numbers(word, found):
    """[1, 2, 3, 5] -> Episodes 1–3, 5"""
    runs = []
    for n in sorted(set(found)):
        if runs and runs[-1][1] + 1 == n:
            runs[-1][1] = n
        else:
            runs.append([n, n])
    return f"{word}{'' if len(set(found)) == 1 else 's'} " + ", ".join(str(a) if a == b else f"{a}–{b}" for a, b in runs)


def quality(s):
    """What the viewer really gets, and what the server has to do for it."""
    was, now = s.get("video_full_resolution") or "", s.get("stream_video_full_resolution") or s.get("video_full_resolution") or ""
    mbps = num(s.get("stream_bitrate")) / 1000
    rate = f"{mbps:.1f} Mbps" if mbps >= 0.1 else ""
    work = []
    if s.get("video_decision") == "transcode":
        work.append(f"Picture converted from {was} to {now}" if was != now else "Picture converted")
        if s.get("subtitle_decision") == "burn":
            work[-1] += " to add the subtitles"
    if s.get("audio_decision") == "transcode":
        work.append("sound converted" if work else "Sound converted, picture original")
    return dots(" and ".join(work) if work else "Original quality", now if not (work and was != now) else "", rate)


# ----------------------------- cards -----------------------------------------
def text(*lines):
    return {"type": 10, "content": "\n".join(l for l in lines if l)}


def linked(card, title, key):
    # Discord shows a backslash inside a link as it is, so a title that needs one gets no link
    if not card["server"] or re.search(r"[\\*_~`|\[\]]", title):
        return md(title)
    return f"[{title}](https://app.plex.tv/desktop#!/server/{card['server']}/details?key=%2Flibrary%2Fmetadata%2F{key})"


def episodes(card):
    """All episodes on a card in words, by season."""
    seasons = {}
    for i in card["items"].values():
        seasons.setdefault(i["s"], []).append(i["e"])
    return [("Specials" if s == 0 else f"Season {s}") + " · " + numbers("Episode", e) for s, e in sorted(seasons.items())]


def episode_name(card, item):
    return f" · {linked(card, item['name'], item['rk'])}" if item["name"] else ""


def bar(pct):
    full = max(0, min(STEPS, int(pct * STEPS / 100)))
    return "▰" * full + "▱" * (STEPS - full)


def live_card(card, has_picture):
    item, tv = card["items"][card["last"]], card["kind"] == "episode"
    paused = card["state"] == "paused"
    heading = (f"Season {item['s']}, Episode {item['e']}" if item["s"] else f"Special {item['e']}") + episode_name(card, item) if tv else named(card)
    before = len(card["items"]) - 1
    parts = []
    if has_picture:
        parts.append({"type": 12, "items": [{"media": {"url": "attachment://playing.png"},
                                             "description": f"{card['who']} is watching {card['title']}"[:1024]}]})
    parts.append(text(
        "" if has_picture else f"-# {md(card['who']).upper()} IS WATCHING",
        f"### {named(card)}" if tv and not has_picture else "",
        f"{'**' if tv and not has_picture else '### '}{heading}{'**' if tv and not has_picture else ''}",
        f"{bar(item['pct'])}  " + (f"Paused <t:{card['since']}:R>" if paused else f"Ends at <t:{card['ends']}:t>" if card["ends"] else ""),
        f"-# {dots(md(card['device']), md(card['app']) if card['app'] != card['device'] else '', card['place'])}",
        f"-# {card['quality']}",
        f"-# {before} earlier episode{'' if before == 1 else 's'} in this sitting" if before else ""))
    return {"type": 17, "accent_color": GREY if paused else VIOLET if tv else CYAN, "components": parts}


def named(card):
    title, year = re.fullmatch(r"(.+?)(?: \((\d{4})\))?", card["title"], re.S).groups()     # some shows have the year in their name
    year = year or (card["year"] if str(card["year"]) not in title else "")
    return linked(card, title, card["key"]) + (f" \\({year}\\)" if year else "")


def closed_card(card, has_poster):
    item, tv = card["items"][card["last"]], card["kind"] == "episode"
    done = item["pct"] >= float(E["WATCHED_PCT"])
    several = len(card["items"]) > 1
    watched = episodes(card) if tv else []
    if tv and not several:
        watched[0] += episode_name(card, item)
    if several and not done:
        watched.append(f"Stopped at {item['pct']:.0f}% of episode {item['e']}")
    body = text(f"-# {md(card['who'])} {'watched' if done or several else 'stopped at %.0f%%' % item['pct']}", f"### {named(card)}", *watched,
                f"-# <t:{card['first']}:t> to <t:{card['seen']}:t> · {md(card['device'])}")
    if has_poster:
        body = {"type": 9, "components": [body], "accessory": {"type": 11, "media": {"url": "attachment://poster.jpg"},
                                                               "description": f"{card['title']} poster"[:1024]}}
    return {"type": 17, "accent_color": GREY, "components": [body]}


# ----------------------------- the picture -----------------------------------
CSS = """
*{box-sizing:border-box;margin:0}html{background:#090d1a}
body{width:1200px;height:520px;overflow:hidden;position:relative;font-family:Inter,sans-serif;color:#f3f6ff;background:
 radial-gradient(900px 520px at 100% 0%,#33246d,transparent 70%),radial-gradient(800px 520px at 0% 100%,#0d4a5c,transparent 65%),#090d1a}
.art{position:absolute;right:0;top:0;width:1010px;height:520px;object-fit:cover;object-position:50% 22%;
 -webkit-mask-image:linear-gradient(90deg,transparent 0,#0005 24%,#000 58%);mask-image:linear-gradient(90deg,transparent 0,#0005 24%,#000 58%)}
.shade{position:absolute;inset:0;background:linear-gradient(90deg,#090d1af2 0,#090d1ad0 34%,#090d1a40 62%,transparent 82%),linear-gradient(0deg,#090d1acc 0,transparent 42%)}
.edge{position:absolute;left:0;right:0;bottom:0;height:6px;background:linear-gradient(90deg,#22a7b8,#8f6bff)}
.in{position:absolute;inset:0;padding:48px 56px 50px;display:flex;flex-direction:column}
.who{display:flex;align-items:center;gap:20px;font-size:30px;font-weight:600}
.who span{color:#b9c3dc;font-weight:500}
.face{width:64px;height:64px;border-radius:50%;flex:none;object-fit:cover;border:3px solid #ffffff2e;display:flex;align-items:center;justify-content:center;
 background:linear-gradient(135deg,#22a7b8,#8f6bff);font-size:30px;font-weight:700}
.title{margin-top:auto;display:flex;align-items:flex-end;height:230px}
.title img{max-width:560px;max-height:220px;filter:drop-shadow(0 6px 26px #000c)}
.title img.dark{filter:brightness(0) invert(1) drop-shadow(0 6px 26px #000c)}
h1{max-width:700px;font-size:74px;font-weight:750;letter-spacing:-.025em;line-height:1.06;text-shadow:0 4px 26px #000c;
 display:-webkit-box;-webkit-line-clamp:3;-webkit-box-orient:vertical;overflow:hidden}
h1.long{font-size:54px}
.facts{margin-top:26px;font-size:29px;font-weight:500;color:#d5dcee;text-shadow:0 2px 12px #000c}
"""
# A black logo would vanish on the dark side of the picture: such logos are drawn white.
DARK_LOGO = """<script>
const i=document.querySelector('.title img');
if(i)i.decode().then(()=>{const c=document.createElement('canvas');c.width=160;c.height=Math.max(1,Math.round(160*i.naturalHeight/i.naturalWidth));
const x=c.getContext('2d');x.drawImage(i,0,0,c.width,c.height);const d=x.getImageData(0,0,c.width,c.height).data;let n=0,s=0;
for(let p=0;p<d.length;p+=4)if(d[p+3]>120){n++;s+=.2126*d[p]+.7152*d[p+1]+.0722*d[p+2]}
if(n&&s/n<62)i.classList.add('dark')})
</script>"""


def inline(data):
    kind = "png" if data[:4] == b"\x89PNG" else "jpeg"
    return f"data:image/{kind};base64,{base64.b64encode(data).decode()}"


def draw(card, facts, face_url):
    if not (E["RENDER_TOKEN"] and E["BRIDGE_IP"]):
        return None
    esc = lambda v: html.escape(str(v))
    images = {i.get("type"): i.get("url") for i in facts.get("Image") or []}
    art = picture_of(facts.get("art") or card["art"], 1280, 720)
    logo = picture_of(images.get("clearLogo"), 900, 400, "png")
    face = None
    if str(face_url).startswith("https://"):
        try:
            face = fetch(face_url, {"User-Agent": "Mozilla/5.0"}, 8)
        except (OSError, ValueError):
            pass
        face = face if face and (face[:3] == b"\xff\xd8\xff" or face[:4] == b"\x89PNG") else None
    genres = [g["tag"] for g in facts.get("Genre") or [] if g.get("tag")][:2]
    line = dots(card["year"], runtime(num(facts.get("duration")) / 1000) if card["kind"] == "movie" else "", facts.get("contentRating"), ", ".join(genres))
    title = (f'<img src="{inline(logo)}">' if logo else f'<h1 class="{"long" if len(card["title"]) > 34 else ""}">{esc(card["title"])}</h1>')
    page = (f'<!doctype html><meta charset="utf-8"><style>{CSS}</style>' + (f'<img class="art" src="{inline(art)}">' if art else "")
            + '<div class="shade"></div><div class="edge"></div><div class="in"><div class="who">'
            + (f'<img class="face" src="{inline(face)}">' if face else f'<div class="face">{esc(card["who"][:1].upper())}</div>')
            + f'<div>{esc(card["who"])} <span>is watching</span></div></div><div class="title">{title}</div>'
            + (f'<div class="facts">{esc(line)}</div>' if line else "") + "</div>" + DARK_LOGO).encode()

    class Page(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200 if self.path == "/" else 404)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            if self.path == "/":
                self.wfile.write(page)

        def log_message(self, *_):
            pass

    try:
        srv = http.server.ThreadingHTTPServer((E["BRIDGE_IP"], 0), Page)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        query = urllib.parse.urlencode({"url": f"http://{E['BRIDGE_IP']}:{srv.server_port}/", "width": 1200, "height": 520,
                                        "deviceScaleFactor": 1, "timeout": 30, "encoding": "png"})
        png = fetch(f"{E['RENDERER_URL']}?{query}", {"X-Auth-Token": E["RENDER_TOKEN"]}, 45)
        srv.shutdown()
    except OSError as err:
        print(f"drawing failed, using text: {err}")
        return None
    return png if png.startswith(b"\x89PNG") else None


# ----------------------------- Discord ---------------------------------------
def send(method, path, card, files=None):
    """Posts or edits. files: {name: bytes} replaces what's attached, None keeps it. Returns the message, or None if it's gone."""
    payload = {"flags": 1 << 15, "allowed_mentions": {"parse": []}, "components": [card]}
    if files is not None:
        payload["attachments"] = [{"id": i, "filename": n} for i, n in enumerate(files)]
    edge = uuid.uuid4().hex
    body = [f'--{edge}\r\nContent-Disposition: form-data; name="payload_json"\r\nContent-Type: application/json\r\n\r\n{json.dumps(payload)}\r\n'.encode()]
    for i, (name, data) in enumerate((files or {}).items()):
        body += [f'--{edge}\r\nContent-Disposition: form-data; name="files[{i}]"; filename="{name}"\r\n'
                 f"Content-Type: image/{'png' if name.endswith('png') else 'jpeg'}\r\n\r\n".encode(), data, b"\r\n"]
    body.append(f"--{edge}--\r\n".encode())
    req = urllib.request.Request(f"{E['DISCORD_NOW_PLAYING_WEBHOOK']}{path}with_components=true", method=method, data=b"".join(body),
                                 headers={"Content-Type": f"multipart/form-data; boundary={edge}", "User-Agent": "DiscordBot (https://github.com, 1.0)"})
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.load(r)
        except urllib.error.HTTPError as err:
            if err.code == 404 and method == "PATCH":
                return None
            if attempt == 2 or err.code not in (429, 502, 503):
                raise OSError(f"Discord said {err.code}: {err.read()[:300].decode(errors='replace')}") from None
            time.sleep(min(float(err.headers.get("Retry-After") or 2), 10))


# ----------------------------- one look --------------------------------------
def load():
    try:
        return json.loads((DIR / "state.json").read_text())
    except (OSError, ValueError):
        return {}


def save(cards):
    if not PRINT:
        tmp = DIR / "state.tmp"
        tmp.write_text(json.dumps(cards))
        tmp.replace(DIR / "state.json")


def picture_file(slot):
    return DIR / (hashlib.sha1(slot.encode()).hexdigest()[:16] + ".png")


def update(cards, s, now):
    """Brings the card of one stream up to date. Returns (slot, card)."""
    tv = s["media_type"] == "episode"
    key = str((s.get("grandparent_rating_key") if tv else "") or s["rating_key"])
    slot = f"{s.get('user_id')}:{s.get('machine_id') or s.get('player')}:{key}"
    card = cards.get(slot)
    if not card:
        card = cards[slot] = {"kind": s["media_type"], "key": key, "who": E["LOCAL_NAME"] if not num(s.get("user_id")) else s.get("friendly_name") or "Someone", "first": now, "items": {}, "message": None,
                              "title": (s.get("grandparent_title") if tv else s.get("title")) or "Untitled", "year": "" if tv else s.get("year") or "",
                              "art": s.get("art") or "", "poster": (s.get("grandparent_thumb") if tv else s.get("thumb")) or "", "server": "", "state": "", "since": now}
    length, at = num(s.get("duration")) / 1000, num(s.get("view_offset")) / 1000
    state = "paused" if s.get("state") == "paused" else "playing"          # "buffering" comes and goes
    if state != card["state"]:
        card["since"] = now
    ends = int(now + length - at) if length and state == "playing" else 0
    if ends and card.get("ends") and abs(ends - card["ends"]) < 90:
        ends = card["ends"]                                                # the same time, give or take a look
    name = s.get("title") or ""
    spot = f"{num(s.get('parent_media_index'))}x{num(s.get('media_index'))}" if tv else "film"
    card["items"][spot] = {"s": num(s.get("parent_media_index")), "e": num(s.get("media_index")), "rk": s["rating_key"],
                           "name": "" if re.fullmatch(r"(Episode|TBA)\s*\d*", name) else name, "pct": min(100, at / length * 100) if length else 0}
    card.update(last=spot, state=state, ends=ends, seen=now, live=True, device=s.get("player") or s.get("platform") or "", app=s.get("product") or "",
                place="At home" if s.get("location") == "lan" else "Away from home, through Plex Relay" if num(s.get("relayed")) else "Away from home",
                quality=quality(s))
    return slot, card


def show(slot, card, face_url, server):
    """Posts the card, or edits it if something a person would notice has changed."""
    item = card["items"][card["last"]]
    looks = [card["state"], card["last"], bar(item["pct"]), re.sub(r" · [\d.]+ Mbps$", "", card["quality"]), card["ends"]]
    if card.get("shown") == looks or card.get("gone"):
        return
    file, files = picture_file(slot), None
    card["server"] = card["server"] or server or ""
    if "picture" not in card:                                              # once per card
        facts = facts_of(card["key"])
        card["year"] = card["year"] or facts.get("year") or ""
        png = draw(card, facts, face_url)
        card["picture"] = bool(png)
        if png:
            file.write_bytes(png)
    if card["picture"] and not card.get("attached") and file.is_file():
        files = {"playing.png": file.read_bytes()}
    body = live_card(card, card["picture"] and (files is not None or card.get("attached", False)))
    if PRINT:
        print(json.dumps(body, ensure_ascii=False, indent=1))
        print(f"picture: {file}" if card["picture"] else "no picture")
        return
    if card["message"]:
        if send("PATCH", f"/messages/{card['message']}?", body, files) is None:
            card["gone"] = True                                            # someone deleted it: leave this one alone
            return
    else:
        card["message"] = send("POST", "?wait=true&", body, files or {})["id"]
    card["attached"] = card.get("attached", False) or bool(files)
    card["shown"] = looks
    print(f"{card['who']}: {card['title']} {card['last']}, {card['state']} at {item['pct']:.0f}%")


def close(card):
    card["live"] = False
    if not card["message"] or card.get("gone"):
        return
    poster = picture_of(card["poster"], 300, 450)
    files = {"poster.jpg": poster} if poster else {}
    if send("PATCH", f"/messages/{card['message']}?", closed_card(card, bool(poster)), files) is None:
        card["gone"] = True
    card.update(attached=False, shown=None)
    print(f"{card['who']}: {card['title']} closed at {card['items'][card['last']]['pct']:.0f}%")


def look(cards):
    now = int(time.time())
    data = json.loads(tautulli("get_activity"))["response"]["data"]
    streams = [s for s in data["sessions"] if s.get("media_type") in ("movie", "episode") and not num(s.get("live"))]
    problems, playing = [], {}
    for s in streams:
        slot, card = update(cards, s, now)
        playing[slot] = s
    server = None
    for slot, s in playing.items():
        card = cards[slot]
        try:
            if PRINT or card["message"] or now - card["first"] >= float(E["SHOW_AFTER"]):
                if not card["server"] and server is None:
                    server = json.loads(tautulli("get_server_identity"))["response"]["data"].get("machine_identifier") or ""
                show(slot, card, s.get("user_thumb") or "", server)
        except (OSError, ValueError, KeyError, TypeError) as err:
            problems.append(f"{card['title']}: {err!r}")
    for slot, card in list(cards.items()):
        if slot in playing:
            continue
        away = now - card["seen"]
        try:
            if card["live"] and away >= float(E["GONE_AFTER"]):
                close(card)
        except (OSError, ValueError, KeyError) as err:
            card["live"] = True                                            # try again at the next look
            problems.append(f"{card['title']}: {err!r}")
        if away >= float(E["JOIN_MIN"]) * 60 and (not card["live"] or away >= 86400) or (not card["message"] and away >= float(E["GONE_AFTER"])):
            picture_file(slot).unlink(missing_ok=True)
            del cards[slot]
    return problems, bool(playing)


cards, failed = {} if PRINT else load(), []
for n in range(1 if PRINT else max(1, int(E["LOOKS"]))):
    if n:
        time.sleep(float(E["EVERY"]))
    before = json.dumps(cards)
    try:
        problems, playing = look(cards)
        failed += problems
        if PRINT and not playing:
            print("nobody is watching")
    except (OSError, ValueError, KeyError, TypeError) as err:
        failed.append(f"Tautulli: {err!r}")
        break
    finally:
        if json.dumps(cards) != before:
            save(cards)
if failed:
    raise SystemExit("; ".join(failed))
PY
rc=$?
[ $rc = 0 ] && [ "$1" != "--print" ] && [ -n "$PING_URL" ] && curl -fsS -m 10 --retry 3 -o /dev/null "$PING_URL"
exit $rc

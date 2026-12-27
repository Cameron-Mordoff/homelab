#!/bin/bash
# =============================================================================
# updates-card.sh - one Discord card a week with the updates that are waiting
#
# Two kinds of containers, two questions:
#
#   floating tag (latest)    does Unraid's own nightly check see a newer image?
#   pinned tag (1.2.3)       which versions came out since? Unraid and most update
#                            checkers call these "up to date" forever, because the
#                            tag itself never changes. Here the releases on GitHub
#                            are compared with the running version.
#
# The card shows what is behind, from which version to which, and reads the release
# notes of everything in between: security fixes come first, then big steps that
# deserve a look at the notes before updating. Unraid itself and its plugins are
# included. Links to the release notes are below the picture.
#
# Run it daily: Monday posts a new card, the other days update that card, so a row
# disappears once you've done the update.
#
# It updates nothing itself.
#
#   bash updates-card.sh --print              # the list as text, posts and saves nothing
#   bash updates-card.sh --print card.png     # also draws the picture
#
# Schedule from the User Scripts plugin, after Unraid's own check: 25 9 * * *
# Webhook URL goes in CONF_FILE (never in this repo). Anything in CONFIG below can
# be overridden there too:
#   DISCORD_UPDATES_WEBHOOK="https://discord.com/api/webhooks/..."
# Keep the channel private: the card tells which programs are missing security fixes.
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
CONF_FILE="${CONF_FILE:-/boot/config/plugins/user.scripts/updates-card.conf}"
STATE_DIR="/boot/config/plugins/user.scripts/updates-card"     # message id and what it shows, written on change only
NEW_CARD_DAY=1                # 1 = Monday
RENDERER_CONTAINER="grafana-renderer"              # its AUTH_TOKEN is read from the container; "" = text only
RENDERER_URL="http://localhost:8082/render"
UNRAID_STATUS="/var/lib/docker/unraid-update-status.json"      # result of Unraid's nightly container check
ICONS="/var/lib/docker/unraid/images"
SKIP=""                       # container names to leave out, separated by spaces
TITLES="
bookstack=BookStack
bookstack-db=BookStack database
community.applications=Community Applications
dynamix.unraid.net=Unraid Connect
grafana-renderer=Grafana Image Renderer
radarr-4k=Radarr 4K
watchstate=WatchState
"                             # nicer names than the container's own
PING_URL=""                   # opened after every good run, so something notices when this stops

# Where the releases of pinned images are: image=owner/repo on GitHub. Images that build
# someone else's program point to that program, because that's where the notes are.
# A pinned image that isn't listed is named on the card as "not checked".
REPOS="
arabcoders/watchstate=arabcoders/watchstate
crazymax/diun=crazy-max/diun
crocodilestick/calibre-web-automated=crocodilestick/Calibre-Web-Automated
garethgeorge/backrest=garethgeorge/backrest
grafana/grafana=grafana/grafana
grafana/grafana-image-renderer=grafana/grafana-image-renderer
haveagitgat/tdarr=HaveAGitGat/Tdarr
homebridge/homebridge=homebridge/docker-homebridge
hotio/radarr=Radarr/Radarr
hotio/sonarr=Sonarr/Sonarr
jellyfin/jellyfin=jellyfin/jellyfin
linuxserver/bookstack=BookStackApp/BookStack
linuxserver/mariadb=linuxserver/docker-mariadb
louislam/uptime-kuma=louislam/uptime-kuma
maintainerr/maintainerr=Maintainerr/Maintainerr
qmcgaw/gluetun=qdm12/gluetun
seerr-team/seerr=seerr-team/seerr
vaultwarden/server=dani-garcia/vaultwarden
"
END_OF_LIFE="influxdb:1.8"    # pinned on purpose, no newer version of that line will come
# -----------------------------------------------------------------------------

[ -f "$CONF_FILE" ] && . "$CONF_FILE"
[ "$1" = "--print" ] || [ -n "$DISCORD_UPDATES_WEBHOOK" ] || { echo "DISCORD_UPDATES_WEBHOOK not set in $CONF_FILE"; exit 1; }
exec 9> /tmp/updates-card.lock; flock -n 9 || { echo "already running"; exit 0; }

BRIDGE_IP=$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null)
RENDER_TOKEN=$([ -n "$RENDERER_CONTAINER" ] && docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$RENDERER_CONTAINER" 2>/dev/null | sed -n 's/^AUTH_TOKEN=//p')
export DISCORD_UPDATES_WEBHOOK STATE_DIR NEW_CARD_DAY RENDERER_URL UNRAID_STATUS ICONS SKIP TITLES REPOS END_OF_LIFE BRIDGE_IP RENDER_TOKEN

python3 - "$@" <<'PY'
import concurrent.futures, datetime, hashlib, html, http.server, json, os, re, subprocess, sys, threading, time, urllib.error, urllib.parse, urllib.request, uuid
from pathlib import Path

E = os.environ
PRINT = "--print" in sys.argv
CYAN, RED, GREEN = 0x22A7B8, 0xFF6B7A, 0x35D399
SECURITY = re.compile(r"\bCVE-\d{4}-\d+|\bGHSA-[\w-]+|security[ -](fix|issue|vulnerabilit|advisor|release|patch|hardening)|\bvulnerabilit", re.I)
BREAKING = re.compile(r"\bbreaking[ -]changes?\b", re.I)
NOTHING = re.compile(r"\bno\b[^.\n]{0,30}(breaking|security|vulnerabilit)", re.I)
today = datetime.date.today()


# ----------------------------- versions --------------------------------------
def version(tag):
    """'v26.09.2-ls294' -> (26, 9, 2). None for tags that aren't a finished version."""
    tag = re.sub(r"(-r\d+)?-ls\d+$|-slim$|^release-|^v(?=\d)", "", tag)
    return tuple(int(n) for n in re.split(r"[.-]", tag)) if re.fullmatch(r"\d+([.-]\d+){1,3}", tag) else None


def shown(tag):
    return re.sub(r"(-r\d+)?-ls\d+$|-slim$|^release-|^v(?=\d)", "", tag)


def image_parts(image):
    """'lscr.io/linuxserver/bookstack:v1' -> ('linuxserver/bookstack', 'v1')"""
    path, _, tag = image.partition("@")[0].rpartition(":") if ":" in image.split("/")[-1] else (image, "", "latest")
    first, _, rest = path.partition("/")
    return (rest if "." in first or ":" in first else path), tag


# ----------------------------- looking ---------------------------------------
def releases(repo):
    """Finished releases, newest first. OSError when GitHub doesn't answer."""
    req = urllib.request.Request(f"https://api.github.com/repos/{repo}/releases?per_page=100",
                                 headers={"User-Agent": "updates-card", "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=25) as r:
        return [{"v": version(x["tag_name"]), "tag": x["tag_name"], "url": x["html_url"], "body": x["body"] or "",
                 "day": datetime.date.fromisoformat(x["published_at"][:10])}
                for x in json.load(r) if not x["draft"] and not x["prerelease"] and version(x["tag_name"])]


def mentions(pattern, notes):
    """True if a line of the notes matches, leaving out 'no breaking changes' and the like."""
    return any(pattern.search(line) and not NOTHING.search(line) for line in notes.splitlines())


def containers():
    names = subprocess.run(["docker", "ps", "--format", "{{.Names}}\t{{.Image}}"], capture_output=True, text=True, check=True).stdout
    return sorted((line.split("\t") for line in names.splitlines()), key=lambda c: c[0].lower())


def newer(a, b):
    nums = lambda s: [int(n) for n in re.findall(r"\d+", s)]
    return nums(a) > nums(b)


def unraid_itself():
    rows = []
    try:
        new = json.loads(Path("/tmp/unraidcheck/result.json").read_text())
        have = re.search(r'"(.+)"', Path("/etc/unraid-version").read_text())[1]
        if new.get("isNewer") and newer(new["version"], have):
            rows.append({"name": "Unraid", "from": have, "to": new["version"], "url": "https://docs.unraid.net/unraid-os/release-notes/",
                         "day": datetime.date.fromisoformat(new["date"]), "count": 1, "security": False, "careful": True, "icon": ""})
    except (OSError, ValueError, KeyError, TypeError):
        pass
    plugins = []
    find = lambda text, key: (re.search(rf'<!ENTITY\s+{key}\s+"([^"]+)"', text) or [0, ""])[1]
    for have in sorted(Path("/var/log/plugins").glob("*.plg")):
        try:
            a, b = have.read_text(errors="replace"), (Path("/tmp/plugins") / have.name).read_text(errors="replace")
        except OSError:
            continue
        if newer(find(b, "version"), find(a, "version")):
            plugins.append(find(a, "name") or have.stem)
    return rows, plugins


def look():
    repos = dict(line.split("=", 1) for line in E["REPOS"].split())
    try:
        status = json.loads(Path(E["UNRAID_STATUS"]).read_text())
        fresh = time.time() - Path(E["UNRAID_STATUS"]).stat().st_mtime < 3 * 86400
    except (OSError, ValueError):
        status, fresh = {}, False
    rows, current, unknown, pinned = [], 0, [], []
    for name, image in containers():
        path, tag = image_parts(image)
        if name in E["SKIP"].split() or tag == "local" or image.startswith("local/") or image in E["END_OF_LIFE"].split():
            continue
        if version(tag):
            (pinned.append((name, tag, repos[path.lower()])) if path.lower() in repos else unknown.append(name))
            continue
        seen = (status.get(image) or status.get(f"{image}:latest") or {}).get("status")
        if not fresh or seen not in ("true", "false"):
            unknown.append(name)
        elif seen == "true":
            current += 1
        else:
            rows.append({"name": name, "from": "", "to": "", "url": "", "day": None, "count": 0, "security": False, "careful": False, "icon": name})
    with concurrent.futures.ThreadPoolExecutor(6) as pool:
        asked = {repo: pool.submit(releases, repo) for repo in {p[2] for p in pinned}}
    failed = 0
    for name, tag, repo in pinned:
        try:
            found = [r for r in asked[repo].result() if len(r["v"]) >= 2]
        except (OSError, ValueError, KeyError) as err:
            print(f"{repo}: {err!r}", file=sys.stderr)
            unknown.append(name)
            failed += 1
            continue
        have = version(tag)
        after = {r["v"]: r for r in reversed(found) if r["v"] > have and (r["v"][0] > 1999) == (have[0] > 1999)}      # 2026-11-15 is no successor of 1.8
        if not after:
            current += 1 if found else 0
            unknown += [] if found else [name]
            continue
        top = after[max(after)]
        fixes = [r["day"] for r in after.values() if mentions(SECURITY, r["body"])]
        rows.append({"name": name, "from": shown(tag), "to": shown(top["tag"]), "url": top["url"], "day": min(fixes or [top["day"]]), "count": len(after), "icon": name,
                     "security": bool(fixes), "careful": max(after)[0] != have[0] or any(mentions(BREAKING, r["body"]) for r in after.values())})
    if pinned and failed == len(pinned):
        raise SystemExit("GitHub didn't answer for any program, nothing posted")
    system, plugins = unraid_itself()
    rows = system + rows
    rows.sort(key=lambda r: (not r["security"], r["day"].isoformat() if r["security"] else "", -r["count"], r["name"].lower()))   # the longest open fix first
    return rows, current, sorted(unknown, key=str.lower), plugins


# ----------------------------- the picture -----------------------------------
CSS = """
*{box-sizing:border-box;margin:0}html{background:#090d1a}
body{width:1080px;padding:44px;font-family:Inter,sans-serif;color:#f3f6ff}
body::before{content:"";position:absolute;z-index:-1;left:0;top:0;width:1080px;height:560px;background:
 radial-gradient(900px 420px at 88% -12%,#33246d99,transparent 70%),radial-gradient(800px 420px at 0% 0%,#0d4a5c88,transparent 65%)}
.eyebrow{font-size:25px;font-weight:600;letter-spacing:.2em;color:#67e8f0}
h1{font-size:52px;font-weight:700;letter-spacing:-.02em;line-height:1.2;margin-top:6px}
h2{font-size:27px;font-weight:600;color:#a3aeca;margin:32px 0 14px}h2.s{color:#ff97a2}
.list{display:grid;gap:10px}.two{grid-template-columns:1fr 1fr;gap:12px}
.one{display:flex;align-items:center;gap:20px;background:#0f1526;border:1px solid #1f2942;border-radius:18px;padding:12px 24px 12px 14px;min-width:0}
.one.sec{border-color:#ff6b7a66}
.ic{width:58px;height:58px;border-radius:13px;flex:none;object-fit:contain;background:#19213a;padding:7px;display:flex;align-items:center;justify-content:center;
 font-size:28px;font-weight:700;color:#67e8f0}
.nm{font-size:29px;font-weight:650;letter-spacing:-.01em;white-space:nowrap}.st{font-size:23px;color:#a3aeca;white-space:nowrap}
.sec .nm{width:330px}.vs{margin-left:auto;white-space:nowrap;font-size:27px;font-weight:600;font-variant-numeric:tabular-nums}
.two .vs{margin:2px 0 0;font-size:24px}.vs i{font-style:normal;color:#8d99b8;font-weight:500}.vs svg{margin:0 9px;vertical-align:-3px}
.tag{font-size:20px;font-weight:600;border-radius:8px;padding:3px 11px;background:#ffb64824;color:#ffc978;white-space:nowrap}
.two .tag{margin-left:12px;vertical-align:3px;font-size:18px;padding:2px 9px}
.foot{margin-top:26px;font-size:25px;color:#a3aeca;line-height:1.45}
"""
ARROW = '<svg width="26" height="22" viewBox="0 0 26 22" fill="none" stroke="#67e8f0" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M3 11h19M15 4l7 7-7 7"/></svg>'
plural = lambda n, word: f"{n} {word}{'' if n == 1 else 's'}"


titles = dict(line.split("=", 1) for line in E["TITLES"].strip().splitlines())


def title_of(name):
    """'binhex-prowlarr' -> 'Prowlarr', 'UptimeKuma' -> 'Uptime Kuma'"""
    plain = re.sub(r"(?<=[a-z])(?=[A-Z])", " ", re.sub(r"^binhex-", "", name)) if re.fullmatch(r"[A-Z][a-z]+[A-Z][a-z]+", name) else re.sub(r"^binhex-", "", name).replace("-", " ")
    return titles.get(name) or plain[:1].upper() + plain[1:]


def headline(rows):
    sec = sum(r["security"] for r in rows)
    if not rows:
        return "Everything is up to date"
    return f"{plural(len(rows), 'update')} waiting" + (f", {sec} with security fixes" if sec else "")


def small_print(current, unknown, plugins):
    return " · ".join(p for p in (f"{plural(current, 'other container')} up to date" if current else "",
                                  f"Plugin updates: {', '.join(title_of(p) for p in plugins)}" if plugins else "",
                                  f"Not checked: {', '.join(title_of(u) for u in unknown)}" if unknown else "") if p)


def draw(rows, current, unknown, plugins):
    if not (E["RENDER_TOKEN"] and E["BRIDGE_IP"]):
        return None
    esc = lambda v: html.escape(str(v))
    icons, full, small = {}, "", ""
    for n, r in enumerate(rows):
        try:
            data = (Path(E["ICONS"]) / f"{r['icon']}-icon.png").read_bytes()
        except OSError:
            data = b""
        kind = next((k for start, k in ((b"\x89PNG", "image/png"), (b"\xff\xd8\xff", "image/jpeg"), (b"RIFF", "image/webp"), (b"<", "image/svg+xml"))
                     if data.lstrip().startswith(start) and (k != "image/svg+xml" or b"<svg" in data[:2000])), "")      # not every file called .png is one
        if kind:
            icons[f"/{n}"] = kind, data
        pic = f'<img class="ic" src="/{n}">' if kind else f'<div class="ic">{esc(title_of(r["name"])[:1])}</div>'
        tag = '<span class="tag">Read the notes first</span>' if r["careful"] else ""
        name, steps = f'<div class="nm">{esc(title_of(r["name"]))}', f'<i>{esc(r["from"])}</i>{ARROW}{esc(r["to"])}' if r["to"] else "<i>A newer image is ready</i>"
        if r["security"]:
            full += f'<div class="one sec">{pic}<div>{name}</div><div class="st">Fix available since {r["day"]:%B} {r["day"].day}</div></div>{tag}<div class="vs">{steps}</div></div>'
        else:
            small += f'<div class="one">{pic}<div>{name}{tag.replace("Read the notes first", "Big step")}</div><div class="vs">{steps}</div></div></div>'
    page = (f'<!doctype html><meta charset="utf-8"><style>{CSS}</style><div class="eyebrow">UPDATES</div><h1>{esc(headline(rows))}</h1>'
            + (f'<h2 class="s">These close security holes</h2><div class="list">{full}</div>' if full else "")
            + (f'<h2>{"Also waiting" if full else "Waiting"}</h2><div class="list two">{small}</div>' if small else "")
            + f'<div class="foot">{esc(small_print(current, unknown, plugins))}</div>').encode()

    class Page(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            kind, data = ("text/html; charset=utf-8", page) if self.path == "/" else icons.get(self.path, ("text/plain", b""))
            self.send_response(200 if data else 404)
            self.send_header("Content-Type", kind)
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *_):
            pass

    try:
        srv = http.server.ThreadingHTTPServer((E["BRIDGE_IP"], 0), Page)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        query = urllib.parse.urlencode({"url": f"http://{E['BRIDGE_IP']}:{srv.server_port}/", "width": 1080, "height": -1,
                                        "deviceScaleFactor": 1, "timeout": 30, "encoding": "png"})
        with urllib.request.urlopen(urllib.request.Request(f"{E['RENDERER_URL']}?{query}", headers={"X-Auth-Token": E["RENDER_TOKEN"]}), timeout=45) as r:
            png = r.read()
        srv.shutdown()
    except OSError as err:
        print(f"drawing failed, using text: {err}", file=sys.stderr)
        return None
    return png if png.startswith(b"\x89PNG") else None


# ----------------------------- the card --------------------------------------
def md(text):
    return re.sub(r"([\\*_~`|>#\[\]()])", r"\\\1", str(text))


def card(rows, current, unknown, plugins, picture):
    parts = []
    if picture:
        parts.append({"type": 12, "items": [{"media": {"url": "attachment://updates.png"}, "description": headline(rows)}]})
    else:
        lines = [f"**{md(title_of(r['name']))}**" + (f" {md(r['from'])} → {md(r['to'])}" if r["to"] else "") + (" · security fixes" if r["security"] else "")
                 + (" · read the notes first" if r["careful"] else "") for r in rows]
        parts.append({"type": 10, "content": f"### {headline(rows)}\n" + "\n".join(lines) + f"\n-# {md(small_print(current, unknown, plugins))}"})
    links = [f"[{md(title_of(r['name']))}]({r['url']})" for r in rows if r["url"]]
    if links:
        parts.append({"type": 10, "content": "**Release notes**\n" + " · ".join(links)})
    return {"type": 17, "accent_color": RED if any(r["security"] for r in rows) else CYAN if rows else GREEN, "components": parts}


def send(method, path, body, png):
    """Returns the message, or None if it's gone."""
    payload = {"flags": 1 << 15, "allowed_mentions": {"parse": []}, "components": [body], "attachments": [{"id": 0, "filename": "updates.png"}] if png else []}
    edge = uuid.uuid4().hex
    data = f'--{edge}\r\nContent-Disposition: form-data; name="payload_json"\r\nContent-Type: application/json\r\n\r\n{json.dumps(payload)}\r\n'.encode()
    if png:
        data += f'--{edge}\r\nContent-Disposition: form-data; name="files[0]"; filename="updates.png"\r\nContent-Type: image/png\r\n\r\n'.encode() + png + b"\r\n"
    data += f"--{edge}--\r\n".encode()
    req = urllib.request.Request(f"{E['DISCORD_UPDATES_WEBHOOK']}{path}with_components=true", method=method, data=data,
                                 headers={"Content-Type": f"multipart/form-data; boundary={edge}", "User-Agent": "DiscordBot (https://github.com, 1.0)"})
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.load(r)
        except urllib.error.HTTPError as err:
            if err.code == 404 and method == "PATCH":
                return None
            if attempt == 2 or err.code not in (429, 502, 503):
                raise SystemExit(f"Discord said {err.code}: {err.read()[:300].decode(errors='replace')}") from None
            time.sleep(min(float(err.headers.get("Retry-After") or 2), 10))


rows, current, unknown, plugins = look()
if PRINT:
    print(headline(rows))
    for r in rows:
        print(f"  {title_of(r['name']):24}{r['from']:>14} -> {r['to']:14}{plural(r['count'], 'version'):>12}  {r['day'] or ''}  "
              + ", ".join(w for w, on in (("security", r["security"]), ("read the notes", r["careful"])) if on))
    print(small_print(current, unknown, plugins))
    if sys.argv[-1].endswith(".png"):
        png = draw(rows, current, unknown, plugins)
        Path(sys.argv[-1]).write_bytes(png or b"")
        Path(sys.argv[-1] + ".json").write_text(json.dumps(card(rows, current, unknown, plugins, bool(png))))
    raise SystemExit

folder = Path(E["STATE_DIR"])
try:
    state = json.loads((folder / "state.json").read_text())
except (OSError, ValueError):
    state = {}
# The card's week starts on NEW_CARD_DAY.
week = (today - datetime.timedelta(days=(today.isoweekday() - int(E["NEW_CARD_DAY"])) % 7)).isoformat()
content = hashlib.sha1(json.dumps([[r["name"], r["from"], r["to"], r["security"], r["careful"]] for r in rows] + [current, unknown, plugins]).encode()).hexdigest()
if state.get("week") == week and (state.get("content") == content or state.get("gone")):
    print("nothing new")
    raise SystemExit
png = draw(rows, current, unknown, plugins)
body = card(rows, current, unknown, plugins, bool(png))
if state.get("week") == week:
    state["gone"] = send("PATCH", f"/messages/{state['message']}?", body, png) is None      # deleted by hand: wait for the next week
else:
    state = {"week": week, "message": send("POST", "?wait=true&", body, png)["id"]}
state["content"] = content
folder.mkdir(parents=True, exist_ok=True)
(folder / "state.tmp").write_text(json.dumps(state))
(folder / "state.tmp").replace(folder / "state.json")
print(headline(rows))
PY
rc=$?
[ $rc = 0 ] && [ "$1" != "--print" ] && [ -n "$PING_URL" ] && curl -fsS -m 10 --retry 3 -o /dev/null "$PING_URL"
exit $rc

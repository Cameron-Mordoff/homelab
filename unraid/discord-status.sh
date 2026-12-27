#!/bin/bash
# =============================================================================
# discord-status.sh - one live server status card in a Discord channel
#
# Draws the card as an image and edits the SAME message every run (Discord
# webhooks can edit their own messages), so the channel always shows one current
# card instead of a growing log: Plex, internet, services, storage, backups.
#
# The image is a small HTML page drawn by the Grafana image renderer, which is a
# headless browser. The page is served for a few seconds on Docker's own network,
# where only containers can reach it. If anything about that fails, the same facts
# are posted as text, so the card is never missing.
#
# A new message is posted only when there is none yet or Discord says the old one
# is gone (404). Any other failed edit is retried, then left for the next run:
# posting again on a passing error would strand the old card in the channel.
#
# Cheap by design, because it runs every 5 minutes:
#   - never wakes sleeping disks (storage comes from Unraid's disks.ini)
#   - writes to flash only when it has to post a new message (message id)
#   - asks the off-site repo for snapshot ages at most every BACKUP_EVERY_MIN
#
#   bash discord-status.sh --print    # draw to CACHE_DIR/card.png, post nothing
#
# Schedule from the User Scripts plugin: */5 * * * *
# Webhook URL goes in CONF_FILE (never in this repo). Anything in CONFIG below can be
# overridden there too:
#   DISCORD_STATUS_WEBHOOK="https://discord.com/api/webhooks/..."
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
CONF_FILE="${CONF_FILE:-/boot/config/plugins/user.scripts/discord-status.conf}"
STATE_DIR="/boot/config/plugins/user.scripts/discord-status"   # message id
CACHE_DIR="/tmp/discord-status"                                 # RAM, per boot
LOGO_FILE="$STATE_DIR/logo.png"             # optional, square, about 256 px

HOST_IP="192.168.1.10"
PLEX_URL="http://$HOST_IP:32400"
TAUTULLI_URL="http://$HOST_IP:8181"
TAUTULLI_CONFIG="/mnt/cache/appdata/tautulli/config.ini"
INFLUX_URL="http://$HOST_IP:8086"; INFLUX_DB="unifi"
BACKREST_CONTAINER="backrest"
BACKREST_CONFIG="/mnt/user/appdata/backrest/config/config.json"
BACKUP_EVERY_MIN=30
BACKUP_MAX_AGE_HOURS=170                    # matches health-report.sh
BACKUP_PLAN_MAX_AGE="vaultwarden=26"
declare -A BACKUP_LABEL=([vaultwarden]="Passwords" [home-videos]="Home videos" [appdata-archives]="App data")
RENDERER_CONTAINER="grafana-renderer"
RENDERER_URL="http://127.0.0.1:8082/render"

CACHE_WARN_PCT=80;  CACHE_ALERT_PCT=90
ARRAY_WARN_PCT=85;  ARRAY_ALERT_PCT=95
CPU_WARN_C=75
LATENCY_WARN_MS=50
# -----------------------------------------------------------------------------

PRINT_ONLY=false; [ "$1" = "--print" ] && PRINT_ONLY=true
[ -f "$CONF_FILE" ] && . "$CONF_FILE"
$PRINT_ONLY || [ -n "$DISCORD_STATUS_WEBHOOK" ] || { echo "DISCORD_STATUS_WEBHOOK not set in $CONF_FILE"; exit 1; }
mkdir -p "$STATE_DIR" "$CACHE_DIR"
exec 9> "$CACHE_DIR/lock"; flock -n 9 || { echo "already running"; exit 0; }   # two at once could post twice

LEVEL=0                                       # 0 ok, 1 warning, 2 problem
ISSUES=()
flag() { [ "$1" -gt "$LEVEL" ] && LEVEL=$1; ISSUES+=("$2"); }
NOW=$(date +%s)

# ----------------------------- Server ----------------------------------------
mem_total=$(awk '/^MemTotal/ {print $2}' /proc/meminfo); mem_avail=$(awk '/^MemAvailable/ {print $2}' /proc/meminfo)
mem_pct=$(( (mem_total - mem_avail) * 100 / mem_total ))
cpu_c=""
for d in /sys/class/hwmon/hwmon*; do
    [ "$(cat "$d/name" 2>/dev/null)" = coretemp ] && cpu_c=$(( $(cat "$d/temp1_input") / 1000 )) && break
done
[ -n "$cpu_c" ] && [ "$cpu_c" -ge "$CPU_WARN_C" ] && flag 1 "CPU ${cpu_c}°C"
up_s=$(cut -d. -f1 /proc/uptime)
plural() { [ "$1" = 1 ] && echo "1 $2" || echo "$1 ${2}s"; }
if   [ "$up_s" -ge 172800 ]; then UPTIME=$(plural $((up_s / 86400)) day)
elif [ "$up_s" -ge 7200 ];   then UPTIME=$(plural $((up_s / 3600)) hour)
else UPTIME=$(plural $((up_s / 60)) minute); fi

# ----------------------------- Storage ---------------------------------------
mdstate=$(mdcmd status 2>/dev/null | sed -n 's/^mdState=//p')
[ "$mdstate" = STARTED ] || flag 2 "Array not started"
read -r arr_size arr_free < <(awk -F= '
    /^\[/ {if (t=="Data") {s+=sz; f+=fr}; t=sz=fr=""} { v=substr($0,index($0,"=")+1); gsub(/"/,"",v) }
    $1=="type"{t=v} $1=="fsSize"{sz=v} $1=="fsFree"{fr=v}
    END {if (t=="Data") {s+=sz; f+=fr}; print s+0, f+0}' /var/local/emhttp/disks.ini)
arr_pct=$(( arr_size > 0 ? (arr_size - arr_free) * 100 / arr_size : 0 ))
cache_pct=$(df --output=pcent /mnt/cache 2>/dev/null | tail -1 | tr -dc '0-9')
if   [ "${cache_pct:-0}" -ge "$CACHE_ALERT_PCT" ]; then flag 2 "Cache ${cache_pct}% full"
elif [ "${cache_pct:-0}" -ge "$CACHE_WARN_PCT" ];  then flag 1 "Cache ${cache_pct}% full"; fi
if   [ "$arr_pct" -ge "$ARRAY_ALERT_PCT" ]; then flag 2 "Array ${arr_pct}% full"
elif [ "$arr_pct" -ge "$ARRAY_WARN_PCT" ];  then flag 1 "Array ${arr_pct}% full"; fi
disk_err=$(awk -F= '$1=="numErrors" {gsub(/"/,"",$2); s+=$2} END {print s+0}' /var/local/emhttp/disks.ini)
[ "$disk_err" -gt 0 ] && flag 2 "$disk_err disk read/write errors"
parity=""
if last=$(tail -1 /boot/config/parity-checks.log 2>/dev/null) && [ -n "$last" ]; then
    pdate=$(echo "$last" | cut -d'|' -f1 | awk '{print $2" "$3" "$1" "$4}')
    parity=$(( (NOW - $(date -d "$pdate" +%s 2>/dev/null || echo "$NOW")) / 86400 ))
fi
ARR_FREE=$(awk -v k="$arr_free" 'BEGIN { t = k / 1073741824; printf (t >= 10 ? "%.0f TiB" : "%.1f TiB"), t }')

# ----------------------------- Containers ------------------------------------
running=$(docker ps --format '{{.Names}}' 2>/dev/null)
existing=$(docker ps -a --format '{{.Names}}' 2>/dev/null)
down=(); svc_total=0
while read -r c _; do
    [ -n "$c" ] && grep -qxF -- "$c" <<< "$existing" || continue
    svc_total=$((svc_total + 1))
    grep -qxF -- "$c" <<< "$running" || down+=("$c")
done < /var/lib/docker/unraid-autostart
unhealthy=$(docker ps --filter health=unhealthy --format '{{.Names}}' | paste -sd, -)
join() { local out; out=$(printf ', %s' "$@"); echo "${out:2}"; }
SVC_NOTE="All running"
[ -n "$unhealthy" ] && { SVC_NOTE="Unhealthy: ${unhealthy//,/, }"; flag 1 "$SVC_NOTE"; }
[ ${#down[@]} -gt 0 ] && { SVC_NOTE="Stopped: $(join "${down[@]}")"; flag 2 "$SVC_NOTE"; }

# ----------------------------- Backups (cached) ------------------------------
BCACHE="$CACHE_DIR/backups.txt"
if [ ! -s "$BCACHE" ] || [ $(( NOW - $(stat -c %Y "$BCACHE") )) -ge $(( BACKUP_EVERY_MIN * 60 )) ]; then
    repo=$(jq -c '.repos[0]' "$BACKREST_CONFIG" 2>/dev/null)
    snaps=$(
        export RESTIC_REPOSITORY RESTIC_PASSWORD
        RESTIC_REPOSITORY=$(jq -r '.uri' <<< "$repo"); RESTIC_PASSWORD=$(jq -r '.password' <<< "$repo")
        pass=(-e RESTIC_REPOSITORY -e RESTIC_PASSWORD)
        while IFS= read -r kv; do [ -n "$kv" ] && export "${kv?}" && pass+=(-e "${kv%%=*}"); done < <(jq -r '.env[]?' <<< "$repo")
        timeout 120 docker exec "${pass[@]}" "$BACKREST_CONTAINER" restic snapshots --json --no-lock 2>/dev/null)
    if echo "$snaps" | jq -e 'type == "array"' >/dev/null 2>&1; then
        echo "$snaps" | jq -r 'map(. as $s | ($s.tags // [])[] | select(startswith("plan:")) | {p: .[5:], t: $s.time})
                              | group_by(.p)[] | max_by(.t) | "\(.p) \(.t)"' > "$BCACHE.new" && mv "$BCACHE.new" "$BCACHE"
    else
        echo "ERROR repo-unreachable" > "$BCACHE"
    fi
fi
BACKUPS='[]'; repo_ok=true
while read -r plan t; do
    [ -n "$plan" ] || continue
    if [ "$plan" = ERROR ]; then repo_ok=false; flag 2 "Off-site backups can't be reached"; break; fi
    hrs=$(( (NOW - $(date -d "$t" +%s)) / 3600 ))
    max=$(echo "$BACKUP_PLAN_MAX_AGE" | tr ' ' '\n' | sed -n "s/^$plan=//p"); max=${max:-$BACKUP_MAX_AGE_HOURS}
    age=$([ "$hrs" -ge 48 ] && plural $((hrs / 24)) day || plural "$hrs" hour)
    label=${BACKUP_LABEL[$plan]:-$plan}
    late=false; [ "$hrs" -gt "$max" ] && { late=true; flag 2 "Backup overdue: $label, last one $age ago"; }
    BACKUPS=$(jq -c --arg n "$label" --arg a "$age ago" --argjson l $late --argjson h "$hrs" '. + [{name: $n, age: $a, late: $l, hrs: $h}] | sort_by(.hrs)' <<< "$BACKUPS")
done < "$BCACHE"

# ----------------------------- Plex ------------------------------------------
plex_up=true
[ "$(curl -s -m 10 -o /dev/null -w '%{http_code}' "$PLEX_URL/identity")" = 200 ] || { plex_up=false; flag 2 "Plex is not responding"; }
tk=$(grep -m1 '^api_key' "$TAUTULLI_CONFIG" 2>/dev/null | sed 's/.*= *//')
streams=$(curl -s -m 10 "$TAUTULLI_URL/api/v2?apikey=$tk&cmd=get_activity" | jq -r '.response.data.stream_count // empty' 2>/dev/null)
if   ! $plex_up;                then PLEX_NOTE="Not responding"
elif [ -z "$streams" ];         then PLEX_NOTE="Viewer count unavailable"; flag 1 "Tautulli is not responding"
elif [ "$streams" = 0 ];        then PLEX_NOTE="Nobody watching"
else PLEX_NOTE="$streams watching now"; fi

# ----------------------------- Internet --------------------------------------
influx() { curl -s -m 10 "$INFLUX_URL/query" --data-urlencode "db=$INFLUX_DB" --data-urlencode "q=$1"; }
wan=$(influx "SELECT mean(\"latency_average\"), mean(\"availability\") FROM \"usg_wan_monitors\" WHERE \"type\" = 'icmp' AND time > now() - 10m" \
      | jq -r '.results[0].series[0].values[0] | "\(.[1] // "") \(.[2] // "")"' 2>/dev/null)
read -r lat avail <<< "$wan"
if [ -n "$lat" ] && [ -n "$avail" ]; then
    lat=$(printf '%.0f' "$lat"); avail=$(printf '%.0f' "$avail")
    [ "$lat" -gt "$LATENCY_WARN_MS" ] && flag 1 "Internet is slow: ${lat} ms"
    [ "$avail" -lt 98 ] && flag 1 "Internet is dropping out: ${avail}% available"
else
    lat=""; flag 1 "No data from the internet monitor"
fi
LAT_DAY=$(influx "SELECT mean(\"latency_average\") FROM \"usg_wan_monitors\" WHERE \"type\" = 'icmp' AND time > now() - 24h GROUP BY time(30m) fill(none)" \
      | jq -c '[.results[0].series[0].values[]? | .[1] | numbers]' 2>/dev/null)

# ----------------------------- Card data -------------------------------------
case $LEVEL in
    0) HEAD="All systems operational"; color=3527577 ;;
    1) HEAD="Running, with a warning";  color=16758344 ;;
    *) HEAD="Something needs attention"; color=16739194 ;;
esac
issues=$(printf '%s\n' "${ISSUES[@]}" | jq -Rnc '[inputs | select(length > 0)]')

data=$(jq -nc --arg name "$(hostname)" --arg head "$HEAD" --argjson level "$LEVEL" --argjson issues "$issues" \
    --argjson plex_up $plex_up --arg plex_note "$PLEX_NOTE" --arg lat "$lat" --argjson lat_day "${LAT_DAY:-[]}" \
    --argjson svc_up $((svc_total - ${#down[@]})) --argjson svc_total "$svc_total" --arg svc_note "$SVC_NOTE" \
    --argjson arr "$arr_pct" --arg arr_free "$ARR_FREE" --argjson arr_warn "$ARRAY_WARN_PCT" --argjson arr_alert "$ARRAY_ALERT_PCT" \
    --argjson cache "${cache_pct:-0}" --argjson cache_warn "$CACHE_WARN_PCT" --argjson cache_alert "$CACHE_ALERT_PCT" \
    --argjson backups "$BACKUPS" --argjson repo_ok $repo_ok \
    --arg up "$UPTIME" --arg cpu "$cpu_c" --arg mem "$mem_pct" --arg parity "$parity" '$ARGS.named')

# ----------------------------- Draw ------------------------------------------
CARD="$CACHE_DIR/card.png"; rm -f "$CARD"
RENDER_TOKEN=$(docker inspect "$RENDERER_CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n 's/^AUTH_TOKEN=//p')
BRIDGE_IP=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null)
export RENDER_TOKEN BRIDGE_IP RENDERER_URL LOGO_FILE CARD
if ! CARD_DATA="$data" timeout 60 python3 - <<'PY'
import base64, html, http.server, json, os, threading, urllib.parse, urllib.request

d = json.loads(os.environ["CARD_DATA"])
e = lambda v: html.escape(str(v))
OK, WARN, BAD = "#35d399", "#ffb648", "#ff6b7a"
state = [OK, WARN, BAD][d["level"]]

CSS = """
*{box-sizing:border-box;margin:0}html{background:#090d1a}
body{width:1080px;padding:44px;font-family:Inter,sans-serif;color:#f3f6ff}
body::before{content:"";position:absolute;z-index:-1;left:0;top:0;width:1080px;height:560px;background:
 radial-gradient(900px 420px at 88% -12%,#33246d99,transparent 70%),
 radial-gradient(800px 420px at 0% 0%,#0d4a5c88,transparent 65%)}
.row{display:flex;align-items:center}.mut{color:#a3aeca}
.eyebrow{font-size:25px;font-weight:600;letter-spacing:.2em;color:#67e8f0}
h1{font-size:52px;font-weight:700;letter-spacing:-.02em;line-height:1.2}
.dot{margin:0 14px 0 auto;width:26px;height:26px;border-radius:50%}
.grid{display:grid;gap:20px;margin-top:20px}
.tile{background:#0f1526;border:1px solid #1f2942;border-radius:22px;padding:26px 28px;min-width:0}
.lab,.sub{font-size:26px;color:#a3aeca}.lab{font-weight:500}
.sub.fit{margin-top:16px;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
.big{font-size:62px;font-weight:650;letter-spacing:-.02em;line-height:1.12;white-space:nowrap}
.big small{font-size:32px;font-weight:500;color:#a3aeca;letter-spacing:0;margin-left:8px}
.item{font-size:30px;font-weight:600}.bar{height:14px;border-radius:7px;background:#1d2740;overflow:hidden;margin-top:12px}
.bar i{display:block;height:100%;border-radius:7px}
.issue{font-size:30px;font-weight:600;gap:16px;padding:6px 0;align-items:flex-start;line-height:1.35}
.foot{display:flex;justify-content:space-between;margin-top:26px;font-size:25px;color:#a3aeca}
"""

def icon(good, colour=None):
    path = "M5 12.5l4.5 4.5L19 7.5" if good else "M12 5v9M12 18.5v.5"
    return (f'<svg width="30" height="30" viewBox="0 0 24 24" fill="none" stroke="{colour or (OK if good else BAD)}" '
            f'stroke-width="3" stroke-linecap="round" stroke-linejoin="round" style="flex:none;margin-top:4px"><path d="{path}"/></svg>')

def meter(name, pct, note, warn, alert):
    fill = BAD if pct >= alert else WARN if pct >= warn else "linear-gradient(90deg,#22a7b8,#8f6bff)"
    return (f'<div style="margin-top:22px"><div class="row" style="justify-content:space-between"><span class="item">{e(name)}</span>'
            f'<span class="sub">{e(note)}</span></div><div class="bar"><i style="width:{max(2, min(100, pct))}%;background:{fill}"></i></div></div>')

def spark(vals):
    if len(vals) < 2:
        return '<div class="sub fit">No history yet</div>'
    w, h = 276, 64
    top = max(10, max(vals) * 1.2)
    pts = [(2 + i * (w - 12) / (len(vals) - 1), h - 4 - v / top * (h - 10)) for i, v in enumerate(vals)]
    line = " ".join(f"{x:.1f},{y:.1f}" for x, y in pts)
    return (f'<svg width="{w}" height="{h}" style="display:block;margin-top:14px"><path d="M2 {h-2}H{w}" stroke="#1f2942" stroke-width="2"/>'
            f'<polyline points="{line}" fill="none" stroke="#22a7b8" stroke-width="3" stroke-linejoin="round" stroke-linecap="round"/>'
            f'<circle cx="{pts[-1][0]:.1f}" cy="{pts[-1][1]:.1f}" r="6" fill="#67e8f0" stroke="#0f1526" stroke-width="2"/></svg>')

logo = ""
if os.path.isfile(os.environ["LOGO_FILE"]):
    raw = base64.b64encode(open(os.environ["LOGO_FILE"], "rb").read()).decode()
    logo = f'<img src="data:image/png;base64,{raw}" width="112" height="112" style="border-radius:50%;margin-right:26px">'

issues = ""
if d["issues"]:
    rows = "".join(f'<div class="row issue">{icon(False, state)}<span>{e(i)}</span></div>' for i in d["issues"][:5])
    more = f'<div class="sub">and {len(d["issues"]) - 5} more</div>' if len(d["issues"]) > 5 else ""
    issues = f'<div class="grid" style="margin-top:34px"><div class="tile" style="border-color:{state}88">{rows}{more}</div></div>'

if d["repo_ok"]:
    backups = "".join(f'<div class="row item" style="gap:14px;margin-top:20px">{icon(not b["late"])}<span>{e(b["name"])}</span>'
                      f'<span class="sub" style="margin-left:auto;font-weight:500">{e(b["age"])}</span></div>' for b in d["backups"][:4])
    backups = backups or '<div class="sub fit">No backups yet</div>'
else:
    backups = '<div class="sub fit">Can\'t be reached</div>'

foot = [f"Up {d['up']}"] + ([f"CPU {d['cpu']}°C"] if d["cpu"] else []) + [f"Memory {d['mem']}%"]
if d["parity"]:
    foot.append("Parity checked today" if d["parity"] == "0" else f"Parity checked {d['parity']} day{'' if d['parity'] == '1' else 's'} ago")

page = f"""<!doctype html><meta charset="utf-8"><style>{CSS}</style>
<div class="row">{logo}<div><div class="eyebrow">{e(d['name'].upper())}</div><h1>{e(d['head'])}</h1></div>
<div class="dot" style="background:{state};box-shadow:0 0 0 10px {state}26,0 0 34px {state}aa"></div></div>{issues}
<div class="grid" style="grid-template-columns:repeat(3,1fr);{'' if issues else 'margin-top:34px'}">
<div class="tile"><div class="lab">Plex</div><div class="big">{'Online' if d['plex_up'] else 'Offline'}</div><div class="sub fit">{e(d['plex_note'])}</div></div>
<div class="tile"><div class="lab">Internet</div><div class="big">{e(d['lat']) + '<small>ms</small>' if d['lat'] else 'No data'}</div>{spark(d['lat_day'])}</div>
<div class="tile"><div class="lab">Services</div><div class="big">{d['svc_up']}<small>of {d['svc_total']}</small></div><div class="sub fit">{e(d['svc_note'])}</div></div>
</div><div class="grid" style="grid-template-columns:1.12fr 1fr">
<div class="tile"><div class="lab">Storage</div>{meter('Library', d['arr'], d['arr_free'] + ' free', d['arr_warn'], d['arr_alert'])}
{meter('Fast cache', d['cache'], f"{d['cache']}% used", d['cache_warn'], d['cache_alert'])}</div>
<div class="tile"><div class="lab">Off-site backups</div>{backups}</div></div>
<div class="foot">{''.join(f'<span>{e(f)}</span>' for f in foot)}</div>""".encode()

class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200 if self.path == "/" else 404)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        if self.path == "/":
            self.wfile.write(page)
    def log_message(self, *_):
        pass

srv = http.server.ThreadingHTTPServer((os.environ["BRIDGE_IP"], 0), Page)
threading.Thread(target=srv.serve_forever, daemon=True).start()
query = urllib.parse.urlencode({"url": f"http://{os.environ['BRIDGE_IP']}:{srv.server_port}/", "width": 1080, "height": -1,
                                "deviceScaleFactor": 1, "timeout": 30, "encoding": "png"})
req = urllib.request.Request(f"{os.environ['RENDERER_URL']}?{query}", headers={"X-Auth-Token": os.environ["RENDER_TOKEN"]})
png = urllib.request.urlopen(req, timeout=45).read()
if not png.startswith(b"\x89PNG"):
    raise SystemExit("renderer did not return an image")
with open(os.environ["CARD"], "wb") as f:
    f.write(png)
PY
then echo "drawing the card failed, using text"; rm -f "$CARD"; fi

# ----------------------------- Post / edit -----------------------------------
# The facts as text: the image's alt text, and the whole card when there is no image
FACTS=$(jq -r '[ "Plex: \(if .plex_up then "online" else "offline" end), \(.plex_note | ascii_downcase)",
    "Internet: \(if .lat == "" then "no data" else .lat + " ms" end)",
    "Services: \(.svc_up) of \(.svc_total) running",
    "Storage: library \(.arr)% full, \(.arr_free) free; cache \(.cache)% used",
    "Off-site backups: \(if .repo_ok then (.backups | map("\(.name) \(.age)") | join(", ")) else "unreachable" end)",
    "Up \(.up)" ] | join("\n")' <<< "$data")

payload=$(jq -n --argjson d "$data" --argjson color "$color" --arg facts "$FACTS" --argjson now "$NOW" \
    --argjson image "$([ -s "$CARD" ] && echo true || echo false)" '
    ($d.issues | map("- " + .) | join("\n")) as $list
    | {flags: 32768,
       allowed_mentions: {parse: []},
       attachments: (if $image then [{id: 0, filename: "status.png"}] else [] end),
       components: [{type: 17, accent_color: $color, components: (
          (if $image and ($d.issues | length) == 0 then [] else [{type: 10, content: ("### " + $d.head + (if $list != "" then "\n" + $list else "" end))}] end)
          + (if $image then [{type: 12, items: [{media: {url: "attachment://status.png"}, description: ($d.head + ". " + $facts)[:1024]}]}]
             else [{type: 14}, {type: 10, content: $facts}] end)
          + [{type: 10, content: "-# Updated <t:\($now):R>"}])}]}')

if $PRINT_ONLY; then
    echo "$payload" | jq .
    [ -s "$CARD" ] && echo "card: $CARD ($(stat -c %s "$CARD") bytes)"
    exit 0
fi

send() {   # METHOD URL -> sets $code and $resp
    local form=(-F "payload_json=<-;type=application/json")
    [ -s "$CARD" ] && form+=(-F "files[0]=@$CARD;filename=status.png;type=image/png")
    resp=$(curl -s -m 30 -w '\n%{http_code}' -X "$1" "${form[@]}" "$2" <<< "$payload")
    code=${resp##*$'\n'}; resp=${resp%$'\n'*}
}

MSG_FILE="$STATE_DIR/message_id"
mid=$(cat "$MSG_FILE" 2>/dev/null)
if [ -n "$mid" ]; then
    for try in 1 2 3; do
        [ "$try" -gt 1 ] && sleep 5
        send PATCH "$DISCORD_STATUS_WEBHOOK/messages/$mid?with_components=true"
        [ "$code" = 200 ] || [ "$code" = 404 ] && break
    done
    case $code in
        200) echo "$HEAD (${#ISSUES[@]} issues)"; exit 0 ;;
        404) echo "message $mid is gone, posting a new one" ;;
        *)   echo "editing the card failed (HTTP $code), trying again next run: ${resp:0:300}"; exit 1 ;;
    esac
fi
send POST "$DISCORD_STATUS_WEBHOOK?wait=true&with_components=true"
mid=$(jq -r '.id // empty' <<< "$resp" 2>/dev/null)
[ -n "$mid" ] || { echo "posting the card failed (HTTP $code): ${resp:0:300}"; exit 1; }
echo "$mid" > "$MSG_FILE"
echo "$HEAD (${#ISSUES[@]} issues), new message"

#!/bin/bash
# =============================================================================
# request-status.sh - DM each requester a live status card for their request
#
# For every Seerr request that's still being processed, the "Andromeda Requests"
# bot (Doplarr's bot) DMs the requester ONE message and keeps editing it:
#
#   YOUR REQUEST
#   VisionQuest (2026)                                  [poster]
#   Season 1 · 3 of 8 episodes ready
#   ━━━━━━━━────────────
#   Ready        Episodes 1–3
#   Downloading  Episodes 4–5, 61%, ready in 12 minutes
#   Next         Episode 6, Friday, November 4
#   [Watch on Plex] [Report a problem] [Request something else]
#
# Edits don't notify, so the requester gets exactly two pings: the first card,
# and a short "ready to watch" message when everything that has aired is on Plex
# (again for each later episode of an airing show). That one is an ordinary text
# message, so phones show the title in the notification. If someone has DMs from
# server members turned off, the card goes to FALLBACK_CHANNEL_ID with a mention.
#
# Data: Seerr (who asked for what + their Discord ID, set under the user's
# Settings > Notifications > Discord) and the Sonarr/Radarr queues, which already
# carry SABnzbd/Deluge progress - so no download-client credentials needed here.
#
# A download in a problem state (failed, import blocked, client warning) or an
# aired episode with no release after STALL_HOURS is posted once to
# WARN_CHANNEL_ID, so it can be fixed before the requester has to ask.
#
# Schedule from the User Scripts plugin: */10 * * * *
# Secrets go in CONF_FILE (never in this repo):
#   DISCORD_BOT_TOKEN="..."            # same token as the media-requests bot
#   WARN_CHANNEL_ID="..."              # #warnings
#   FALLBACK_CHANNEL_ID="..."          # #requests
#   SEERR_PUBLIC_URL="https://..."     # optional: the "Request something else" button
# Anything in CONFIG below can be overridden there too.
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
CONF_FILE="${CONF_FILE:-/boot/config/plugins/user.scripts/request-status.conf}"
STATE_DIR="/mnt/user/appdata/request-status"   # one JSON per tracked request (rewritten often - not flash)

SEERR_URL="http://localhost:5055"
SEERR_SETTINGS="/mnt/user/appdata/seerr/settings.json"
RADARR_URL="http://localhost:7878"
SONARR_URL="http://localhost:8989"
PLEX_URL="http://localhost:32400"       # only asked for its server id, for the Watch on Plex link
RADARR_CONFIG="/mnt/user/appdata/radarr/config.xml"
SONARR_CONFIG="/mnt/user/appdata/sonarr/config.xml"

SKIP_USERS=""               # Seerr user ids that never get DMs, separated by spaces
STALL_HOURS=24              # aired + requested this long with no release -> warn
ADMIN_NAME="Cam"            # "... has been told", when a download has a problem
REPORT_BUTTON=false         # true = "Report a problem" on what is ready (media-requests/problems.py answers it)
DRY_RUN=false               # true = print the cards, send nothing, save nothing

DISCORD_API="https://discord.com/api/v10"
UA="User-Agent: DiscordBot (https://github.com, 1.0)"   # Discord 403s without it
HC_KEY_FILE="/boot/config/plugins/user.scripts/healthchecks.key"   # project ping key
HC_SLUG="request-status"
# -----------------------------------------------------------------------------

set -uo pipefail

log() { echo "[$(date '+%F %T')] $*"; }
hc()  { [[ -r "$HC_KEY_FILE" ]] || return 0
        curl -fsS -m 10 --retry 3 -o /dev/null "https://hc-ping.com/$(<"$HC_KEY_FILE")/$HC_SLUG$1" || true; }
die() { log "FATAL: $*"; hc /fail; exit 1; }
key() { sed -n 's:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p' "$1" 2>/dev/null; }

seerr() { curl -sf -m 30 -H "X-Api-Key: $SEERR_KEY" "$SEERR_URL/api/v1/$1"; }
arr()   { curl -sf -m 60 -H "X-Api-Key: $2" "$1/api/v3/$3"; }

# discord METHOD PATH [JSON] -> prints the HTTP code, body in $WORK/resp.
# Retries once on a rate limit.
discord() {
    local code try
    for try in 1 2; do
        code=$(curl -s -m 20 -o "$WORK/resp" -w '%{http_code}' -X "$1" -H "$UA" \
                    -H "Authorization: Bot $DISCORD_BOT_TOKEN" -H 'Content-Type: application/json' \
                    ${3:+-d "$3"} "$DISCORD_API$2")
        [[ "$code" == 429 ]] || break
        sleep "$(jq -r '.retry_after // 2 | ceil' "$WORK/resp" 2>/dev/null || echo 2)"
    done
    echo "$code"
}

# say CHANNEL JSON -> new message id (empty on failure)
say() { [[ "$(discord POST "/channels/$1/messages" "$2")" == 200 ]] && jq -r '.id' "$WORK/resp"; }

[[ -f "$CONF_FILE" ]] && . "$CONF_FILE"
[[ -n "${DISCORD_BOT_TOKEN:-}" ]] || die "DISCORD_BOT_TOKEN not set in $CONF_FILE"
command -v jq >/dev/null || die "jq not found"
SEERR_KEY=$(jq -r '.main.apiKey' "$SEERR_SETTINGS" 2>/dev/null)
SKEY=$(key "$SONARR_CONFIG"); RKEY=$(key "$RADARR_CONFIG")
[[ -n "$SEERR_KEY" && -n "$SKEY" && -n "$RKEY" ]] || die "missing Seerr/Sonarr/Radarr API key"

mkdir -p "$STATE_DIR"
exec 9>"$STATE_DIR/.lock"; flock -n 9 || { log "previous run still going"; exit 0; }
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
NOW=$(date +%s)

# ---------------------------------------------------------------------------
# Turns {items, ...} into the card + flags. Each item is one episode (or the
# movie): {s, e, cat, pct, eta, air, note}, cat = ready | downloading |
# importing | problem | searching | upcoming. The card is Components V2.
# ---------------------------------------------------------------------------
RENDER='
def pad: tostring | if length < 2 then "0" + . else . end;
def lbl: if .s == null then "" elif $multi then "S\(.s|pad)E\(.e|pad)" else "E\(.e|pad)" end;   # kept in the state files
def md: tostring | gsub("(?<c>[\\\\*_~`|>#\\[\\]])"; "\\\(.c)");
def cat($c): [.[] | select(.cat == $c)];
def span: sort | reduce .[] as $n ([]; if length > 0 and .[-1][1] + 1 == $n then .[-1][1] = $n else . + [[$n, $n]] end)
    | map(if .[0] == .[1] then "\(.[0])" else "\(.[0])–\(.[1])" end) | join(", ");
def word($w): "\($w)\(if length == 1 then "" else "s" end) \(span)";            # [1,2,3] -> "Episodes 1–3"
# Episodes in words. With several seasons, complete ones collapse: "Seasons 1–2, Season 3 Episodes 1–4"
def names($size): if $movie then "Movie" elif $multi | not then map(.e) | word("Episode") else
    group_by(.s) as $g
    | [$g[] | select(length == $size[.[0].s | tostring]) | .[0].s] as $whole
    | [(if ($whole | length) > 0 then $whole | word("Season") else empty end),
       ($g[] | select(length != $size[.[0].s | tostring]) | "Season \(.[0].s) " + (map(.e) | word("Episode")))] | join(", ") end;
def day: strflocaltime(if . - $now > 300 * 86400 then "%B %-d, %Y" else "%A, %B %-d" end);
def bar($part; $all): (if $all > 0 then $part * 20 / $all | floor else 0 end
    | if . == 0 and $part > 0 then 1 else . end) as $f
    | "`" + ([range($f)] | map("━") | join("")) + ([range(20 - $f)] | map("─") | join("")) + "`";
def text: {type: 10, content: .};
def told: "\($admin) has been told.";

(.items | sort_by(.s, .e)) as $it
| ($it | group_by(.s) | map({key: (.[0].s | tostring), value: length}) | from_entries) as $size
| ($it | cat("ready")) as $ready | ($it | cat("downloading")) as $dl | ($it | cat("importing")) as $imp
| ($it | cat("problem")) as $prob | ($it | cat("searching")) as $srch | ($it | cat("upcoming")) as $up
| [$srch[] | select(($now - ([$m.created, (.air // 0)] | max)) > $stall * 3600)] as $stalled
| ($dl + $imp + $prob + $srch | length == 0) and ($ready | length > 0) as $done
| ($done and ($up | length) == 0) as $complete
| (if ($dl | length) > 0 then ($dl | map(.pct // 0) | add / length | floor) else 0 end) as $pct
| ($dl | map(.eta // empty) | max | if . and . > $now + 60 then ", ready <t:\(.):R>" else "" end) as $eta
| ($up | min_by(.air // 1e12)) as $next
| ($m.title + (if $m.year then " (\($m.year))" else "" end)) as $name
| (if $movie then "" else $m.seasons | word("Season") end) as $seasons
| [$ready[] | select(lbl as $l | $pinned | any(. == $l) | not)] as $new
| (if $movie then "" elif $complete and ($new | length) == ($ready | length) then $seasons else $new | names($size) end) as $what
| {
    done: $done,
    ready: [$ready[] | lbl],
    ping: (if $done and ($new | length) > 0 then
        "**\($name | md)**" + (if $movie then " is" else ": \($what) " + (if $what | test("s |, ") then "are" else "is" end) end) + " ready to watch."
      else null end),
    # One line per distinct error, episodes collapsed to ranges, help-page URLs dropped
    warn: ([ ($prob | group_by(.note) | .[] | "• \(names($size)): "
                  + ((.[0].note // "download problem") | sub("\\s*-?\\s*https?://\\S+"; ""))),
            (if ($stalled | length) > 0 then "• \($stalled | names($size)): no release found after \($stall)h" else empty end) ] | join("\n")),
    # One key per episode+problem: re-warn only when a new one shows up, so a
    # problem that flaps (gone one run, back the next) or a growing range does not repost
    warnkeys: ([$prob[] | "\(.s):\(.e):\(.note // "")"] + [$stalled[] | "\(.s):\(.e):stall"]),
    title: ($name + (if $movie then "" else ", \($seasons)" end)),
    card: ({
      type: 17,
      accent_color: (if $done then 3527577 elif ($prob + $stalled | length) > 0 then 16758344 elif $movie then 2271160 else 9399295 end),
      components: ([
        ( "-# \(if $complete then "READY TO WATCH" else "YOUR REQUEST" end)\n### \($name | md)\n"
          + (if $movie then
               if $done then "On Plex now"
               elif ($imp | length) > 0 then "Finishing up"
               elif ($dl | length) > 0 then "Downloading, \($pct)%\($eta)\n\(bar($pct; 100))"
               elif ($prob | length) > 0 then "Delayed"
               elif ($up | length) > 0 then "Not out yet"
               else "Looking for it" end
             elif ($it | length) == 0 then "\($seasons) · no episodes announced yet"
             elif $complete then "\($seasons) · " + (if ($it | length) == 1 then "1 episode" else "all \($it | length) episodes" end) + " ready"
             else "\($seasons) · \($ready | length) of \($it | length) episodes ready\n\(bar($ready | length; $it | length))" end)
          | text
          | if $m.poster then {type: 9, components: [.], accessory: {type: 11, media: {url: $m.poster}, description: ("\($name) poster"[:200])}} else . end ),
        ( (if $movie then [
               if $done then empty
               elif ($imp | length) > 0 then "It has downloaded and is being added to Plex now."
               elif ($dl | length) > 0 then empty
               elif ($prob | length) > 0 then "The download had a problem. \(told)"
               elif ($up | length) > 0 then (if $next.air then "Expected \($next.air | day). " else "" end) + "It downloads as soon as it’s released."
               else "No good copy is available yet. The search continues by itself." + (if ($stalled | length) > 0 then " \(told)" else "" end) end
             ] else [
               (if ($ready | length) > 0 and ($complete | not) then "**Ready**  \($ready | names($size))" else empty end),
               (if ($dl | length) > 0 then "**Downloading**  \($dl | names($size)), \($pct)%\($eta)" else empty end),
               (if ($imp | length) > 0 then "**Finishing up**  \($imp | names($size)), being added to Plex now" else empty end),
               (if ($prob | length) > 0 then "**Delayed**  \($prob | names($size)). The download had a problem. \(told)" else empty end),
               (if ($srch | length) > 0 then "**Looking for**  \($srch | names($size)). No good copy is available yet."
                    + (if ($stalled | length) > 0 then " \(told)" else "" end) else empty end),
               (if ($up | length) > 0 then "**Next**  \([$next] | names({})), " + (if $next.air then $next.air | day else "date not announced" end)
                    + (if ($up | length) > 1 then ", then \(($up | length) - 1) more" else "" end) else empty end)
             ] end)
          | if length > 0 then {type: 14}, (join("\n") | text) else empty end ),
        ( "-# " + (if $complete then "This request is complete."
                   elif $done then "You’ll get a message when a new episode is ready."
                   else "This updates by itself. You’ll get a message when it’s ready." end) | text ),
        ( [ (if $plex != "" and ($ready | length) > 0 then {type: 2, style: 5, label: "Watch on Plex", url: $plex} else empty end),
            (if $report != "" and ($ready | length) > 0 then {type: 2, style: 2, label: "Report a problem", custom_id: $report} else empty end),
            (if $home != "" then {type: 2, style: 5, label: "Request something else", url: $home} else empty end) ]
          | if length > 0 then {type: 1, components: .} else empty end )
      ])
    })
  }'

# Sonarr/Radarr queue record -> category
CLASSIFY='def classify: if (.trackedDownloadStatus // "ok") != "ok"
                           or ((.trackedDownloadState // "") | IN("failed", "failedPending", "importBlocked")) then "problem"
                        elif (.trackedDownloadState // "") | IN("importPending", "importing", "imported") then "importing"
                        else "downloading" end;
          def epoch: if . then sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 else null end;
          def pct: if (.size // 0) > 0 then (100 - .sizeleft * 100 / .size) | floor else 0 end;
          def note: ([.statusMessages[]?.messages[]?] + [.errorMessage // empty] | first) // null;'

# Watch on Plex links need the server's id. Remembered, so a restart of Plex doesn't drop the button.
PLEX_ID=$(curl -sf -m 10 -H 'Accept: application/json' "$PLEX_URL/identity" | jq -r '.MediaContainer.machineIdentifier // empty')
if [[ -n "$PLEX_ID" ]]; then [[ "$DRY_RUN" == true ]] || echo "$PLEX_ID" > "$STATE_DIR/.plex-id"; else PLEX_ID=$(cat "$STATE_DIR/.plex-id" 2>/dev/null); fi

# ------------------------------- Requests -----------------------------------
PROC=$(seerr "request?filter=processing&take=100&sort=added") || die "Seerr unreachable"
TRACKED=$(cd "$STATE_DIR" && ls -- *.json 2>/dev/null | sed 's/\.json$//')
RIDS=$( { jq -r '.results[].id' <<<"$PROC"; echo "$TRACKED"; } | grep . | sort -nu)

declare -A DID_CACHE
discord_id() {
    [[ -n "${DID_CACHE[$1]+x}" ]] || DID_CACHE[$1]=$(seerr "user/$1" | jq -r '.settings.discordIds[0] // .settings.discordId // empty')
    echo "${DID_CACHE[$1]}"
}

SENT=0; FAILED=0
for rid in $RIDS; do
    SF="$STATE_DIR/$rid.json"
    st=$(cat "$SF" 2>/dev/null || echo '{}')
    if ! r=$(jq -ce --argjson id "$rid" '.results[] | select(.id == $id)' <<<"$PROC"); then
        # Tracked but no longer processing: available now, or declined/deleted.
        r=$(seerr "request/$rid") || { log "#$rid: gone from Seerr - forgetting it"; rm -f "$SF"; continue; }
        [[ "$(jq -r '.media.status' <<<"$r")" == 5 ]] || { log "#$rid: no longer processing - forgetting it"; rm -f "$SF"; continue; }
    fi
    # "|", not a tab: read drops empty fields between tabs, and a new request has no external id yet
    IFS='|' read -r uid type ext tmdb created rkey < <(jq -r '[.requestedBy.id, .type, (.media.externalServiceId // ""),
        .media.tmdbId, (.createdAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601), (.media.ratingKey // "")] | join("|")' <<<"$r")
    [[ " $SKIP_USERS " == *" $uid "* ]] && continue
    did=$(discord_id "$uid")
    [[ -n "$did" ]] || { log "#$rid: Seerr user $uid has no Discord ID - skipping"; continue; }
    [[ -n "$ext" ]] || { log "#$rid: not in Sonarr/Radarr yet"; continue; }

    # Title + poster, looked up once per request
    if [[ -z "$(jq -r '.title // empty' <<<"$st")" ]]; then
        info=$(seerr "$type/$tmdb") || { log "#$rid: Seerr $type/$tmdb lookup failed"; FAILED=1; continue; }
        st=$(jq -c --argjson i "$info" '. + {title: ($i.title // $i.name), year: (($i.releaseDate // $i.firstAirDate // "")[:4]),
                 poster: (if $i.posterPath then "https://image.tmdb.org/t/p/w300\($i.posterPath)" else null end)}' <<<"$st")
    fi

    if [[ "$type" == tv ]]; then
        seasons=$(jq -c '[.seasons[].seasonNumber] | sort' <<<"$r")
        eps=$(arr "$SONARR_URL" "$SKEY" "episode?seriesId=$ext") && q=$(arr "$SONARR_URL" "$SKEY" "queue/details?seriesId=$ext") \
            || { log "#$rid: Sonarr lookup failed"; FAILED=1; continue; }
        items=$(jq -c --argjson q "$q" --argjson seasons "$seasons" --argjson now "$NOW" "$CLASSIFY"'
            ($q | map({key: (.episodeId | tostring), value: .}) | from_entries) as $qm
            | [.[] | select(.seasonNumber as $s | $seasons | index($s)) | $qm[.id | tostring] as $qi | (.airDateUtc | epoch) as $air
               | {s: .seasonNumber, e: .episodeNumber, air: $air,
                  cat: (if .hasFile then "ready" elif $qi then ($qi | classify)
                        elif $air == null or $air > $now then "upcoming" else "searching" end),
                  pct: ($qi | if . then pct else null end), eta: ($qi.estimatedCompletionTime // null | epoch),
                  note: ($qi | if . then note else null end)}]' <<<"$eps")
    else
        seasons='[]'
        mv=$(arr "$RADARR_URL" "$RKEY" "movie/$ext") && q=$(arr "$RADARR_URL" "$RKEY" "queue/details?movieId=$ext") \
            || { log "#$rid: Radarr lookup failed"; FAILED=1; continue; }
        items=$(jq -c --argjson q "$q" "$CLASSIFY"'
            ((.digitalRelease // .physicalRelease // .inCinemas // null) | epoch) as $air
            | [{s: null, e: null, air: $air,
                cat: (if .hasFile then "ready" elif ($q | length) > 0 then ($q[0] | classify)
                      elif .isAvailable | not then "upcoming" else "searching" end),
                pct: ($q[0] | if . then pct else null end), eta: ($q[0].estimatedCompletionTime // null | epoch),
                note: ($q[0] | if . then note else null end)}]' <<<"$mv")
    fi

    plex=""; [[ -n "$PLEX_ID" && -n "$rkey" ]] && plex="https://app.plex.tv/desktop#!/server/$PLEX_ID/details?key=%2Flibrary%2Fmetadata%2F$rkey"
    report=""
    if [[ "$REPORT_BUTTON" == true ]]; then
        report="problem:ask:$type:$tmdb"
        [[ "$type" == tv ]] && report+=$(jq -r 'if length == 1 then ":\(.[0])" else "" end' <<<"$seasons")
    fi
    meta=$(jq -c --argjson seasons "$seasons" --argjson created "$created" \
        '{seasons: $seasons, created: $created, title: .title, year: (if .year == "" then null else .year end), poster: .poster}' <<<"$st")
    out=$(jq -c -n --argjson items "$items" --argjson m "$meta" --argjson now "$NOW" --argjson stall "$STALL_HOURS" \
        --argjson multi "$(jq 'length > 1' <<<"$seasons")" --argjson movie "$([[ "$type" == movie ]] && echo true || echo false)" \
        --argjson pinned "$(jq -c '.pinged // []' <<<"$st")" --arg plex "$plex" --arg report "$report" --arg home "${SEERR_PUBLIC_URL:-}" --arg admin "$ADMIN_NAME" \
        '{items: $items} | '"$RENDER") || { log "#$rid: render failed"; FAILED=1; continue; }
    title=$(jq -r '.title' <<<"$out")
    hash=$(jq -cS '.card' <<<"$out" | md5sum | cut -c1-32)

    if [[ "$DRY_RUN" == true ]]; then
        log "#$rid $title -> Discord $did"; jq '{card, ping, warn}' <<<"$out"; continue
    fi

    # ---- the card: post once, then edit in place (re-post if it was deleted)
    # content/embeds are nulled so cards posted by the older, embed-based version convert on edit
    msg=$(jq -c '{flags: 32768, allowed_mentions: {parse: []}, components: [.card]}' <<<"$out")
    ch=$(jq -r '.channel // empty' <<<"$st"); mid=$(jq -r '.message // empty' <<<"$st")
    if [[ -n "$mid" && "$hash" != "$(jq -r '.hash // empty' <<<"$st")" ]]; then
        code=$(discord PATCH "/channels/$ch/messages/$mid" "$(jq -c '. + {content: null, embeds: []}' <<<"$msg")")
        [[ "$code" == 404 ]] && mid=""
        [[ "$code" == 200 || "$code" == 404 ]] || {
            log "#$rid: editing card failed ($code), trying again next run"; FAILED=1
            hash=$(jq -r '.hash // empty' <<<"$st"); }
    fi
    if [[ -z "$mid" ]]; then
        ch=""
        [[ "$(discord POST /users/@me/channels "$(jq -nc --arg u "$did" '{recipient_id: $u}')")" == 200 ]] \
            && ch=$(jq -r '.id' "$WORK/resp") && mid=$(say "$ch" "$msg")
        if [[ -z "$mid" && -n "${FALLBACK_CHANNEL_ID:-}" ]]; then      # DMs closed (50007) -> public channel
            log "#$rid: DM to $did failed - using fallback channel"
            ch=$FALLBACK_CHANNEL_ID
            mid=$(say "$ch" "$(jq -c --arg u "$did" '.components = [{type: 10, content: "<@\($u)>"}] + .components | .allowed_mentions = {users: [$u]}' <<<"$msg")")
        fi
        [[ -n "$mid" ]] || { log "#$rid: could not post card ($(head -c 200 "$WORK/resp"))"; FAILED=1; continue; }
        log "#$rid: card posted for $title"; SENT=$((SENT + 1))
    fi
    st=$(jq -c --arg ch "$ch" --arg mid "$mid" --arg h "$hash" '. + {channel: $ch, message: $mid, hash: $h}' <<<"$st")

    # ---- the ping: a NEW message (edits don't notify) when everything aired is on Plex
    text=$(jq -r '.ping // empty' <<<"$out")
    if [[ -n "$text" ]]; then
        pmsg=$(jq -nc --arg c "$text" --arg plex "$plex" --arg report "$report" '
            [(if $plex != "" then {type: 2, style: 5, label: "Watch on Plex", url: $plex} else empty end),
             (if $report != "" then {type: 2, style: 2, label: "Report a problem", custom_id: $report} else empty end)] as $row
            | {content: $c} + (if ($row | length) > 0 then {components: [{type: 1, components: $row}]} else {} end)')
        [[ "$ch" == "${FALLBACK_CHANNEL_ID:-}" ]] && pmsg=$(jq -c --arg u "$did" '.content = "<@\($u)> " + .content | .allowed_mentions = {users: [$u]}' <<<"$pmsg")
        if [[ -n "$(say "$ch" "$pmsg")" ]]; then
            st=$(jq -c --argjson r "$(jq -c '.ready' <<<"$out")" '.pinged = $r' <<<"$st"); log "#$rid: ready ping sent"
        else
            log "#$rid: ready ping failed"; FAILED=1
        fi
    fi

    # ---- tell the admin once per episode+problem (keys kept until the request is done)
    warn=$(jq -r '.warn' <<<"$out")
    # (old state files carry only .warned text: if it still matches, treat the current keys as already sent)
    st=$(jq -c --argjson o "$out" \
        '.warnkeys //= (if .warned == $o.warn then $o.warnkeys else [] end) | del(.warned)' <<<"$st")
    newkeys=$(jq -c --argjson st "$st" '.warnkeys - $st.warnkeys' <<<"$out")
    if [[ -n "$warn" && "$newkeys" != "[]" && -n "${WARN_CHANNEL_ID:-}" ]]; then
        who=$(jq -r '.requestedBy.displayName' <<<"$r")
        if say "$WARN_CHANNEL_ID" "$(jq -nc --arg t "$title needs a look" --arg w "$warn" --arg f "Request $rid from $who" \
                '{embeds: [{title: $t[:250], description: ($w | gsub("(?m)^• "; "- ")), color: 16758344, footer: {text: $f}}]}')" >/dev/null; then
            log "#$rid: warned - $warn"
            st=$(jq -c --argjson k "$newkeys" '.warnkeys = (.warnkeys + $k | unique)' <<<"$st")
        fi
    fi

    echo "$st" > "$SF.tmp" && mv "$SF.tmp" "$SF"
    # Finished and Seerr agrees - stop tracking
    if [[ "$(jq -r '.done' <<<"$out")" == true && "$(jq -r '.media.status' <<<"$r")" == 5 ]]; then
        rm -f "$SF"; log "#$rid: complete"
    fi
done

log "done ($SENT new cards)"
[[ "$FAILED" == 0 ]] && hc "" || hc /fail

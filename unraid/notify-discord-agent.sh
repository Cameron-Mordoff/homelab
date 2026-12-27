#!/bin/bash
# =============================================================================
# notify-discord-agent.sh - Unraid notification agent for Discord
#
# Unraid runs every script in its agents folder for each notification and passes
# the details as environment variables. This replaces the stock Discord agent,
# whose messages are hard to read on a phone: the text split over "Description
# (cont)" fields, and broken JSON when a message contains a quote.
#
#   small line   where it came from (EVENT)
#   title        what happened (SUBJECT, without Unraid's "Alert [SERVER] -" prefix)
#   text         the details, warnings as a list
#
# Install as /boot/config/plugins/dynamix/notifications/agents/Discord.sh. Changing
# the Discord agent on Unraid's settings page overwrites it with the stock one.
# Webhook URL goes in CONF_FILE (never in this repo):
#   DISCORD_WEBHOOK="https://discord.com/api/webhooks/..."
#
# Test:  EVENT="Test" SUBJECT="Alert [X] - Something" DESCRIPTION="Details" IMPORTANCE=alert bash Discord.sh
# =============================================================================
CONF_FILE="${CONF_FILE:-/boot/config/plugins/user.scripts/notify-discord.conf}"
LOG="/var/log/notify_Discord"
[ -f "$CONF_FILE" ] && . "$CONF_FILE"
[ -n "$DISCORD_WEBHOOK" ] || { echo "DISCORD_WEBHOOK not set in $CONF_FILE" | tee -a "$LOG" >&2; exit 1; }

case "$IMPORTANCE" in alert) color=16739194 ;; warning) color=16758344 ;; *) color=2271160 ;; esac

payload=$(jq -n --arg event "${EVENT:-Unraid}" --arg subject "${SUBJECT:-Notification}" --arg desc "$DESCRIPTION" --arg more "$CONTENT" \
    --arg host "${HOSTNAME:-$(hostname)}" --argjson color "$color" --argjson ts "${TIMESTAMP:-$(date +%s)}" '
    def lines: gsub("\\\\n|<br ?/?>"; "\n") | gsub("\r"; "");          # notify passes a literal \n
    def cut($n): if length > $n then .[:$n] + "…" else . end;
    ($desc | lines | if . == "No description" then "" else . end
        # health-report.sh and security-audit.sh join their findings with "; "
        | if test("^(WARN|ALERT): ") then gsub("(^|; )(WARN|ALERT): "; "\n- ") | ltrimstr("\n") else . end) as $text
    | {allowed_mentions: {parse: []}, embeds: [{
        author: {name: ($event | cut(200))},
        title: ($subject | sub("^(Notice|Warning|Alert) \\[[^\\]]*\\] - "; "")
                | gsub("(?<n>[0-9]+) (?<w>[a-z]+)\\(s\\)"; "\(.n) \(.w)\(if .n == "1" then "" else "s" end)") | cut(250)),
        description: ([$text, ($more | lines | cut(700))] | map(select(. != "")) | join("\n\n") | cut(3500)),
        color: $color, timestamp: ($ts | todate), footer: {text: ("Unraid on " + $host)}}]}') \
  || payload=$(printf '{"content":"Unraid notification that could not be formatted. Look on the server: %s"}' "${EVENT//[^A-Za-z0-9 ._-]/}")

for try in 1 2 3; do
    code=$(curl -s -m 20 -o /tmp/notify_Discord.resp -w '%{http_code}' -H 'Content-Type: application/json' -d "$payload" "$DISCORD_WEBHOOK")
    case "$code" in 2*) exit 0 ;; 429|5*|000) sleep $((try * 3)) ;; *) break ;; esac
done
echo "$(date '+%F %T') HTTP $code: $EVENT - $SUBJECT - $(head -c 300 /tmp/notify_Discord.resp)" >> "$LOG"
exit 1

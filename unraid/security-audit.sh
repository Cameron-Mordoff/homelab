#!/bin/bash
# =============================================================================
# security-audit.sh - weekly security posture check for the Unraid server.
# Companion to health-report.sh (which covers disks, backups and containers
# being up); this one covers whether the server is still locked down.
#
# TWO KINDS OF CHECK
# ------------------
# 1. Hard rules - alert every run while broken, no matter the baseline:
#      sshd allows passwords / root with password, flash copy of sshd_config
#      differs from the running one, an SMB share open to guests, NFS on with
#      a public export, Unraid Connect remote (WAN) access on, Vaultwarden
#      signups/invitations open or ADMIN_TOKEN set, a secret file in
#      user.scripts not mode 600, docker.sock mounted read-write, an NPM
#      certificate expiring soon.
# 2. Drift - the attack surface is written as one fact per line and compared
#    with an accepted baseline. Any line added or removed is a warning until
#    you look at it and run --accept:
#      listening ports (non-loopback), root authorized_keys fingerprints,
#      users with a login shell, SMB users, containers (name + image repo),
#      privileged / host-network / added-caps / docker.sock containers,
#      NPM proxy hosts (domains, access list, forced SSL), NPM streams,
#      redirections, users and access lists, SMB/NFS share exports,
#      webGUI SSL mode.
#    A drift line names what changed, not why: a new port can be a container
#    you just installed. That is the point - nothing changes unseen.
#
# Also reported (info, not a warning): pending plugin updates, latent NFS
# exports while NFS is off, and on the first Monday of the month a reminder
# that the monthly review is due.
#
# Read-only on the server: the only writes are its own state on the flash.
#
#   bash security-audit.sh            # check, notify, keep baseline
#   bash security-audit.sh --print    # print only: no notify, no state write
#   bash security-audit.sh --accept   # check, then make the current state the baseline
#
# First run (no baseline yet) records the baseline and reports everything in it.
#
# Schedule weekly via the User Scripts plugin, after health-report.sh:
#   20 9 * * 1
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
DATA_DIR="/boot/config/plugins/user.scripts/security-audit"
CONF_FILE="/boot/config/plugins/user.scripts/security-audit.conf"   # optional overrides
SECRETS_DIR="/boot/config/plugins/user.scripts"                     # *.conf / *.key must be 600

NPM_DB="/mnt/user/appdata/NginxProxyManager/database.sqlite"        # "" = skip NPM
NPM_CERT_WARN_DAYS=30
NPM_CERT_ALERT_DAYS=7
VAULTWARDEN_CONTAINER="vaultwarden"                                 # "" = skip

NOTIFY="/usr/local/emhttp/webGui/scripts/notify"
# Optional: Discord webhook for the report on clean weeks (set it in CONF_FILE,
# never here). Problem weeks go out as an Unraid warning/alert notification,
# which the Discord agent already routes to the alerts channel.
DISCORD_REPORT_WEBHOOK=""
HC_KEY_FILE="/boot/config/plugins/user.scripts/healthchecks.key"
HC_SLUG="security-audit"
MAX_DRIFT_LINES=40          # cap per direction in the notification
# -----------------------------------------------------------------------------

[ -f "$CONF_FILE" ] && . "$CONF_FILE"

MODE=run
case "$1" in
    --print)  MODE=print ;;
    --accept) MODE=accept ;;
    "")       ;;
    *) echo "usage: $0 [--print|--accept]" >&2; exit 2 ;;
esac

BASELINE="$DATA_DIR/baseline.txt"
CURRENT=$(mktemp)
trap 'rm -f "$CURRENT"' EXIT
mkdir -p "$DATA_DIR"

ALERTS=(); WARNS=(); REPORT=""
alert() { ALERTS+=("$*"); }
warn()  { WARNS+=("$*"); }
line()  { REPORT+="$*"$'\n'; }
fact()  { echo "$*" >> "$CURRENT"; }        # one line of attack surface
NOW_EPOCH=$(date +%s)
# key="value" from an Unraid .cfg (flash files are often CRLF).
cfgval() { tr -d '\r' < "$2" 2>/dev/null | sed -n "s/^$1=\"\(.*\)\"/\1/p" | head -1; }

# ----------------------------- SSH -------------------------------------------
# Key case varies by OpenSSH build (Unraid's prints CamelCase): compare lowercased.
sshd_opt() { sshd -T 2>/dev/null | awk -v k="$1" 'tolower($1)==k {print $2; exit}'; }
pw=$(sshd_opt passwordauthentication)
kbd=$(sshd_opt kbdinteractiveauthentication)
root=$(sshd_opt permitrootlogin)
empty=$(sshd_opt permitemptypasswords)
if [ -z "$pw" ]; then
    warn "sshd -T gave no output: SSH config not checked"
else
    [ "$pw" != no ]    && alert "sshd PasswordAuthentication=$pw (expected no)"
    [ "$kbd" != no ]   && alert "sshd KbdInteractiveAuthentication=$kbd (expected no)"
    [ "$empty" != no ] && alert "sshd PermitEmptyPasswords=$empty"
    case "$root" in prohibit-password|without-password|no) ;; *) alert "sshd PermitRootLogin=$root" ;; esac
    line "SSH: password=$pw kbd=$kbd root=$root"
fi
# rc.sshd copies the flash copy over /etc/ssh at start; a difference means the
# next reboot (or an OS update) changes the running config.
if [ -f /boot/config/ssh/sshd_config ] && ! cmp -s /boot/config/ssh/sshd_config /etc/ssh/sshd_config; then
    warn "/boot/config/ssh/sshd_config differs from /etc/ssh/sshd_config"
fi
for f in /root/.ssh/authorized_keys /boot/config/ssh/root/authorized_keys; do
    [ -s "$f" ] || continue
    ssh-keygen -lf "$f" 2>/dev/null | awk -v f="$f" '{c=$3; for(i=4;i<NF;i++) c=c" "$i; print "authkey " f " " $2 " " c}' >> "$CURRENT"
done
fact "listen-ssh $(sshd_opt port) $(sshd_opt listenaddress)"

# ----------------------------- Accounts --------------------------------------
awk -F: '$7 !~ /(nologin|false)$/ && $7 != "" {print "shell-user " $1 " uid=" $3 " " $7}' /etc/passwd >> "$CURRENT"
if [ -f /usr/local/emhttp/state/users.ini ]; then
    sed 's/\r$//' /usr/local/emhttp/state/users.ini | awk -F= '$1=="name" {gsub(/"/,"",$2); print "unraid-user " $2}' >> "$CURRENT"
fi

# ----------------------------- Listening ports -------------------------------
# Loopback and per-interface link-local (wsdd/LLMNR on %br0) are left out;
# 0.0.0.0, * and [::] all mean "every interface" and are folded together.
ss -tlnH 2>/dev/null | awk '{print $4}' \
  | grep -vE '^(127\.|\[::1\]|\[::ffff:127\.)|%' \
  | sed -E 's/^(0\.0\.0\.0|\*|\[::\]):/*:/' | sort -u \
  | while read -r a; do echo "port tcp $a"; done >> "$CURRENT"
# UDP: client sockets on docker bridges and ephemeral ports (>=32768) change
# every boot, so only fixed low ports count.
ss -ulnH 2>/dev/null | awk '{print $4}' \
  | grep -vE '^(127\.|\[::1\]|\[::ffff:127\.|192\.168\.122\.|172\.)|%' \
  | sed -E 's/^(0\.0\.0\.0|\*|\[::\]):/*:/' | grep -vE ':(5353|1900)$' \
  | awk -F: '$NF+0 < 32768' | sort -u \
  | while read -r a; do echo "port udp $a"; done >> "$CURRENT"

# ----------------------------- Shares ----------------------------------------
# The generated Samba config is the truth for what is exported and to whom.
SMB_CONF=/etc/samba/smb-shares.conf
if [ -f "$SMB_CONF" ]; then
    awk '
      /^\[/ {s=$0; gsub(/[\[\]]/,"",s); next}
      s!="" && /^[ \t]*(public|guest ok)[ \t]*=[ \t]*yes/ {print "GUEST " s}
      s!="" && /^[ \t]*valid users[ \t]*=/ {v=$0; sub(/.*=[ \t]*/,"",v); gsub(/[ \t]+/," ",v); print "VALID " s " " v}
      /^\[/ {next}
      END {}' "$SMB_CONF" > "$DATA_DIR/.smb.tmp"
    grep -oE '^\[[^]]+\]' "$SMB_CONF" | tr -d '[]' | while read -r s; do echo "smb-export $s"; done >> "$CURRENT"
    while read -r kind s rest; do
        case "$kind" in
            GUEST) alert "SMB share '$s' allows guest access" ;;
            VALID) echo "smb-users $s $rest" >> "$CURRENT" ;;
        esac
    done < "$DATA_DIR/.smb.tmp"
    rm -f "$DATA_DIR/.smb.tmp"
fi
nfs_on=$(cfgval shareNFSEnabled /boot/config/share.cfg)
fact "nfs-enabled ${nfs_on:-unknown}"
for cfg in /boot/config/shares/*.cfg; do
    [ -f "$cfg" ] || continue
    s=$(basename "$cfg" .cfg)
    ex=$(cfgval shareExportNFS "$cfg")
    sec=$(cfgval shareSecurityNFS "$cfg")
    [ -n "$ex" ] && [ "$ex" != "-" ] || continue
    if [ "$nfs_on" = yes ]; then
        fact "nfs-export $s $sec"
        [ "$sec" = public ] && alert "NFS share '$s' exported public"
    else
        line "Info: share '$s' has an NFS export ($sec) set; inert while NFS is off"
    fi
done

# ----------------------------- Unraid ----------------------------------------
fact "webgui-ssl $(cfgval USE_SSL /boot/config/ident.cfg)"
MS=/boot/config/plugins/dynamix.my.servers/myservers.cfg
if [ -f "$MS" ]; then
    wan=$(cfgval wanaccess "$MS")
    [ -n "$wan" ] && [ "$wan" != no ] && alert "Unraid Connect remote access is on (wanaccess=$wan)"
fi
bad_perm=$(find "$SECRETS_DIR" -maxdepth 1 -type f \( -name '*.conf' -o -name '*.key' \) ! -perm 600 2>/dev/null)
for f in $bad_perm; do alert "Secret file not mode 600: $f"; done

# Pending plugin updates: /tmp/plugins holds what the daily plugin check found.
# Only a strictly newer version counts: some offered "updates" are downgrades
# (prometheus_node_exporter).
upd=""
for f in /var/log/plugins/*.plg; do
    n=$(basename "$f"); [ -f "/tmp/plugins/$n" ] || continue
    a=$(plugin version "$f" 2>/dev/null); b=$(plugin version "/tmp/plugins/$n" 2>/dev/null)
    [ -n "$b" ] && [ "$a" != "$b" ] \
      && [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -1)" = "$b" ] \
      && upd+="${n%.plg} $a->$b, "
done
[ -n "$upd" ] && line "Info: plugin updates pending: ${upd%, }"
line "Unraid: $(sed -n 's/^version="\(.*\)"/\1/p' /etc/unraid-version)"

# ----------------------------- Docker ----------------------------------------
ids=$(docker ps -aq 2>/dev/null)
if [ -n "$ids" ]; then
    # Image repo without tag/digest: an update is not drift, a new image is.
    docker inspect $ids --format '{{.Name}} {{.Config.Image}}' \
      | sed -E 's#^/##; s#@sha256:[0-9a-f]+$##; s#:[^/:]+$##' \
      | awk '{print "container " $1 " " $2}' >> "$CURRENT"
    docker inspect $ids --format '{{.Name}}|{{.HostConfig.Privileged}}|{{.HostConfig.NetworkMode}}|{{join .HostConfig.CapAdd ","}}|{{range .Mounts}}{{if eq .Source "/var/run/docker.sock"}}sock-rw={{.RW}}{{end}}{{end}}|{{.State.Status}}' \
      | sed 's#^/##' | while IFS='|' read -r n priv net caps sock state; do
            risk=""
            [ "$priv" = true ] && risk+=" privileged"
            [ "$net" = host ] && risk+=" host-net"
            [ -n "$caps" ] && risk+=" caps=$caps"
            [ -n "$sock" ] && risk+=" docker.sock(${sock})"
            [ -n "$risk" ] && echo "docker-risk $n$risk"
            [ "$sock" = "sock-rw=true" ] && echo "ALERT docker.sock mounted read-write in '$n' ($state)" >&2
        done >> "$CURRENT" 2> "$DATA_DIR/.dock.tmp"
    while read -r _ msg; do alert "$msg"; done < "$DATA_DIR/.dock.tmp"
    rm -f "$DATA_DIR/.dock.tmp"
    line "Containers: $(docker ps -q | wc -l) running / $(echo "$ids" | wc -l) total"
fi

if [ -n "$VAULTWARDEN_CONTAINER" ] && docker inspect "$VAULTWARDEN_CONTAINER" >/dev/null 2>&1; then
    vw_env=$(docker inspect "$VAULTWARDEN_CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}')
    vw() { printf '%s\n' "$vw_env" | sed -n "s/^$1=//p" | head -1; }
    case "$(vw SIGNUPS_ALLOWED)" in false) ;; *) alert "Vaultwarden SIGNUPS_ALLOWED is not false" ;; esac
    case "$(vw INVITATIONS_ALLOWED)" in false) ;; *) warn "Vaultwarden INVITATIONS_ALLOWED is not false" ;; esac
    [ -n "$(vw ADMIN_TOKEN)" ] && warn "Vaultwarden ADMIN_TOKEN is set (/admin enabled)"
    line "Vaultwarden: $(docker inspect "$VAULTWARDEN_CONTAINER" --format '{{.Config.Image}}')"
fi

# ----------------------------- Nginx Proxy Manager ---------------------------
if [ -n "$NPM_DB" ] && [ -f "$NPM_DB" ]; then
    q() { sqlite3 -readonly -separator '|' "$NPM_DB" "$1" 2>/dev/null; }
    q "select id, replace(replace(replace(domain_names,'[',''),']',''),'\"',''), access_list_id, ssl_forced, enabled
       from proxy_host where is_deleted=0 order by id" \
      | awk -F'|' '{print "npm-host " $1 " " $2 " acl=" $3 " ssl_forced=" $4 " enabled=" $5}' >> "$CURRENT"
    q "select id, incoming_port, forwarding_host, forwarding_port, enabled from stream where is_deleted=0" \
      | awk -F'|' '{print "npm-stream " $1 " :" $2 "->" $3 ":" $4 " enabled=" $5}' >> "$CURRENT"
    q "select id, replace(replace(replace(domain_names,'[',''),']',''),'\"',''), enabled from redirection_host where is_deleted=0" \
      | awk -F'|' '{print "npm-redirect " $1 " " $2 " enabled=" $3}' >> "$CURRENT"
    q "select email, is_disabled from user where is_deleted=0" \
      | awk -F'|' '{print "npm-user " $1 " disabled=" $2}' >> "$CURRENT"
    q "select id, name from access_list where is_deleted=0" \
      | awk -F'|' '{print "npm-acl " $1 " " $2}' >> "$CURRENT"
    open_hosts=$(q "select count(*) from proxy_host where is_deleted=0 and enabled=1 and access_list_id=0")
    all_hosts=$(q "select count(*) from proxy_host where is_deleted=0 and enabled=1")
    line "NPM: $all_hosts enabled proxy hosts, $open_hosts without an access list"
    while IFS='|' read -r id name exp; do
        [ -n "$exp" ] || continue
        e=$(date -d "$exp" +%s 2>/dev/null) || continue
        days=$(( (e - NOW_EPOCH) / 86400 ))
        if   [ "$days" -lt "$NPM_CERT_ALERT_DAYS" ]; then alert "NPM certificate $id '$name' expires in ${days}d"
        elif [ "$days" -lt "$NPM_CERT_WARN_DAYS" ];  then warn  "NPM certificate $id '$name' expires in ${days}d"
        else line "NPM cert $id '$name': ${days}d left"; fi
    done < <(q "select id, nice_name, expires_on from certificate where is_deleted=0")
fi

# ----------------------------- Drift -----------------------------------------
sort -u -o "$CURRENT" "$CURRENT"
FIRST_RUN=false
if [ ! -s "$BASELINE" ]; then
    FIRST_RUN=true
    line ""; line "No baseline yet: recording $(wc -l < "$CURRENT") facts as the baseline."
else
    ADDED=$(comm -13 "$BASELINE" "$CURRENT")
    REMOVED=$(comm -23 "$BASELINE" "$CURRENT")
    na=$(printf '%s' "$ADDED" | grep -c .); nr=$(printf '%s' "$REMOVED" | grep -c .)
    if [ "$na" -gt 0 ] || [ "$nr" -gt 0 ]; then
        warn "Attack surface changed since baseline: $na added, $nr removed (review, then --accept)"
        line ""; line "Drift since baseline ($(date -r "$BASELINE" '+%F')):"
        [ "$na" -gt 0 ] && line "$(printf '%s\n' "$ADDED"   | head -n "$MAX_DRIFT_LINES" | sed 's/^/  + /')"
        [ "$nr" -gt 0 ] && line "$(printf '%s\n' "$REMOVED" | head -n "$MAX_DRIFT_LINES" | sed 's/^/  - /')"
        [ "$na" -gt "$MAX_DRIFT_LINES" ] || [ "$nr" -gt "$MAX_DRIFT_LINES" ] && line "  (truncated; run --print for all)"
    else
        line "No drift since baseline ($(date -r "$BASELINE" '+%F'), $(wc -l < "$BASELINE") facts)."
    fi
fi

# First Monday of the month: nudge for the deeper, human-in-the-loop review.
[ "$(date +%u)" = 1 ] && [ "$(date +%-d)" -le 7 ] && line "Monthly review due: run /monthly-review from the homelab repo."

# ----------------------------- Send ------------------------------------------
if [ ${#ALERTS[@]} -gt 0 ]; then
    LEVEL=alert;   SUBJECT="Security: ${#ALERTS[@]} alert(s), ${#WARNS[@]} warning(s)"
elif [ ${#WARNS[@]} -gt 0 ]; then
    LEVEL=warning; SUBJECT="Security: ${#WARNS[@]} warning(s)"
else
    LEVEL=normal;  SUBJECT="Security: OK"
fi
ISSUES=""
for a in "${ALERTS[@]}"; do ISSUES+="ALERT: $a"$'\n'; done
for w in "${WARNS[@]}";  do ISSUES+="WARN: $w"$'\n'; done
FULL="$SUBJECT"$'\n'"${ISSUES:+$ISSUES}"$'\n'"$REPORT"

if [ "$MODE" = print ]; then
    echo "$FULL"
    if $FIRST_RUN; then echo "--- facts that would become the baseline ---"; cat "$CURRENT"; fi
    exit 0
fi

echo "$FULL" > "$DATA_DIR/last-report.txt"
cp "$CURRENT" "$DATA_DIR/last-facts.txt"
if $FIRST_RUN || [ "$MODE" = accept ]; then
    [ -s "$BASELINE" ] && cp "$BASELINE" "$DATA_DIR/baseline.prev.txt"
    cp "$CURRENT" "$BASELINE"
    echo "Baseline written: $BASELINE ($(wc -l < "$BASELINE") facts)"
fi

DESC=$(printf '%s' "${ISSUES:-All checks passed.}" | paste -sd ';' | sed 's/;/; /g' | cut -c1-900)
"$NOTIFY" -e "Security audit" -s "$SUBJECT" -d "$DESC" -i "$LEVEL"

# The full report goes to the reports channel every week, the notification only carries the findings.
if [ -n "$DISCORD_REPORT_WEBHOOK" ]; then
    case "$LEVEL" in alert) color=16739194 ;; warning) color=16758344 ;; *) color=3527577 ;; esac
    body=$(printf '%s' "${ISSUES:+$ISSUES$'\n'}$REPORT" | cut -c1-4000)
    jq -n --arg t "$SUBJECT" --arg d "$body" --argjson c "$color" --arg h "$(hostname)" \
        '{embeds: [{title: $t, description: ("```\n" + $d + "\n```"), color: $c, footer: {text: $h}}]}' \
      | curl -s -m 20 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d @- "$DISCORD_REPORT_WEBHOOK" \
      | grep -q '^2' || echo "WARN: posting report to Discord failed" >&2
fi
[ -r "$HC_KEY_FILE" ] && curl -fsS -m 10 --retry 3 -o /dev/null "https://hc-ping.com/$(cat "$HC_KEY_FILE")/$HC_SLUG"
echo "$FULL"

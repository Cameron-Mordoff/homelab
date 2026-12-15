#!/bin/bash
# =============================================================================
# gluetun-dependents.sh - keep containers that share gluetun's network attached
#
# A container started with --network=container:gluetun joins gluetun's network
# namespace as it exists at that moment. Two things break that link:
#   - gluetun is RECREATED (Unraid update / template edit): new container ID,
#     the dependent still points at the old one. It must be rebuilt, and a
#     plain restart fails.
#   - gluetun is RESTARTED: same ID but a new namespace. The dependent keeps
#     the old, dead one (no route, though the kill switch still holds) until
#     it is restarted.
# Either way the dependent loses its network without leaking. It just stops
# working. This script detects both cases and fixes them. It logs to syslog
# under the tag "gluetun-dependents".
#
# Schedule from the User Scripts plugin: custom cron */5 * * * *
# =============================================================================

GLUETUN="gluetun"
DEPENDENTS=(binhex-deluge)
REBUILD=/usr/local/emhttp/plugins/dynamix.docker.manager/scripts/rebuild_container

set -uo pipefail

log() { logger -t gluetun-dependents "$*"; echo "$*"; }
field() { docker inspect -f "$2" "$1" 2>/dev/null; }

# Only act once gluetun is up and its tunnel passes its own health check.
[[ "$(field "$GLUETUN" '{{.State.Running}}')" == true ]] || { echo "$GLUETUN not running, nothing to do"; exit 0; }
[[ "$(field "$GLUETUN" '{{if .State.Health}}{{.State.Health.Status}}{{end}}')" == healthy ]] || { echo "$GLUETUN not healthy yet, skipping"; exit 0; }

gid=$(field "$GLUETUN" '{{.Id}}')
gstart=$(date -d "$(field "$GLUETUN" '{{.State.StartedAt}}')" +%s)

for c in "${DEPENDENTS[@]}"; do
    mode=$(field "$c" '{{.HostConfig.NetworkMode}}')
    if [[ -z "$mode" ]]; then
        log "$c: container not found, skipped"
        continue
    fi

    # NetworkMode is "container:<id or name>". "none" means Unraid created it
    # while gluetun was down (CreateDocker.php falls back to --network=none).
    target=""
    [[ "$mode" == container:* ]] && target=$(field "${mode#container:}" '{{.Id}}')

    if [[ "$target" != "$gid" ]]; then
        log "$c: network is '$mode', not the current $GLUETUN; rebuilding"
        if "$REBUILD" "$c" >/dev/null 2>&1; then log "$c: rebuilt"; else log "$c: rebuild FAILED"; fi
        continue
    fi

    running=$(field "$c" '{{.State.Running}}')
    cstart=$(date -d "$(field "$c" '{{.State.StartedAt}}')" +%s)
    if [[ "$running" == true && "$cstart" -lt "$gstart" ]]; then
        log "$c: started before $GLUETUN's current namespace; restarting"
        if docker restart "$c" >/dev/null 2>&1; then log "$c: restarted"; else log "$c: restart FAILED"; fi
    fi
done

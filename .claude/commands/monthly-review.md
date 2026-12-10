---
description: Monthly homelab health + security review (read-only; reports, proposes, changes nothing)
---

Run the monthly review of the Unraid server ("Andromeda") and its supporting services. The weekly
`health-report.sh` and `security-audit.sh` cover the mechanical checks; this review covers trends,
things a cron job can't judge, and the backlog.

Ground rules:
- **Read-only.** Change nothing on any system. Every fix goes into the "Proposed actions" list for
  the user to approve one by one.
- No heavy checks unless the user asks (no SMART tests, `restic check`, scans, decodes, rescans).
- SSH: `C:\Windows\System32\OpenSSH\ssh.exe root@192.168.1.10` (Git Bash ssh can't use the agent).
  Pipe scripts in with `bash -s` and strip CR first.
- Secrets come from the PowerShell SecretManagement vault (`Get-Secret -Vault Homelab`). Never print
  them, never write them to the report.
- The repo is public: the report goes to `private/reviews/YYYY-MM.md` (gitignored). Domains,
  subdomains and the exposed-service list stay out of anything committed.
- Respect standing decisions in memory (things the user declined or put on hold, containers kept
  stopped on purpose). Mention an on-hold item at most once, in "Still open", never as a finding.

## 1. Automated checks (run both in print mode, from the repo copies)

- `unraid/health-report.sh --print`
- `unraid/security-audit.sh --print`
- Read the live `security-audit/last-report.txt` and `health-report/last-report.txt` on the flash
  (`/boot/config/plugins/user.scripts/`) to see what the scheduled runs said, and whether the
  security baseline has drifted without an `--accept`.
- If the repo copy and the installed User Script differ (`diff` against
  `/boot/config/plugins/user.scripts/scripts/<name>/script`), say so: unreviewed drift either way.

## 2. Monitoring is itself working

- healthchecks.io: list checks (API key `HealthchecksApiKey`); flag any not `up`, any paused, and any
  whose last ping is older than its period + grace.
- Uptime Kuma: monitors currently down or paused (read-only from its DB or API).
- Unraid notifications: count warning/alert notifications in the last 30 days
  (`/tmp/notifications/archive` and `/boot/config/plugins/dynamix/notifications/archive`); repeats of
  the same subject are a sign of an alert that is being ignored or is noisy.
- Discord status message (`discord-status`) updated within the last 10 minutes.

## 3. Patching

- Unraid OS: installed vs latest stable (Tools > Update OS state, or the update check's cached result).
  Remind: after an OS update, diff the new `/etc/ssh` defaults against the flash `sshd_config`.
- Plugins with real updates pending (the security audit lists them; ignore known downgrades).
- Containers: Diun's last runs (`docker logs Diun --since 720h`) - images with updates not applied.
- **Pinned images** (Vaultwarden, Grafana, grafana-renderer, Tdarr, Doplarr, others pinned by tag):
  current tag vs latest upstream release, and whether the gap includes security fixes (read the
  release notes). Vaultwarden gets priority.
- Containers whose image is older than ~6 months or whose upstream is archived/deprecated.

## 4. Security (beyond the weekly audit)

- Exposure: list enabled NPM proxy hosts, streams and access lists; UniFi port forwards (read-only
  `claude-review` account, vault `UnifiReview`); Cloudflare DNS records that point at home. Every
  internet-reachable service should have an owner and a reason; flag new ones since last month.
- NPM / Cloudflare origin certificate and the webGUI certificate: days left.
- Containers running privileged, host-network, with added caps or the docker socket: still needed?
  Stopped containers that are retired replacements (not the intentionally-stopped ones) are candidates
  for removal.
- Vaultwarden: signups/invitations off, `/admin` off, nightly dump fresh, version current.
- Secrets: `*.conf` / `*.key` / templates holding tokens are 600; no secrets in the repo
  (`git grep` for token/key/password patterns in tracked files).
- Accounts: Unraid users, Grafana users and service accounts, NPM users, Seerr users, Discord roles
  with access to ALERTS/REPORTS/OPS - anything unexpected.
- Credential age: list secrets with a known rotation plan (memory) and how old they are. Only
  suggest rotation where memory doesn't record that the user declined it.

## 5. Resilience

- Backups: newest snapshot per Backrest plan, appdata backup, flash backup, Vaultwarden dump,
  QNAP job state (respect it being paused/off). Note repository size trend if visible.
- **Quarterly (Jan/Apr/Jul/Oct):** offer (don't run) a restore test: one file from each Backrest
  plan to a scratch path, plus open the latest Vaultwarden dump. Record the date it was last done.
- Parity: last check date/result, next scheduled.
- Disks: SMART trends from the health-report state, NVMe wear, array/cache fill trend vs last month.
- Docs: BookStack recovery runbook last updated; anything changed this month that isn't documented.

## 6. Backlog

Read memory for open items, pending DRY_RUN flips, "check after a week" notes and parked to-dos.
For each: still relevant? ready to close? List what is overdue.

## Output

Write `private/reviews/YYYY-MM.md` with:

1. **Verdict** - one line: healthy / needs attention / action required.
2. **Findings** - table: severity (alert/warn/info), area, finding, evidence (command + key output).
3. **Changes since last review** - compare with the previous `private/reviews/*.md` if present.
4. **Proposed actions** - numbered, each with what it changes, how to undo it, and whether it needs
   an off-hours window. Nothing here is done until the user approves that item.
5. **Still open** - backlog items carried forward.

Then give the user the verdict and the proposed actions in chat. Offer (don't do) a short summary
post to Discord #maintenance, and to update memory with decisions the user makes.

# Monitoring and notifications

[← Back to the README](../README.md)

What watches the server, and where each kind of message ends up.

## Health report

`unraid/health-report.sh` runs weekly (Monday 09:00, after the appdata backup) and sends one
Unraid notification, so it reaches whatever agents are enabled (Pushover, Discord, ...). It
is read-only.

It compares each disk's SMART counters (reallocated, pending, uncorrectable, CRC; NVMe wear
and media errors) with **last week's values**, because on second-hand disks the trend
matters more than whether a counter is non-zero. It also checks space, the last parity
check, the newest appdata archive, the last `qnap-backup.sh` run, the newest Backrest
snapshot per plan (read from the restic repo itself, in hours, so a run that failed that
morning is caught), and autostart containers that aren't running. A report is sent even when everything is fine — if the weekly "OK"
stops arriving, something is broken.

```bash
bash health-report.sh --print     # preview: no notification, no state saved
```

Optionally, `DISCORD_REPORT_WEBHOOK` in the conf file posts the full report to a Discord
channel every run, so routine weeks can stay out of the alerts channel.

**`unraid/discord-status.sh`** keeps one live status card in a Discord channel, edited every
5 minutes: Plex, internet, services, storage and off-site backup ages, with anything wrong
listed at the top. The card is an image, drawn by the Grafana image renderer container from a
page the script serves on Docker's own network. If drawing fails, the same facts are posted as
text. It never wakes sleeping disks and checks the backup repo at most every 30 minutes.

Nothing on the server can report the server being down, so the scheduled jobs also ping
[healthchecks.io](https://healthchecks.io), which alerts when a ping is late:
**`unraid/heartbeat.sh`** every 5 minutes, plus the health report, `vaultwarden-dump.sh`
and each Backrest plan when they complete. The project ping key lives on the flash drive
(`healthchecks.key`); without it the scripts skip the ping.

Baselines live on the flash drive (`health-report/smart.state`), so the report still works
when the array won't start. Thresholds can be overridden in
`/boot/config/plugins/user.scripts/health-report.conf`.

## Notifications

Everything reports to one private Discord server through per-channel webhooks. Channels are
split by **what you should do about it**, so only one of them needs to reach a phone:

| Channel | Gets | Phone |
|---|---|---|
| `#critical` | Owner only. Server down (healthchecks.io), disk/array/cache alerts (Unraid), backup errors (Backrest), core services down (Uptime Kuma), AP or switch offline (Grafana), Plex down | push |
| `#warnings` | Owner only. Internet latency or loss (Grafana), secondary services down, lasting Radarr/Sonarr problems (`arr-health.sh`), Plex remote access, new streaming device | - |
| `#status` | One live status card, edited every 5 minutes (`discord-status.sh`) | - |
| `#weekly` | `weekly-summary.sh`: a recap image with hours watched, a daily chart, the most watched posters and what was added. In the first week of January also `year-review.sh`, the same for the whole year | - |
| `#server-reports` | Owner only. The full health report and security audit, every week (findings also go to `#critical`) | - |
| `#updates` | Owner only. One card a week with the updates that are waiting, security fixes first (`updates-card.sh`), and Plex updates | - |
| `#new-on-plex` | A card per new movie or show, posted through Tautulli ([`new-on-plex.py`](../tautulli/new-on-plex.py)) | - |
| `#now-playing` | Owner only. One live card per viewer and title: progress, end time, device and quality (`now-playing.sh`) | - |
| `#downloads` | One card per title Radarr or Sonarr added, upgraded or removed (`download-cards.sh`), finished torrents that were cleaned up | - |
| `#changelog` | Pushes to this repo | - |
| `#requests` | One card per request, edited until it's ready, and `/request` itself ([`media-requests`](../media-requests) bot) | - |
| `#problems` | Owner only. One card per report from "Report a problem": the file, how it was played, and buttons to close it or reply (`media-requests` bot) | - |
| `#books` | New books in the Calibre library (`book-requests` bot) | - |

**[`media-requests/`](../media-requests)** answers `/request`: search with what's already on Plex marked, a card
with artwork and a season picker, and a request made as that person's own Seerr account, so their limits
apply. `/link` (owner only) connects a Discord user to a Seerr account.

**"Report a problem"** ([`problems.py`](../media-requests/problems.py)) is a button on the cards of titles that are on
Plex, and `/problem` for everything else. A form asks what's wrong. The report becomes an issue in Seerr and a card in
`#problems`, with what Tautulli knows: the sound tracks and subtitles in the file, the device it was played on, whether
it was transcoded, and how many others watched it to the end. *Fixed* closes the issue and tells the person, *Reply* sends
them a message they can answer. It's on when `PROBLEMS_CHANNEL_ID` is set. `REPORT_BUTTON=true` in the settings of
`new-on-plex.py` and `request-status.sh` puts the button on their messages too.

**`unraid/request-status.sh`** (every 10 minutes) DMs each requester one live status card for
their Seerr request, edited in place: episodes on Plex, download progress and ETA from the
Sonarr/Radarr queues, and what hasn't aired yet. A new message pings them when everything aired
is on Plex. Failed downloads, or episodes with no release 24 hours after airing, go to `#warnings`.

**`unraid/weekly-summary.sh`** and **`unraid/year-review.sh`** turn Tautulli's play history into
pictures: one for the past week, five for the past year. They count movies and TV only, so home
videos never show up, and they never name who watched what. Part of a year, with invented data:

<img src="assets/year-heatmap.webp" width="560" alt="Year in review: a heatmap of viewing hours by weekday and hour, and a bar chart of hours per month for movies and TV">

Alerts all follow one pattern: the title says what is wrong, the text says what it breaks and what
to try first, and the small print names the tool. Each tool posts directly, because a shared relay
would be one more thing that can fail silently. The message templates for Uptime Kuma, Grafana and
Tautulli are in [`alerts/`](../alerts); Unraid's go through `unraid/notify-discord-agent.sh`.
**`unraid/arr-health.sh`** replaces the health notifications built into Radarr and Sonarr, which
report every short hiccup once per app: it waits until a problem has lasted (30 minutes, or 6 hours
for a single indexer), posts one card, and edits that card when it clears. It checks in with an Uptime Kuma push monitor after every
good run, so its own silence is noticed.

Webhook URLs live in each app's own config or in `*.conf` files on the flash drive, never here.
Uptime Kuma checks services every minute without the Docker socket.

## Server inventory

`unraid/collect-inventory.sh` dumps system, storage, share, network, Docker, remote-access
and plugin configuration as plain text. It changes nothing. Container environment variables
are printed as names only (except `PUID`/`PGID`/`UMASK`/`TZ`), and WireGuard keys and
password-like values are masked.

```bash
bash collect-inventory.sh > /boot/inventory-$(date +%F).txt
```

The output still contains LAN addresses, MACs and hostnames — review it before sharing,
and don't commit it.

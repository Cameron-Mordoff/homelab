<p align="center">
  <img src="docs/assets/banner.svg" alt="homelab: automation for an Unraid media server" width="100%">
</p>

<p align="center">
  <a href="https://github.com/Cameron-Mordoff/homelab/actions/workflows/lint.yml"><img src="https://github.com/Cameron-Mordoff/homelab/actions/workflows/lint.yml/badge.svg?branch=main" alt="Lint status"></a>
  <a href="https://github.com/Cameron-Mordoff/homelab/commits/main"><img src="https://img.shields.io/github/last-commit/Cameron-Mordoff/homelab?label=last%20commit" alt="Last commit"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT license"></a>
  <br>
  <img src="https://img.shields.io/badge/Unraid-F15A2C?logo=unraid&logoColor=white" alt="Unraid">
  <img src="https://img.shields.io/badge/Bash-4EAA25?logo=gnubash&logoColor=white" alt="Bash">
  <img src="https://img.shields.io/badge/PowerShell-7-5391FE" alt="PowerShell 7">
  <img src="https://img.shields.io/badge/Python-3.12-3776AB?logo=python&logoColor=white" alt="Python 3.12">
  <img src="https://img.shields.io/badge/Node.js-5FA04E?logo=nodedotjs&logoColor=white" alt="Node.js">
  <img src="https://img.shields.io/badge/Docker-2496ED?logo=docker&logoColor=white" alt="Docker">
</p>

<p align="center">
  <a href="#what-it-looks-like">What it looks like</a> ·
  <a href="#whats-here">What's here</a> ·
  <a href="#how-it-fits-together">How it fits together</a> ·
  <a href="#getting-started">Getting started</a> ·
  <a href="#script-catalogue">Script catalogue</a> ·
  <a href="#secrets">Secrets</a>
</p>

The scripts, bots and notes that run my Unraid home server: keeping a Plex library lean,
backing up what can't be replaced, and saying something when it breaks.

It all runs against a live server, so the scripts are written on the assumption that they
will fail:

- **Grab first, delete last.** An oversized file is removed only after its replacement has
  downloaded and been checked.
- **A backup can't wipe itself.** The mirror job refuses to run if its source is missing or
  has shrunk, and caps how much it may delete.
- **Silence is an alarm.** Scheduled jobs check in with an outside service that alerts when
  one goes quiet, including when the whole server does.

The library-slimming scripts have recovered about **840 GB** of movies so far, and traced another
620 GB to just [3% of the TV files](docs/library-slimming.md).

## What it looks like

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/assets/status-card.webp" alt="Status card: all systems operational, Plex online with 3 watching, 11 ms internet latency, 28 of 28 services running, storage and off-site backups">
      <br><br>
      <img src="docs/assets/weekly-recap.webp" alt="Weekly recap: 52 hours watched, 64 plays, 9 people watching, a chart of hours per day and posters of the most watched movies and shows">
    </td>
    <td width="50%" valign="top">
      <img src="docs/assets/discord-cards.webp" alt="Four Discord cards: a new movie on Plex, a requested show with some episodes ready, a downloaded season, and a warning that a download client can't be reached">
    </td>
  </tr>
</table>

What the server posts in Discord, made by the scripts in this repo. The titles, people and
numbers are invented.

## What's here

| Area | What it does |
|---|---|
| [**Library slimming**](docs/library-slimming.md) | Finds oversized remuxes and bloated encodes in Radarr and Sonarr and replaces them at a sane bitrate |
| [**Media automation**](docs/media-automation.md) | Catches missed releases, clears stuck imports, retires seeded-out torrents, adds well-rated new titles, and strips unwanted audio and subtitle tracks with Tdarr |
| [**Backups**](docs/backups.md) | Weekly appdata and flash archives, mirrored to a QNAP over SSH, with the irreplaceable subset sent off-site through restic |
| [**Requests**](docs/monitoring.md) | `/request` in Discord: search with artwork, pick seasons, follow a progress card, hear when it's ready to watch, and report a problem with it |
| [**Monitoring**](docs/monitoring.md) | Weekly health report, a live Discord status card, dead-man checks, viewing recaps, statistics for Grafana, and a redacted config inventory |
| [**Security audit**](docs/security-audit.md) | Weekly hard rules, plus drift of the attack surface against an accepted baseline |
| [**Books**](docs/books.md) | A Discord bot for ebook requests: family asks, admin approves, it lands on the Kindle |
| [**Deal monitor**](deal-monitor/README.md) | Containerised watcher for open-box stock and sale prices. *Experimental: not yet working against a live store* |

## How it fits together

```mermaid
flowchart TB
    subgraph media["Media"]
        direction LR
        req["Requests and<br/>trending lists"] --> arr["Radarr / Sonarr"]
        slim["Library slimming"] --> arr
        arr --> dl["Download clients"] --> lib[("Library")] --> plex["Plex"]
        tdarr["Tdarr cleanup"] <--> lib
    end

    subgraph backup["Backups"]
        direction LR
        app["App data"] --> arc["Weekly archives"]
        arc --> qnap[("QNAP mirror")]
        shows["Media shares"] --> qnap
        arc --> b2[("Off-site, restic")]
        vids["Home videos"] --> b2
    end

    subgraph watch["Monitoring"]
        direction LR
        jobs["Health report, security<br/>audit, status card"] --> discord["Discord"]
        beat["Heartbeat and<br/>job check-ins"] --> hc["healthchecks.io"] -- "ping is late" --> discord
    end

    media ~~~ backup ~~~ watch
```

## Getting started

These are written for my setup, so treat them as something to adapt rather than install.
Each script opens with a comment explaining what it does, why it works that way, and what
to configure.

**From a workstation** (PowerShell 7). Start with a report; it only reads:

```powershell
git clone https://github.com/Cameron-Mordoff/homelab.git
cd homelab
.\sonarr\Get-SonarrSizeReport.ps1 -BaseUrl http://localhost:8989 -Detailed
```

The `Set-*`, `Merge-*` and `Compare-*` scripts print what they would change. Add `-Apply` to do it.

**On the server** (Bash, with `jq` and `curl`):

1. Create a script in the **User Scripts** plugin and paste one in from [`unraid/`](unraid).
2. Put its key or config file on the flash drive. See [Secrets](#secrets).
3. Check `DRY_RUN` at the top, run it once by hand, and read the log.
4. Set the schedule given in the script's header.

Later, [`Compare-UnraidScripts.ps1`](unraid/Compare-UnraidScripts.ps1) shows which installed
scripts have fallen behind the repo and updates them, keeping the server's `DRY_RUN` value.

> [!WARNING]
> Not every script starts in preview mode. The ones that delete library files, torrents or
> backup copies ship with `DRY_RUN=true`. Routine jobs ship live. The catalogue below says
> which is which.

## Script catalogue

**Preview**: changes nothing until you set `DRY_RUN=false`.
**Live**: acts on the first run; "switch" means it has a `DRY_RUN` setting you can turn on.
**Report**: reads, then posts or prints; `--print` previews where listed.

<details open>
<summary><b>Library and media</b></summary>

| Script | What it does | Schedule | Ships as |
|---|---|---|---|
| [`radarr-regrab.sh`](unraid/radarr-regrab.sh) | Replaces oversized movies, deleting the old file last | Hourly | Preview |
| [`sonarr-reclaim.sh`](unraid/sonarr-reclaim.sh) | Same idea for TV episodes, paced by a daily cap | Hourly | Preview |
| [`top250-protect.sh`](unraid/top250-protect.sh) | Tags IMDb Top 250 films so `radarr-regrab.sh` leaves them alone | Daily | Live, switch |
| [`arr-missing-search.sh`](unraid/arr-missing-search.sh) | Searches for recent releases that RSS missed | Every 4 h | Live, switch |
| [`arr-import-unstick.sh`](unraid/arr-import-unstick.sh) | Clears downloads stuck on Manual Import | Every 15 min | Live, switch |
| [`deluge-seed-cleanup.sh`](unraid/deluge-seed-cleanup.sh) | Removes torrents that have met their tracker's seed time | Daily | Preview |
| [`hype-gate.sh`](unraid/hype-gate.sh) | Adds trending titles that pass a fresh ratings check | Daily | Live, switch |
| [`language-audit.sh`](unraid/language-audit.sh) | Lists files with no English or original-language audio | Weekly | Report, `--print` |
| [`tdarr-requeue-errors.sh`](unraid/tdarr-requeue-errors.sh) | Retries files Tdarr failed on for temporary reasons | Weekly | Live, switch |
| [`plex-collection-sort.sh`](unraid/plex-collection-sort.sh) | Puts film series in release order in Plex | Weekly | Live, `--print` |

</details>

<details>
<summary><b>Backups and data integrity</b></summary>

| Script | What it does | Schedule | Ships as |
|---|---|---|---|
| [`qnap-backup.sh`](unraid/qnap-backup.sh) | Mirrors archives and media to a QNAP over SSH | Set your own | Preview |
| [`vaultwarden-dump.sh`](unraid/vaultwarden-dump.sh) | Takes a consistent SQLite snapshot for the off-site backup | Daily | Live, switch |
| [`videos-checksum.sh`](unraid/videos-checksum.sh) | Re-reads home videos to catch bit rot | Monthly | Live |
| [`smart-selftest.sh`](unraid/smart-selftest.sh) | Starts extended SMART tests on the array disks | Quarterly | Live |

</details>

<details>
<summary><b>Monitoring and notifications</b></summary>

| Script | What it does | Schedule | Ships as |
|---|---|---|---|
| [`health-report.sh`](unraid/health-report.sh) | Disks, space, parity, backups and containers in one report | Weekly | Report, `--print` |
| [`security-audit.sh`](unraid/security-audit.sh) | Security rules, plus drift from the accepted baseline | Weekly | Report, `--print` |
| [`weekly-summary.sh`](unraid/weekly-summary.sh) | Draws a recap of the week: hours watched, plays, a daily chart and the most watched posters | Weekly | Report, `--print` |
| [`year-review.sh`](unraid/year-review.sh) | The year in five images: top shows and movies, genres, busiest hours, records. Optional private version per person | Yearly | Report, `--print` |
| [`arr-health.sh`](unraid/arr-health.sh) | One Discord card per lasting Radarr/Sonarr problem, edited when it clears | Every 10 min | Report, `--print` |
| [`download-cards.sh`](unraid/download-cards.sh) | One Discord card per title Radarr or Sonarr added, upgraded or removed; a season fills one card | Every 5 min | Live, `--print` |
| [`now-playing.sh`](unraid/now-playing.sh) | A live Discord card per viewer and title, with the title's artwork: progress, end time, quality. Shrinks to a few lines when they stop | Every minute | Live, `--print` |
| [`updates-card.sh`](unraid/updates-card.sh) | One card a week with the container, Unraid and plugin updates that are waiting. Knows what pinned versions are missing, and puts security fixes first | Daily | Report, `--print` |
| [`notify-discord-agent.sh`](unraid/notify-discord-agent.sh) | Readable Unraid notifications in Discord, replaces the stock agent | On event | Live |
| [`discord-status.sh`](unraid/discord-status.sh) | One live status card, edited in place | Every 5 min | Live |
| [`request-status.sh`](unraid/request-status.sh) | Messages each requester a progress card | Every 10 min | Live, switch |
| [`heartbeat.sh`](unraid/heartbeat.sh) | Tells healthchecks.io the server is alive | Every 5 min | Live |
| [`tautulli-recent-gate.sh`](unraid/tautulli-recent-gate.sh) | Keeps old items out of the "new on Plex" feed | Hourly | Live, switch |
| [`plex-history.sh`](unraid/plex-history.sh) | Copies Tautulli's play history into InfluxDB, for a Grafana dashboard | Every 15 min | Live, `--print` |
| [`container-stats.sh`](unraid/container-stats.sh) | Stores CPU and memory per container, and disk temperatures, in InfluxDB for Grafana | Every minute | Live, `--print` |
| [`library-stats.sh`](unraid/library-stats.sh) | Works out how the Radarr and Sonarr library grew over the years, for Grafana | Daily | Live, `--print` |
| [`desktop-status.sh`](unraid/desktop-status.sh) | Stores what Plex is playing and what comes next in InfluxDB, for widgets on a PC | Every minute | Live, `--print` |
| [`collect-inventory.sh`](unraid/collect-inventory.sh) | Dumps the server's configuration, secrets masked | By hand | Report |

</details>

<details>
<summary><b>Housekeeping</b></summary>

| Script | What it does | Schedule | Ships as |
|---|---|---|---|
| [`boot-restart.sh`](unraid/boot-restart.sh) | Restarts containers that lose a DNS race at boot | Array start | Live |
| [`gluetun-dependents.sh`](unraid/gluetun-dependents.sh) | Reattaches containers that share gluetun's network | Every 5 min | Live |
| [`npm-log-rotate.sh`](unraid/npm-log-rotate.sh) | Rotates Nginx Proxy Manager's per-host logs | Daily | Live |

</details>

<details>
<summary><b>Workstation scripts and other tools</b></summary>

| Tool | What it does | Ships as |
|---|---|---|
| [`Get-RadarrSizeReport.ps1`](radarr/Get-RadarrSizeReport.ps1) | Finds oversized movies and estimates the savings | Report |
| [`Get-SonarrSizeReport.ps1`](sonarr/Get-SonarrSizeReport.ps1) | Ranks shows by the space a smaller version would free | Report |
| [`Set-RadarrQualityConfig.ps1`](radarr/Set-RadarrQualityConfig.ps1) | Size limits and the 1080p movie profile | Preview, `-Apply` |
| [`Set-Radarr4kProfile.ps1`](radarr/Set-Radarr4kProfile.ps1) | Formats, sizes and profile for a separate 4K instance | Preview, `-Apply` |
| [`Set-SonarrQualityConfig.ps1`](sonarr/Set-SonarrQualityConfig.ps1) | Size caps and the 1080p and 720p TV profiles | Preview, `-Apply` |
| [`Set-SonarrSeriesProfile.ps1`](sonarr/Set-SonarrSeriesProfile.ps1) | Assigns shows to profiles in bulk from the report | Preview, `-Apply` |
| [`Merge-ArrQualityProfile.ps1`](arr/Merge-ArrQualityProfile.ps1) | Moves titles off old profiles and removes the empty ones | Preview, `-Apply` |
| [`Compare-UnraidScripts.ps1`](unraid/Compare-UnraidScripts.ps1) | Shows where the server's scripts differ from this repo, and updates the ones that are behind | Preview, `-Apply` |
| [Tdarr plugin](tdarr/Tdarr_Plugin_hl01_Keep_English_And_Original.js) | Drops unwanted audio and subtitle tracks without re-encoding | Live |
| [Tdarr preview](tdarr/preview-language-cleanup.js) | Shows what the plugin would change across the library | Report |
| [`new-on-plex.py`](tautulli/new-on-plex.py) | Tautulli script that announces new movies and episodes in Discord with Plex artwork and buttons | Live, `--print` |
| [`alerts/`](alerts) | Message templates for Grafana, Uptime Kuma and Tautulli, so every alert reads the same way | Templates |
| [`book-requests/`](book-requests) | Discord bot for ebook requests and Send to Kindle | Service |
| [`media-requests/`](media-requests) | Discord bot for movie and show requests through Seerr: search, artwork, season picker, and a "Report a problem" button | Service |
| [`desktop-widgets/`](desktop-widgets) | Rainmeter widgets for a Windows desktop: server health, a rack with live drive lights, Plex, coming up, internet, PC, weather and tides | Skins |
| [`living-ocean/`](living-ocean) | Live wallpaper for Wallpaper Engine: the sea with the real sun, stars, weather, swell and tide | Wallpaper |
| [`deal-monitor/`](deal-monitor) | Open-box and sale price watcher | Service |

</details>

## Secrets

Nothing secret or site-specific is committed:

| What | Where it lives |
|---|---|
| API keys for workstation scripts | A [SecretManagement](https://learn.microsoft.com/powershell/utility-modules/secretmanagement/overview) vault; scripts fall back to it when `-ApiKey` is omitted |
| API keys for server scripts | `/boot/config/plugins/user.scripts/*.key` on the flash drive (`chmod 600`) |
| Hosts, usernames, webhook URLs | `*.conf` next to the keys on the flash drive, or the app's own config |
| Container secrets | An env file in the container's appdata folder (`chmod 600`) |
| Reports, ledgers, inventory output | Local only; `.gitignore` covers `*.csv`, `*.log` and `inventory-*.txt` |

```powershell
Install-Module Microsoft.PowerShell.SecretManagement, Microsoft.PowerShell.SecretStore -Scope CurrentUser
Register-SecretVault -Name Homelab -ModuleName Microsoft.PowerShell.SecretStore -DefaultVault
Set-Secret -Name RadarrApiKey   # prompts; same for SonarrApiKey
```

## Built with

[Unraid](https://unraid.net) ·
[Radarr](https://radarr.video) ·
[Sonarr](https://sonarr.tv) ·
[Seerr](https://github.com/seerr-team/seerr) ·
[Tdarr](https://tdarr.io) ·
[Tautulli](https://tautulli.com) ·
[Backrest](https://github.com/garethgeorge/backrest) ·
[Calibre-Web-Automated](https://github.com/crocodilestick/Calibre-Web-Automated) ·
[Grafana](https://grafana.com) ·
[InfluxDB](https://www.influxdata.com) ·
[Uptime Kuma](https://github.com/louislam/uptime-kuma) ·
[healthchecks.io](https://healthchecks.io)

## License

[MIT](LICENSE). Use anything here, but read a script before you point it at your own library.

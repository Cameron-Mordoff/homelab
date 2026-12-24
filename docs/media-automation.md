# Media automation

[← Back to the README](../README.md)

The jobs that fill the gaps between Radarr, Sonarr, the download clients, Tdarr and Plex. Shrinking oversized files has its own page: [library slimming](library-slimming.md).

## Missing-release safety net

Radarr and Sonarr only grab new releases from RSS and never re-search a monitored item on
their own, so a release that slips between polls can stay missing until someone clicks
Search. **`unraid/arr-missing-search.sh`** (every 4 hours) does that click for recent items
only: Sonarr episodes that aired in the last 14 days (and at least 4 hours ago, so RSS gets
the first go), and Radarr movies released in the last 60 days. Anything already downloading
is skipped, and each run is capped. API keys are read from each app's `config.xml`. It pings
healthchecks.io like the other scheduled jobs.

## Stuck imports

A finished download Radarr or Sonarr won't import sits in the queue waiting for someone to
click Manual Import. **`unraid/arr-import-unstick.sh`** (every 15 minutes) clears those
after they've been stuck 30 minutes, without forcing in anything it can't verify. A movie
that was matched to the release by indexer ID is imported only if nothing is on disk yet,
the release title and year match the movie, and the one main video file runs within 5% of
the movie's runtime. Anything wrong or unverifiable is blocklisted and searched again;
episodes always go that way, since a runtime check can't tell one episode from the next.
"Not an upgrade" leftovers are removed, and disk errors or unlinked items are only posted.
Every outcome goes to Discord `#warnings`. Movies `radarr-regrab.sh` has in flight are left
to it.

## Seeded-out torrents

Private trackers want a minimum seed time, and after that the torrent just sits in Deluge:
Deluge's queue rules only stop on ratio, and Radarr/Sonarr can't remove on seed time with
Deluge. **`unraid/deluge-seed-cleanup.sh`** (daily) removes a torrent and its data once it
has seeded the tracker's minimum (TorrentLeech: 8 days, by Deluge's own seeding time), but
only if it carries an arr label and every video file is hardlinked into the library, so
deleting the data drops only the torrent's link. Unlabeled manual grabs are never touched;
seeded-out torrents that were never imported (a RAR'd release, say) are kept and posted to
Discord once. Removals post to `#downloads`. The decision and removal run inside the Deluge
container, which has the Deluge client library.

## Trending titles

**`unraid/hype-gate.sh`** (daily) adds new movies and shows people are talking about,
without filling the server with whatever happens to be popular. Two MDBList dynamic lists
(popular, recent, rating-filtered) nominate titles, but MDBList filters on cached ratings
that lag behind, so a film that opened at 7.4 and settled at 6.2 is still on its list. The
script re-checks every nominee against IMDb's daily ratings dataset (rating and vote count),
Rotten Tomatoes when present, original language and genre, and adds only what passes.
Movies come from a Radarr import list with auto-add off; shows come from the MDBList JSON.
Added titles are tagged `hype`; shows get their first season only.

## Tdarr

Tdarr never re-encodes anything here. Its Movies and TV libraries run one classic plugin,
**`tdarr/Tdarr_Plugin_hl01_Keep_English_And_Original.js`**, which keeps English, the
title's original language (from Radarr for movies, Sonarr for episodes) and untagged
audio, drops other audio and subtitle tracks, removes embedded cover art and attachments
(fonts stay while an ASS/SSA subtitle needs them), and tags a lone untagged audio track
with the original language. MKVs that only need a tag or attachments removed are edited in
place with `mkvpropedit`; anything else is remuxed with `-c copy`.

Temporary problems (file still hardlinked to a seeding torrent, Radarr/Sonarr unreachable)
make the plugin throw, so the file lands in Tdarr's error table instead of being marked
done. **`unraid/tdarr-requeue-errors.sh`** (weekly) puts those back in the queue.
Thorough health checks (every frame decoded) run overnight only, and failures post to
Discord. `tdarr/preview-language-cleanup.js` shows what the plugin would change across the
whole library without changing anything.

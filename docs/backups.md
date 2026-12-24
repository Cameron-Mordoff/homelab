# Backups

[← Back to the README](../README.md)

1. **Appdata Backup plugin** (weekly) archives each container's appdata, plus the flash
   drive, to an array-only `backups` share. Containers are stopped one at a time while their
   folder is archived. Metrics databases and regenerable caches (posters, Plex metadata) are
   skipped.
2. **`unraid/qnap-backup.sh`** mirrors those archives and the media shares to a QNAP over
   SSH with `rsync --delete`. Because an exact mirror of an empty source is an empty backup,
   it refuses to run if a source is missing or has shrunk past a per-job threshold, and caps
   deletions per run.
3. **Backrest** (restic) sends the irreplaceable subset off-site to Backblaze B2: home videos,
   the appdata archives and Vaultwarden. Archives are written uncompressed so restic can
   deduplicate them week to week; restic compresses them itself.
   **`unraid/vaultwarden-dump.sh`** (daily) takes a consistent `sqlite3 .backup` snapshot of
   Vaultwarden for it to pick up, since copying a live WAL-mode database may not restore.

Host and user come from `/boot/config/plugins/user.scripts/qnap-backup.conf`:

```bash
QNAP_HOST="192.0.2.15"
QNAP_USER="backupuser"
```

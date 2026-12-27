#!/bin/bash
# =============================================================================
# container-stats.sh - CPU and memory per container, and disk temperatures, for Grafana
#
# The kernel already counts what every container uses (cgroup v2), so this reads
# those counters once a minute and stores them in their own InfluxDB 1.8 database.
# It replaces cAdvisor, which needs wide access to the host and runs all day.
#
#   containers   cpu      average share of the whole CPU since the last run, percent
#                cpu_s    CPU seconds used since the last run; add these up for totals
#                memory   bytes in use without reclaimable cache, same as "docker stats"
#   disks        temp     degrees Celsius
#
# CPU comes from running totals, so a spike between two runs is averaged in, never
# missed. "Unraid (host)" is everything outside the containers: shares, parity, VMs.
# Temperatures are the ones Unraid last read. Sleeping disks are skipped, not woken.
#
#   bash container-stats.sh --print    # show what would be stored, write nothing
#
# Schedule from the User Scripts plugin: * * * * *
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
export INFLUX_URL="http://127.0.0.1:8086"
export INFLUX_DB="server"
export KEEP="17520h"                             # 2 years, like Prometheus
export DISKS_INI="/var/local/emhttp/disks.ini"
export STATE_FILE="/tmp/container-stats.json"    # totals from the last run
export MAX_GAP=600                               # seconds; after a longer pause, start over
# -----------------------------------------------------------------------------

command -v python3 >/dev/null || { echo "python3 not found"; exit 1; }
[ -r /sys/fs/cgroup/docker/cpu.stat ] || { echo "no cgroup v2 data for Docker, is it running?"; exit 1; }
exec 9> /tmp/container-stats.lock; flock -n 9 || { echo "already running"; exit 0; }

python3 - "$@" <<'PY'
import configparser, json, os, subprocess, sys, time, urllib.error, urllib.parse, urllib.request
from pathlib import Path

E = os.environ
CGROUP = Path("/sys/fs/cgroup")
unknown = [a for a in sys.argv[1:] if a != "--print"]
if unknown:
    raise SystemExit(f"unknown option: {unknown[0]}")
PRINT = "--print" in sys.argv


def stat(path):
    return {k: int(v) for k, v in (line.split() for line in path.read_text().splitlines())}


def post(path, params, body):
    url = f"{E['INFLUX_URL']}/{path}?{urllib.parse.urlencode(params)}"
    with urllib.request.urlopen(urllib.request.Request(url, data=body), timeout=15) as r:
        return r.read()


def store(body):
    for attempt in (1, 2):
        try:
            return post("write", {"db": E["INFLUX_DB"], "precision": "s"}, body)
        except urllib.error.HTTPError as err:
            reason = err.read().decode(errors="replace")[:300]
            if attempt == 1 and "database not found" in reason:
                post("query", {"q": f'CREATE DATABASE "{E["INFLUX_DB"]}" WITH DURATION {E["KEEP"]} REPLICATION 1 SHARD DURATION 168h NAME "autogen"'}, b"")
                continue
            raise SystemExit(f"InfluxDB refused the data: {reason}")
        except OSError as err:
            raise SystemExit(f"InfluxDB is not answering: {err}")


tag = lambda v: v.replace("\\", "").replace(",", "\\,").replace("=", "\\=").replace(" ", "\\ ")

names = subprocess.run(["docker", "ps", "--no-trunc", "--format", "{{.ID}} {{.Names}}"],
                       capture_output=True, text=True, timeout=20, check=True).stdout.splitlines()
now, used, memory, label = time.time(), {}, {}, {}
for cid, name in (line.split(" ", 1) for line in names):
    group = CGROUP / "docker" / cid
    try:
        used[cid] = stat(group / "cpu.stat")["usage_usec"]
        memory[cid] = max(0, int((group / "memory.current").read_text()) - stat(group / "memory.stat")["inactive_file"])
        label[cid] = name
    except FileNotFoundError:
        continue        # stopped a moment ago
used["host"] = stat(CGROUP / "cpu.stat")["usage_usec"] - stat(CGROUP / "docker" / "cpu.stat")["usage_usec"]
label["host"] = "Unraid (host)"

try:
    before = json.loads(Path(E["STATE_FILE"]).read_text())
except (OSError, ValueError):
    before = {}
gap = now - before.get("time", 0)
known = before.get("used", {}) if 5 < gap <= float(E["MAX_GAP"]) else None

lines, stamp = [], int(now)
for cid, total in used.items():
    fields = [f"memory={memory[cid]}i"] if cid in memory else []
    if known is not None and (cid in known or cid != "host"):
        last = known.get(cid, 0)
        # A restarted container counts from zero again, so everything it has used is new
        spent = (total - last if total >= last else total if cid != "host" else 0) / 1e6
        fields += [f"cpu_s={spent:.4f}", f"cpu={100 * spent / gap / os.cpu_count():.4f}"]
    if fields:
        lines.append(f"containers,name={tag(label[cid])} {','.join(fields)} {stamp}")

ini = configparser.ConfigParser(interpolation=None, strict=False)
try:
    ini.read(E["DISKS_INI"])
except configparser.Error as err:
    print(f"can't read disk temperatures: {err}")
for section in ini.sections():
    disk = {k: v.strip('"') for k, v in ini[section].items()}
    if disk.get("temp", "").isdigit() and disk.get("spundown") != "1":
        lines.append(f"disks,name={tag(disk['name'])} temp={disk['temp']}i {stamp}")

if PRINT:
    print("\n".join(lines))
    sys.exit()
store("\n".join(lines).encode())
# Saved only after a successful write, so CPU used while InfluxDB was down still counts
Path(E["STATE_FILE"]).write_text(json.dumps({"time": now, "used": used}))
print(f"stored {len(lines)} lines" + ("" if known is not None else ", CPU starts with the next run"))
PY

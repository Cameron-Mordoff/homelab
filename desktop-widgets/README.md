# Desktop widgets

Six [Rainmeter](https://www.rainmeter.net) widgets that share one dark, see-through look. They
need Rainmeter 5 and hold no API keys: everything about the server comes from Prometheus and
InfluxDB on the LAN.

| Widget | Shows | Data |
|---|---|---|
| **PC** | CPU and GPU with temperature and watts, memory, network | Windows, and MSI Afterburner through a small helper |
| **Andromeda** (the server) | CPU over 24 hours, array, cache, memory, disk temperatures, busiest containers | node_exporter in Prometheus, [`container-stats.sh`](../unraid/container-stats.sh) |
| **Plex** | Who is watching what, with posters and time left, or the last things watched | [`desktop-status.sh`](../unraid/desktop-status.sh), [`plex-history.sh`](../unraid/plex-history.sh) |
| **Upcoming** | The next episode of each show, and movies still to come | [`desktop-status.sh`](../unraid/desktop-status.sh) |
| **Internet** | Latency, traffic and packet loss over 24 hours | UniFi gateway through [UniFi Poller](https://unpoller.com) |
| **Clock** | Time, date, weather and the next 24 hours | [Open-Meteo](https://open-meteo.com), free for non-commercial use |

When a source stops answering, the widget says so instead of showing old numbers as if they were live.

## Install or update

Close Rainmeter first, or the helper can't be replaced. Then, from the root of this repo:

```powershell
$skins = "$([Environment]::GetFolderPath('MyDocuments'))\Rainmeter\Skins\Homelab"
$res   = "$skins\@Resources"
New-Item -ItemType Directory -Force "$res\Posters" | Out-Null
Copy-Item .\desktop-widgets\Homelab\* $skins -Recurse -Force
if (-not (Test-Path "$res\Local.inc")) { Copy-Item "$res\Local.example.inc" "$res\Local.inc" }

# Build the Afterburner helper with the compiler that comes with Windows
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /optimize `
    "/out:$res\Bin\AfterburnerBridge.exe" "$res\Bin\AfterburnerBridge.cs"
```

Put your server's address, graphics memory and location in `@Resources\Local.inc`. Git ignores
that file, and an update leaves it alone. Then start Rainmeter and load the widgets from
**Homelab** in its Manage window.

## Good to know

- Colors, fonts and card width are in `@Resources\Style.inc`.
- Warning limits are at the top of each `.lua` file. Disks may reach 50 °C, the cache drive 70 °C.
- Packet loss counts when two or more of the gateway's checks fail within the same minute. One
  failed check means little, because each only sends a few packets.
- The helper copies Afterburner's readings to the registry once a second, in a key that Windows
  keeps in memory, and quits with Rainmeter.
- Save the widgets' `.lua` files as UTF-8 **with BOM**. Without it, Rainmeter garbles symbols like °.
- InfluxDB has no login here, so anyone on the LAN can read what these widgets read, including who
  is watching what.

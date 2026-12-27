# Living Ocean

A live wallpaper for [Wallpaper Engine](https://www.wallpaperengine.io): the sea from a bluff, as it is
right now at a place you choose. It is drawn as it runs with WebGL. Only the pelicans are pictures.

![Sunrise over the sea, with small clouds and the sun's reflection on the water](../docs/assets/living-ocean.webp)

| Part | Follows | Data |
|---|---|---|
| **Sun, moon, planets, stars** | Their real positions. About 5000 stars, as many as the eye can see | Calculated on the PC |
| **Clouds, fog, rain, wind** | The weather, every 15 minutes | [Open-Meteo](https://open-meteo.com), free for non-commercial use |
| **Waves** | Height, period and direction of the swell, every hour | Open-Meteo |
| **Waterline** | The tide, with sand that stays wet as it falls | [NOAA](https://tidesandcurrents.noaa.gov) |
| **Pelicans** | Daylight. About every four minutes, one or a line of up to eight glides past | Made up |

Two monitors show one wide view, with the same waves on both.

## Install or update

From the root of this repo. If Wallpaper Engine is in another Steam library, change the first line:

```powershell
$engine = "${env:ProgramFiles(x86)}\Steam\steamapps\common\wallpaper_engine"
$ocean  = "$engine\projects\myprojects\living-ocean"
New-Item -ItemType Directory -Force $ocean | Out-Null
Copy-Item .\living-ocean\* $ocean -Force
if (-not (Test-Path "$ocean\local.js")) { Copy-Item "$ocean\local.example.js" "$ocean\local.js" }
```

Put your location, tide station and view direction in the installed `local.js`. Git ignores that
file, and an update leaves it alone. Then pick **Living Ocean** in Wallpaper Engine, once for each monitor.

## Settings

| Setting | Choices |
|---|---|
| **This monitor shows** | Automatic, the middle, the left half or the right half |
| **Weather** | Live, or always clear, a few clouds, overcast, fog, rain or storm |
| **Time-lapse** | The next 24 hours in 3 minutes, over and over |
| **Frames per second** | 15, 30 or 60, for the sea. Pelicans always move at the full rate Wallpaper Engine allows |
| **Sharpness** | Lower uses less power |
| **Pelicans** | On or off |

## Good to know

- **Load:** about 5 W for each 2560x1440 monitor on an RTX 3070 Ti at 30 frames per second.
- **Automatic** expects the main monitor on the left. Otherwise, choose the halves yourself.
- **Tides:** pick a NOAA station of type "R". Without a station, the tide is made up.
- **Land on the horizon:** `island` in `local.js` is a list of compass directions and heights in degrees.
- **Privacy:** the coordinates in `local.js` go to Open-Meteo, and the station number to NOAA. One
  decimal is close enough.
- **No connection:** it keeps the last weather it received. After six hours, a restart begins with
  made-up weather until new data arrives.
- **One monitor stays empty:** Wallpaper Engine may have saved both in the same slot. Quit it, and in its
  `config.json`, under `monitormap`, give each connected monitor its own `location` (0 and 1).
- **Try a moment:** open `index.html` in a browser and add, for example,
  `?time=2026-12-27T12:34Z&weather=fair&side=left` for the sunrise in the picture above.

The star positions come from [d3-celestial](https://github.com/ofrohn/d3-celestial), under the license in
[`stars.LICENSE.txt`](stars.LICENSE.txt). The pelican was made with Google Gemini.

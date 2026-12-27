#!/usr/bin/env python3
"""
new-on-plex.py - announce new movies and episodes in a Discord channel

Run by Tautulli's Script agent on "Recently Added". Builds a Discord card (Components V2)
from the item's own Plex artwork:

  movie            wide backdrop, details, buttons: Watch on Plex, Trailer, IMDb
  season / show    wide backdrop, which episodes arrived, buttons
  single episode   small card with the show's poster, so weekly episodes stay quiet

Standard library only, so it runs in the stock Tautulli container.

Tautulli setup (Settings > Notification Agents > Script):
  Script folder   /config/scripts
  Trigger         Recently Added
  Arguments       --rating-key {rating_key}

Tautulli passes TAUTULLI_URL and TAUTULLI_APIKEY by itself. The rest goes in
new-on-plex.conf next to this file (chmod 600, never in Git), or in the environment:
  DISCORD_WEBHOOK=https://discord.com/api/webhooks/...
  SEERR_URL=http://host:5055       optional: only used to find the trailer
  SEERR_API_KEY=...
  REPORT_BUTTON=true               optional: "Report a problem", see media-requests/problems.py.
                                   Only works on a webhook that bot made, Discord drops the button otherwise

  new-on-plex.py --rating-key 123 --print     show the card, post nothing
"""

import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

CYAN, VIOLET = 0x22A7B8, 0x8F6BFF
SUMMARY_MAX = 240
NEW_WITHIN_H = 24          # episodes added this recently count as part of the announcement
USER_AGENT = "DiscordBot (https://github.com, 1.0)"  # Discord blocks urllib's default


# ----------------------------- helpers ---------------------------------------
def load_conf():
    conf = {}
    path = Path(os.environ.get("NEW_ON_PLEX_CONF") or Path(sys.argv[0]).resolve().with_suffix(".conf"))
    if path.is_file():
        for line in path.read_text(encoding="utf-8").splitlines():
            key, sep, value = line.strip().partition("=")
            if sep and not key.startswith("#"):
                conf[key.strip()] = value.strip().strip("\"'")
    names = ("DISCORD_WEBHOOK", "SEERR_URL", "SEERR_API_KEY", "TAUTULLI_URL", "TAUTULLI_APIKEY", "REPORT_BUTTON")
    return {k: os.environ.get(k) or conf.get(k, "") for k in names}


def get(url, headers=None, timeout=15):
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers or {}), timeout=timeout) as r:
        return r.read()


def as_int(v):
    try:
        return int(float(v))
    except (TypeError, ValueError):
        return 0


def md(text):
    """Escape Discord markdown, so a title like *batteries not included shows as written."""
    return re.sub(r"([\\*_~`|>#\[\]])", r"\\\1", str(text or ""))


def plural(n, word):
    return f"{n} {word}{'' if n == 1 else 's'}"


def dots(*parts):
    return " · ".join(p for p in parts if p)


def runtime(ms):
    minutes = round(as_int(ms) / 60000)
    h, m = divmod(minutes, 60)
    return "" if not minutes else f"{m} min" if not h else f"{h} h {m} min" if m else f"{h} h"


def shorten(text):
    """Whole sentences up to SUMMARY_MAX, or a clean cut at a word."""
    text = " ".join((text or "").split())
    if len(text) <= SUMMARY_MAX:
        return text
    # A full stop after Dr., Mr., an initial (J.) or U.S. doesn't end a sentence
    ends = [m.end(2) for m in re.finditer(r"(\S*)([.!?])\s", text[:SUMMARY_MAX + 1])
            if not re.search(r"^\W*(Dr|Mr|Mrs|Ms|St|Jr|Sr|Lt|Sgt|Capt|Col|Gen|vs|No|[A-Z]|([A-Z]\.)+[A-Z])$", m.group(1))]
    if ends and ends[-1] >= 80:
        return text[:ends[-1]]
    return text[:SUMMARY_MAX].rsplit(" ", 1)[0].rstrip(",;:-") + "…"


def ranges(nums):
    """[1,2,3,5] -> 1–3, 5"""
    out = []
    for n in sorted(set(nums)):
        if out and out[-1][1] + 1 == n:
            out[-1][1] = n
        else:
            out.append([n, n])
    return ", ".join(str(a) if a == b else f"{a}–{b}" for a, b in out)


# ----------------------------- data ------------------------------------------
class Tautulli:
    def __init__(self, url, key):
        self.base = f"{url.rstrip('/')}/api/v2?"
        self.key = key

    def _url(self, cmd, **params):
        return self.base + urllib.parse.urlencode({"apikey": self.key, "cmd": cmd, **params})

    def call(self, cmd, **params):
        return json.loads(get(self._url(cmd, **params)))["response"].get("data") or {}

    def image(self, path, width, height):
        """Artwork as Plex shows it, resized. None if there isn't any."""
        if not path:
            return None
        try:
            data = get(self._url("pms_image_proxy", img=path, width=width, height=height, img_format="jpg"), timeout=25)
        except (OSError, ValueError):
            return None
        return data if data[:3] == b"\xff\xd8\xff" else None


def guid(guids, kind):
    return next((g.split("://", 1)[1] for g in guids or [] if g.startswith(kind + "://")), "")


def plex_link(t, rating_key):
    """Plex's own web app, so the link needs no public address for this server. Tautulli's
    {plex_url} depends on its Plex Web URL setting, which goes stale unnoticed."""
    server = t.call("get_server_identity").get("machine_identifier")
    return f"https://app.plex.tv/desktop#!/server/{server}/details?key=%2Flibrary%2Fmetadata%2F{rating_key}" if server else ""


def trailer(conf, kind, tmdb):
    if not (conf["SEERR_URL"] and conf["SEERR_API_KEY"] and tmdb):
        return ""
    try:
        info = json.loads(get(f"{conf['SEERR_URL'].rstrip('/')}/api/v1/{kind}/{tmdb}", {"X-Api-Key": conf["SEERR_API_KEY"]}))
    except (OSError, ValueError):
        return ""
    url = next((v.get("url") for v in info.get("relatedVideos") or [] if v.get("type") == "Trailer"), "")
    return url if str(url).startswith("https://") else ""


def rating(meta):
    value, source = meta.get("audience_rating"), meta.get("audience_rating_image") or ""
    try:
        value = float(value)
    except (TypeError, ValueError):
        return ""
    if not value:
        return ""
    if source.startswith("rottentomatoes"):
        return f"{value * 10:.0f}% audience score"
    name = "IMDb" if source.startswith("imdb") else "TMDB" if source.startswith("themoviedb") else ""
    return f"{value:.1f} on {name}" if name else f"{value:.1f} out of 10"


def quality(meta):
    media = (meta.get("media_info") or [{}])[0]
    streams = ((media.get("parts") or [{}])[0]).get("streams") or []
    hdr = next((s.get("video_dynamic_range") for s in streams if str(s.get("type")) == "1"), "") or ""
    res = str(media.get("video_full_resolution") or "")
    res = "4K" if res.lower().startswith("4k") else res
    sound = {1: "Mono", 2: "Stereo", 6: "5.1 surround", 8: "7.1 surround"}.get(as_int(media.get("audio_channels")), "")
    return dots(" ".join(p for p in (res, "" if hdr in ("", "SDR") else hdr) if p), sound)


# ----------------------------- card ------------------------------------------
def text(content):
    return {"type": 10, "content": content}


def buttons(*pairs, report=""):
    row = [{"type": 2, "style": 5, "label": label, "url": url} for label, url in pairs
           if str(url).startswith("https://") and len(url) <= 512]
    if report:
        row.append({"type": 2, "style": 2, "label": "Report a problem", "custom_id": report})
    return [{"type": 1, "components": row}] if row else []


def container(colour, *parts):
    return {"type": 17, "accent_color": colour, "components": [p for p in parts if p]}


def build(t, conf, meta):
    """-> (container, {filename: bytes})"""
    kind, plex_url = meta["media_type"], plex_link(t, meta["rating_key"])

    def report(tmdb_kind, tmdb, *place):
        return ":".join(["problem:ask", tmdb_kind, tmdb, *map(str, place)]) if tmdb and str(conf.get("REPORT_BUTTON")).lower() == "true" else ""

    if kind == "episode":
        files = {}
        poster = t.image(meta.get("grandparent_thumb") or meta.get("parent_thumb"), 300, 450)
        show, name = md(meta["grandparent_title"]), md(meta["title"])
        number = f"Season {meta['parent_media_index']}, Episode {meta['media_index']}"
        generic = re.fullmatch(r"(Episode|TBA)\s*\d*", meta["title"] or "")
        body = text(f"-# NEW EPISODE\n### {show}\n{number}" + ("" if generic else f"\n**{name}**")
                    + (f"\n-# {q}" if (q := dots(runtime(meta.get("duration")), quality(meta))) else ""))
        if poster:
            files["poster.jpg"] = poster
            body = {"type": 9, "components": [body],
                    "accessory": {"type": 11, "media": {"url": "attachment://poster.jpg"}, "description": f"{meta['grandparent_title']} poster"[:1024]}}
        about = report("tv", guid(meta.get("grandparent_guids"), "tmdb"), as_int(meta["parent_media_index"]), as_int(meta["media_index"]))
        return container(VIOLET, body, *buttons(("Watch on Plex", plex_url), report=about)), files

    details, season = "", [as_int(meta["media_index"])] if kind == "season" else []
    if kind == "movie":
        colour, label, title = CYAN, "NEW MOVIE", meta["title"]
        line = dots(str(meta.get("year") or ""), runtime(meta.get("duration")), md(meta.get("content_rating")),
                    md(", ".join((meta.get("genres") or [])[:3])))
        details, summary, guids, tmdb_kind = quality(meta), meta.get("summary"), meta.get("guids"), "movie"
    else:
        colour, tmdb_kind = VIOLET, "tv"
        show = meta if kind == "show" else t.call("get_metadata", rating_key=meta["parent_rating_key"]) or meta
        title, summary, guids = show["title"], meta.get("summary") or show.get("summary"), show.get("guids")
        if kind == "show":
            label = "NEW SHOW"
            line = plural(as_int(meta.get("children_count")), "season")
        else:
            episodes = t.call("get_children_metadata", rating_key=meta["rating_key"], media_type="season").get("children_list") or []
            newest = max((as_int(e.get("added_at")) for e in episodes), default=0)
            new = [e for e in episodes if as_int(e.get("added_at")) > newest - NEW_WITHIN_H * 3600]
            partial = 0 < len(new) < len(episodes)
            label = "NEW SEASON" if not partial else "NEW EPISODE" if len(new) == 1 else "NEW EPISODES"
            nums = [as_int(e.get("media_index")) for e in new]
            line = f"Season {meta['media_index']}" + (
                f", {'Episode' if len(nums) == 1 else 'Episodes'} {ranges(nums)}" if partial
                else f" · {plural(len(episodes), 'episode')}" if episodes else "")
        line = dots(line, md(show.get("content_rating")), md(", ".join((show.get("genres") or [])[:3])))
        meta = {**show, "art": meta.get("art") or show.get("art")}

    files = {}
    art = t.image(meta.get("art"), 1280, 720)
    gallery = None
    if art:
        files["art.jpg"] = art
        gallery = {"type": 12, "items": [{"media": {"url": "attachment://art.jpg"}, "description": f"Artwork from {title}"[:1024]}]}
    imdb = guid(guids, "imdb")
    facts = dots(rating(meta), details)
    return container(
        colour,
        text(f"-# {label}\n## {md(title)}\n{line}"),
        gallery,
        text(md(shorten(summary))) if summary else None,
        text(f"-# {facts}") if facts else None,
        *buttons(("Watch on Plex", plex_url), ("Trailer", trailer(conf, tmdb_kind, guid(guids, "tmdb"))),
                 ("IMDb", f"https://www.imdb.com/title/{imdb}/" if imdb else ""), report=report(tmdb_kind, guid(guids, "tmdb"), *season)),
    ), files


# ----------------------------- post ------------------------------------------
def post(webhook, card, files):
    payload = {"flags": 1 << 15, "allowed_mentions": {"parse": []}, "components": [card],
               "attachments": [{"id": i, "filename": n} for i, n in enumerate(files)]}
    boundary = uuid.uuid4().hex
    chunks = [f'--{boundary}\r\nContent-Disposition: form-data; name="payload_json"\r\n'
              f"Content-Type: application/json\r\n\r\n{json.dumps(payload)}\r\n".encode()]
    for i, (name, data) in enumerate(files.items()):
        chunks += [f'--{boundary}\r\nContent-Disposition: form-data; name="files[{i}]"; filename="{name}"\r\n'
                   f"Content-Type: image/jpeg\r\n\r\n".encode(), data, b"\r\n"]
    chunks.append(f"--{boundary}--\r\n".encode())
    req = urllib.request.Request(webhook + "?wait=true&with_components=true", data=b"".join(chunks), headers={
        "Content-Type": f"multipart/form-data; boundary={boundary}", "User-Agent": USER_AGENT})
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return json.load(r)["id"]
        except urllib.error.HTTPError as e:
            # Only errors where Discord surely didn't take the message: a retry after a
            # timeout could announce the same thing twice.
            if attempt == 2 or e.code not in (429, 502, 503):
                raise SystemExit(f"Discord refused the card: HTTP {e.code} {e.read()[:300].decode(errors='replace')}") from None
            time.sleep(min(float(e.headers.get("Retry-After") or 2), 8))


def main():
    ap = argparse.ArgumentParser(description="Announce a Plex item in Discord")
    ap.add_argument("--rating-key", required=True)
    ap.add_argument("--print", action="store_true", dest="show")
    a = ap.parse_args()
    conf = load_conf()
    missing = [k for k in ("TAUTULLI_URL", "TAUTULLI_APIKEY") if not conf[k]]
    if not a.show and not conf["DISCORD_WEBHOOK"]:
        missing.append("DISCORD_WEBHOOK")
    if missing:
        raise SystemExit(f"not set: {', '.join(missing)}")

    t = Tautulli(conf["TAUTULLI_URL"], conf["TAUTULLI_APIKEY"])
    meta = t.call("get_metadata", rating_key=a.rating_key)
    if meta.get("media_type") not in ("movie", "show", "season", "episode"):
        raise SystemExit(f"nothing to announce for rating key {a.rating_key}")
    card, files = build(t, conf, meta)
    if a.show:
        print(json.dumps(card, indent=1, ensure_ascii=False))
        print({n: f"{len(d) // 1024} KB" for n, d in files.items()})
        return
    print(f"posted {meta['media_type']} {a.rating_key} as message {post(conf['DISCORD_WEBHOOK'], card, files)}")


if __name__ == "__main__":
    main()

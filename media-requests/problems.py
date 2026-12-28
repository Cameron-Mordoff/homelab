"""
"Report a problem" - say what's wrong with a movie or episode, straight from Discord

  /problem title:<search>     or the "Report a problem" button on a card

A form asks what's wrong. The report is kept in Seerr as an issue, and PROBLEMS_CHANNEL_ID gets
a card with what is needed to judge it: the sound tracks and subtitles in the file, what the
person played it on, and whether others watched it to the end (from Tautulli).

On that card, "Fixed" closes the report and tells the person, "Reply" sends them a message.
They can answer both, and closing the issue on Seerr's own page tells them too.

Anyone in the server can report. Someone without a linked Seerr account is filed under the
owner's, with their Discord name and id at the end of the text.

Nothing is stored here either: Seerr has the reports, and a card's number is in the card.
"""

import asyncio
import logging
import os
import re
from datetime import date, datetime, timedelta, timezone

import aiohttp
import discord
from discord import app_commands, ui
from discord.ext import tasks

import bot
from bot import AMBER, AVAILABLE, GREEN, IMAGES, PARTIAL, PROCESSING, VIOLET, SeerrError, link_buttons, md, message, named, render_problem, shortened

# ----------------------------- CONFIG ---------------------------------------
TAUTULLI_URL = os.environ.get("TAUTULLI_URL", "").rstrip("/")   # optional, for the facts on the card
TAUTULLI_API_KEY = os.environ.get("TAUTULLI_API_KEY", "")
LANGUAGE, LANGUAGE_CODE = "English", "eng"                      # what people here expect to hear and read
# -----------------------------------------------------------------------------

log = logging.getLogger("problems")
CARD_ID = 2_000_000         # + the issue number = the id of the card's outer box
OPEN, RESOLVED = 1, 2       # Seerr's issue states
VIDEO, AUDIO, SUBTITLES, OTHER = 1, 2, 3, 4                     # and its kinds of issue

KINDS = {                   # what the form offers: name, explanation, Seerr's kind
    "language": ("Wrong language", "The sound is in another language", AUDIO),
    "sound": ("Bad sound", "No sound, too quiet or out of sync", AUDIO),
    "subtitles": ("Subtitles", "Missing, wrong or out of sync", SUBTITLES),
    "picture": ("Bad picture", "Blurry, too dark or full of glitches", VIDEO),
    "stops": ("It stops or won’t start", "It keeps loading, freezes or gives an error", VIDEO),
    "wrong": ("Wrong movie or episode", "Something else plays than the title says", OTHER),
    "other": ("Something else", "Please describe it below", OTHER)}
THERE = (PROCESSING, PARTIAL, AVAILABLE)                        # Seerr needs a few minutes to notice that something new is on Plex
SEERRS_WORDS = {VIDEO: "Video", AUDIO: "Sound", SUBTITLES: "Subtitles", OTHER: "Something else"}   # reports made on Seerr's page


# ----------------------------- Tautulli ---------------------------------------
async def tautulli(cmd, **params):
    """Answers with {} or [] when Tautulli isn't there: a report must never fail on it."""
    if not (TAUTULLI_URL and TAUTULLI_API_KEY):
        return {}
    if bot.seerr.http is None:
        bot.seerr.http = aiohttp.ClientSession()
    query = {"apikey": TAUTULLI_API_KEY, "cmd": cmd, **{k: str(v) for k, v in params.items()}}
    try:
        async with bot.seerr.http.get(f"{TAUTULLI_URL}/api/v2", params=query, timeout=aiohttp.ClientTimeout(total=5)) as r:
            return (await r.json(content_type=None))["response"].get("data") or {}
    except (aiohttp.ClientError, asyncio.TimeoutError, ValueError, KeyError, AttributeError) as err:
        log.warning("Tautulli didn't answer %s: %s", cmd, type(err).__name__)       # the address holds the key: don't log it
        return {}


async def rows(**params):
    return (await tautulli("get_history", **params) or {}).get("data") or []


async def children(rating_key):
    return {number(c.get("media_index")): c for c in (await tautulli("get_children_metadata", rating_key=rating_key) or {}).get("children_list") or []}


def number(value):
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return 0


async def plex_item(media, season, episode):
    """What Plex has: the movie, the episode or the season. {} if that can't be told."""
    key = media.get("ratingKey")
    if key and season:
        key = (await children(key)).get(season, {}).get("rating_key")
        if key and episode:
            episodes = await children(key)
            if episodes and episode not in episodes:
                return {"missing": True}
            key = episodes.get(episode, {}).get("rating_key")
    return (await tautulli("get_metadata", rating_key=key) if key else {}) or {}


def in_file(item):
    """The parts of a file that matter here."""
    info = (item.get("media_info") or [{}])[0]
    part = (info.get("parts") or [{}])[0]
    streams = part.get("streams") or []
    of = lambda kind: [s for s in streams if str(s.get("type")) == kind]
    return {"info": info, "name": (part.get("file") or "").replace("\\", "/").rsplit("/", 1)[-1], "size": number(part.get("file_size")),
            "hdr": next((s.get("video_dynamic_range") for s in of("1") if s.get("video_dynamic_range") not in (None, "", "SDR")), ""),
            "sound": of("2"), "subtitles": of("3")}


def listed(names, most=3):
    names = list(dict.fromkeys(names))
    return ", ".join(names[:most]) + (f" and {len(names) - most} more" if len(names) > most else "")


def file_in_words(file):
    info = file["info"]
    if not info:
        return ""
    size = str(info.get("video_full_resolution") or info.get("video_resolution") or "")
    codec = {"h264": "H.264", "hevc": "HEVC", "av1": "AV1"}.get(info.get("video_codec"), (info.get("video_codec") or "").upper())
    speakers = {1: "mono", 2: "stereo", 6: "5.1", 8: "7.1"}
    sound = listed(" ".join(filter(None, (s.get("audio_language") or "unknown language", speakers.get(number(s.get("audio_channels")), "")))) for s in file["sound"])
    texts = sorted(file["subtitles"], key=lambda s: s.get("subtitle_language_code") != LANGUAGE_CODE)
    subtitles = listed((s.get("subtitle_language") or "unknown language" for s in texts), 3 if len(texts) < 5 else 1)
    first = " ".join(filter(None, ("4K" if size.lower().startswith("4k") else size, file["hdr"], codec)))
    if file["size"]:
        first += f", {file['size'] / 1024 ** 3:.1f} GB"
    return f"**File**  {md(first)}\n**Sound**  {md(sound) or 'none'}\n**Subtitles**  {md(subtitles) or 'none'}"


def has(file, sort, field):
    """Is there a track in our language? None = can't tell."""
    codes = [s.get(field) for s in file[sort]]
    return True if LANGUAGE_CODE in codes else None if not file["info"] or not all(codes) else False


def only_ours(file):
    return {s.get("audio_language_code") for s in file["sound"]} == {LANGUAGE_CODE}


def finding(what, file):
    """What the file itself says about the complaint, for the owner."""
    heard, read = has(file, "sound", "audio_language_code"), has(file, "subtitles", "subtitle_language_code")
    if what == "language" and heard is not None:
        return (f"There is no {LANGUAGE} sound in this file." if not heard else f"The file says it only has {LANGUAGE} sound. Listen to it, the label may be wrong." if only_ours(file)
                else f"There is {LANGUAGE} sound, so it’s probably a setting on their side.")
    if what == "sound" and file["info"] and not file["sound"]:
        return "This file has no sound at all."
    if what == "subtitles" and read is not None:
        return f"There are {LANGUAGE} subtitles in it, so check whether they fit." if read else f"There are no {LANGUAGE} subtitles in this file."
    return ""


def tip(what, file):
    """Something the person can try right away."""
    if what == "language" and has(file, "sound", "audio_language_code") and not only_ours(file):
        return f"This one has {LANGUAGE} sound too. While it plays, open the playback settings, choose Audio and pick {LANGUAGE}."
    if what == "subtitles" and has(file, "subtitles", "subtitle_language_code"):
        return f"There are {LANGUAGE} subtitles. While it plays, open the playback settings, choose Subtitles and pick {LANGUAGE}."
    if what == "stops":
        return "Close Plex completely and open it again. If it keeps stopping, pick a lower quality in the playback settings."
    return ""


async def played(item, plex_user, until):
    """How the person last played it before the report, and how far others got."""
    if not item.get("rating_key") or item.get("media_type") not in ("movie", "episode"):
        return []
    past = [r for r in await rows(rating_key=item["rating_key"], length=100) if number(r.get("date")) <= until]
    lines, own = [], next((r for r in past if plex_user and number(r.get("user_id")) == plex_user), None)
    if own:
        how = "direct play"
        if own.get("transcode_decision") == "transcode":
            stream = await tautulli("get_stream_data", row_id=own["row_id"]) if own.get("row_id") else {}
            size, rate = stream.get("stream_video_full_resolution"), number(stream.get("stream_bitrate"))
            how = ("transcoded" + (f" to {size}" if size else "") + (f" at {rate / 1000:.1f} Mbps" if rate else "")
                   if stream.get("stream_video_decision", "transcode") == "transcode" else "only the sound transcoded")
        on = ", ".join(md(own[k]) for k in ("player", "product") if own.get(k))
        lines.append(f"**Played**  <t:{number(own['date'])}:f> on {on or '?'}, {how}, up to {number(own.get('percent_complete'))}%")
    finished = {r.get("user_id") for r in past if number(r.get("percent_complete")) >= 85 and number(r.get("user_id")) != plex_user}
    if finished:
        lines.append(f"**Others**  {len(finished)} {'person' if len(finished) == 1 else 'people'} watched it to the end")
    return lines


# ----------------------------- a report ---------------------------------------
FROM = re.compile(r"\n*\(From ([^\n]*) in Discord, (\d+)\)$")          # only ever the last line


def signed(text, user):
    return f"{text}\n\n(From {user.display_name} in Discord, {user.id})"


def unsigned(comment):
    """(text, name, Discord id or 0) of a comment in Seerr."""
    text, person = comment.get("message") or "", (comment.get("user") or {}).get("displayName") or "?"
    found = FROM.search(text)
    return (text[:found.start()].strip(), found[1], int(found[2])) if found else (text.strip(), person, 0)


def split(text, sort):
    """(kind, its name, what they wrote). The bot puts the name of the kind on the first line."""
    first, _, rest = text.partition("\n")
    what = next((k for k, (name, *_) in KINDS.items() if name == first.strip()), "")
    return (what, KINDS[what][0], rest.strip()) if what else ("", SEERRS_WORDS.get(sort, "Something else"), text)


def where(season, episode, name=""):
    """Season 2, Episode 5 · its name"""
    if not season:
        return ""
    name = "" if re.fullmatch(r"(Episode|TBA)\s*\d*", name) else name
    return f"Season {season}" + (f", Episode {episode}" + (f" · {name}" if name else "") if episode else "")


def quoted(text, room=600):
    text = text if len(text) <= room else text[:room].rsplit(" ", 1)[0] + "…"
    return "\n".join(f"> {md(line)}" for line in text.splitlines() if line.strip())


def button(label, custom_id, style=discord.ButtonStyle.secondary):
    return ui.Button(label=label, custom_id=custom_id, style=style)


def boxed(color, *parts, number=0):
    view = ui.LayoutView(timeout=None)
    view.add_item(ui.Container(*(ui.TextDisplay(p) if isinstance(p, str) else p for p in parts if p), accent_color=color, **({"id": CARD_ID + number} if number else {})))
    return view


def with_poster(text, x):
    return ui.Section(ui.TextDisplay(text), accessory=ui.Thumbnail(f"{IMAGES}/w342{x['posterPath']}", description=f"Poster for {named(x)}"[:256])) if x.get("posterPath") else text


def render_report(issue, x, person, item, lines, talk):
    """The owner's card. person = a mention or a name, talk = [(name, text)] after the report itself."""
    media = x.get("mediaInfo") or {}
    what, name, details = split(unsigned(issue["comments"][0])[0] if issue.get("comments") else "", issue["issueType"])
    place = where(issue["problemSeason"], issue["problemEpisode"], item.get("title", "") if item.get("media_type") == "episode" else "")
    fixed = issue["status"] == RESOLVED
    head = "\n".join(filter(None, (f"-# {'FIXED' if fixed else 'PROBLEM'} · reported by {person}", f"### {md(named(x))}", md(place), f"**{md(name)}**")))
    if fixed:
        return boxed(GREEN, with_poster(head, x), number=issue["id"])
    file = in_file(item)
    facts = [f"**Look here**  {text}" if (text := finding(what, file)) else "", file_in_words(file), *lines]
    if item.get("missing"):
        facts.append("**Look here**  Plex doesn’t have this episode.")
    if file["name"]:
        facts.append(f"-# {md(shortened(file['name'], 200))}")
    facts = "\n".join(filter(None, facts))
    said = "\n".join(f"**{md(who)}**  {md(shortened(text, 250))}" for who, text in talk[-4:])
    buttons = [button("Fixed", f"problem:fixed:{issue['id']}", discord.ButtonStyle.success), button("Reply", f"problem:reply:{issue['id']}")]
    links = [("Open in Radarr" if issue["media"]["mediaType"] == "movie" else "Open in Sonarr", media.get("serviceUrl")), ("Watch on Plex", media.get("mediaUrl"))]
    return boxed(AMBER, with_poster(head, x), quoted(details), ui.Separator() if facts else "", facts, ui.Separator() if said else "", said,
                 ui.ActionRow(*buttons, *link_buttons(link for link in links if link[1])), number=issue["id"])


def render_thanks(x, place, name, advice):
    text = f"-# REPORTED\n### {md(named(x))}\n" + " · ".join(filter(None, (md(place), md(name))))
    return message(GREEN, with_poster(text, x), f"{md(bot.ADMIN_NAME)} has been told. You’ll get a message here in Discord when it’s fixed.",
                   *([ui.Separator(), f"**Worth a try meanwhile**\n{advice}"] if advice else []))


def not_there(x):
    return render_problem(f"{md(named(x))} isn’t on Plex yet", "Was it added just now? Then try again in 10 minutes. Otherwise you can ask for it with `/request`.")


def render_to_reporter(issue, x, text=""):
    """The private message to whoever reported it: text = an answer, empty = it's fixed."""
    url = (x.get("mediaInfo") or {}).get("mediaUrl")
    place, name = where(issue["problemSeason"], issue["problemEpisode"]), split(unsigned(issue["comments"][0])[0] if issue.get("comments") else "", issue["issueType"])[1]
    head = f"-# {'ABOUT YOUR REPORT' if text else 'FIXED'}\n### {md(named(x))}\n" + " · ".join(filter(None, (md(place), md(name))))
    then = f"**{md(bot.ADMIN_NAME)}**  {md(text)}" if text else "The problem you reported is fixed. Thanks for saying something!"
    buttons = [button("Answer" if text else "Still not right", f"problem:answer:{issue['id']}")]
    if url and not text:
        buttons = link_buttons([("Watch on Plex", url)]) + buttons
    return boxed(VIOLET if text else GREEN, with_poster(head, x), then, ui.ActionRow(*buttons))


# ----------------------------- the forms ----------------------------------------
def form(title, custom_id, *labels):
    modal = ui.Modal(title=title if len(title) <= 45 else title[:44] + "…", custom_id=custom_id)
    for item in labels:
        modal.add_item(item)
    modal.stop()            # nothing to wait for: on_interaction gets the answers, also after a restart
    return modal


def seasons_on_plex(x):
    media = x.get("mediaInfo") or {}
    there = [s["seasonNumber"] for s in media.get("seasons") or [] if s.get("status") in (PARTIAL, AVAILABLE)]
    return sorted(n for n in there if n) or [s["seasonNumber"] for s in x.get("seasons") or [] if s["seasonNumber"]]


def report_form(kind, x, season=0, episode=0):
    custom_id, labels = f"problem:tell:{kind}:{x['id']}", []
    labels.append(ui.Label(text="What’s wrong?", component=ui.RadioGroup(custom_id="what", options=[
        discord.RadioGroupOption(label=name, value=k, description=about) for k, (name, about, _) in KINDS.items()])))
    if kind == "tv":
        seasons = sorted({*seasons_on_plex(x), *([season] if season else [])})[-25:]
        if len(seasons) == 1:
            custom_id += f":{seasons[0]}"
        elif seasons:
            chosen = season or seasons[-1]
            labels.append(ui.Label(text="Which season?", component=ui.Select(custom_id="season", options=[
                discord.SelectOption(label=f"Season {n}", value=str(n), default=n == chosen) for n in seasons])))
        labels.append(ui.Label(text="Which episode?", description="Leave empty if it’s the whole season.", component=ui.TextInput(
            custom_id="episode", required=False, max_length=20, placeholder="For example 5", default=str(episode) if episode else None)))
    labels.append(ui.Label(text="Anything else?", description="What you see or hear, and when it happens.", component=ui.TextInput(
        custom_id="details", style=discord.TextStyle.paragraph, required=False, max_length=500, placeholder="For example: it starts in French after 10 minutes")))
    return form(named(x), custom_id, *labels)


def message_form(title, custom_id, label, required=True):
    return form(title, custom_id, ui.Label(text=label, component=ui.TextInput(custom_id="text", style=discord.TextStyle.paragraph, required=required, max_length=500)))


def answers(data):
    """{"what": "language", "episode": "5", ...} from a form that was sent."""
    found = {}
    for row in data.get("components") or []:
        for c in [row.get("component") or {}, *(row.get("components") or [])]:
            if c.get("custom_id"):
                found[c["custom_id"]] = (c.get("value") or next(iter(c.get("values") or []), "") or "").strip()
    return found


def which_episode(text, season):
    """People write 5, E5, S2E5 or "episode 5"."""
    if both := re.search(r"(?i)s(?:eason)?\s*(\d+)\D+(\d+)", text) or re.fullmatch(r"\s*(\d+)\s*x\s*(\d+)\s*", text):
        return int(both[1]), int(both[2])
    one = re.search(r"\d+", text)
    return season, int(one[0]) if one else 0


# ----------------------------- what someone watched --------------------------------
def when(epoch):
    then, today = datetime.fromtimestamp(epoch).date(), date.today()
    return "today" if then == today else "yesterday" if then == today - timedelta(days=1) else f"{then:%B} {then.day}"


async def watched(discord_id, most=10):
    """[(value, title, details)] of what this person played last, newest first."""
    account = await account_of(discord_id)
    plex_user = (await bot.seerr.call("GET", f"user/{account}", timeout=2)).get("plexId") if account else None
    if not plex_user:
        return []
    found = {}
    for r in await rows(user_id=plex_user, length=60):
        if r.get("media_type") not in ("movie", "episode") or not str(r.get("guid")).startswith("plex://"):     # home videos aren't in Seerr
            continue
        title, details = r.get("title") or "?", when(number(r.get("date")))
        if r["media_type"] == "episode":
            title, details = f"{r.get('grandparent_title')} · S{number(r.get('parent_media_index'))} E{number(r.get('media_index'))}", f"{title} · {details}"
        elif r.get("year"):
            title += f" ({r['year']})"
        found.setdefault(f"plex:{r['rating_key']}", (title[:100], details[:100]))
    return [(value, *text) for value, text in list(found.items())[:most]]


async def account_of(discord_id):
    return await bot.seerr.person(discord_id) or (bot.OWNER_SEERR_ID if discord_id == bot.OWNER_ID else None)


async def resolve(value):
    """(kind, tmdb, season, episode) for movie:603, tv:95396:2:5 or plex:<key>, or None."""
    if found := re.fullmatch(r"(movie|tv):(\d{1,10})(?::(\d+))?(?::(\d+))?", value):
        return found[1], int(found[2]), number(found[3]), number(found[4])
    if not (found := re.fullmatch(r"plex:(\d+)", value)):
        return None
    item = await tautulli("get_metadata", rating_key=found[1]) or {}
    episode = item.get("media_type") == "episode"
    tmdb = next((g.split("//")[1] for g in item.get("grandparent_guids" if episode else "guids") or [] if g.startswith("tmdb://")), "")
    if not tmdb.isdigit():
        return "", 0, 0, 0
    return ("tv", int(tmdb), number(item.get("parent_media_index")), number(item.get("media_index"))) if episode else ("movie", int(tmdb), 0, 0)


# ----------------------------- the cards in the channel ------------------------------
class Problems:
    """One card per report, edited when something changes. The person hears about it when it's closed."""
    def __init__(self):
        self.cards = {}                     # number: (message, is it open, what it says)
        self.seen = {}                      # number: how the report was the last time
        self.reached = {}                   # number: did the person get the message that it's fixed
        self.read, self.failures, self.lock = False, 0, asyncio.Lock()

    async def update(self, channel):
        async with self.lock:
            if not self.read:
                for n, m in (await bot.own_cards(channel, CARD_ID)).items():
                    box = m.components[0].to_dict()
                    self.cards[n] = (m, "problem:fixed:" in str(box), bot.words(box))
                self.read = True
            found = await bot.seerr.call("GET", "issue?take=100&sort=modified&filter=all")
            now, trouble = datetime.now(timezone.utc), None
            for issue in reversed(found["results"]):
                n = issue["id"]
                looks = (issue["status"], len(issue.get("comments") or []), now.hour if issue["status"] == OPEN else 0)     # the file may be replaced: look again every hour
                if self.seen.get(n) == looks:
                    continue
                fresh = (now - datetime.fromisoformat(issue["createdAt"])).total_seconds() < bot.CARD_DAYS * 86400
                try:
                    if n in self.cards or (fresh and n not in self.seen):
                        await self.one(channel, n)
                    self.seen[n] = looks
                except (discord.HTTPException, SeerrError, aiohttp.ClientError, asyncio.TimeoutError) as err:
                    trouble = err           # the others still get their turn, this one again in a minute
            if found["pageInfo"]["results"] <= 100:
                for n in set(self.cards) - {i["id"] for i in found["results"]}:       # deleted in Seerr
                    gone = self.cards.pop(n)[0]
                    try:
                        await gone.delete()
                    except discord.NotFound:
                        pass
            if trouble:
                raise trouble

    async def one(self, channel, n):
        old, was_open, said = self.cards.get(n, (None, True, None))
        issue, x, person, discord_id, plex_user = await load(n)
        is_open, item, lines = issue["status"] == OPEN, {}, []
        if is_open:
            item = await plex_item(x.get("mediaInfo") or {}, issue["problemSeason"], issue["problemEpisode"])
            lines = await played(item, plex_user, datetime.fromisoformat(issue["createdAt"]).timestamp())
        talk = [unsigned(c)[1::-1] for c in issue["comments"][1:]]
        view = render_report(issue, x, person, item, lines, talk)
        now = bot.words(view.to_components()[0])
        if now == said:
            return
        try:
            card = await (old.edit(view=view) if old else channel.send(view=view))
            self.cards[n] = (card, is_open, now)
        except discord.NotFound:
            if not old:
                raise
            del self.cards[n]               # the owner deleted the card: leave it at that
        log.info("problem %s: %s", n, "open" if is_open else "fixed")
        if was_open and not is_open:
            self.reached[n] = await tell(discord_id, render_to_reporter(issue, x))

    async def answer(self, n, name, text, title):
        """A new message under the card, because an edit doesn't notify."""
        card = self.cards.get(n, [None])[0]
        view = boxed(AMBER, f"-# {md(title)}\n**{md(name)}**  {md(text)}")
        channel = await problems_channel()
        await (card.reply(view=view, mention_author=False) if card else channel.send(view=view))


problems = Problems()


async def problems_channel():
    return bot.client.get_channel(bot.PROBLEMS_CHANNEL_ID) or await bot.client.fetch_channel(bot.PROBLEMS_CHANNEL_ID)


async def load(n):
    """(issue, title, who as text, Discord id or 0, Plex user id or 0)"""
    issue = await bot.seerr.call("GET", f"issue/{n}")
    issue["comments"] = sorted(issue.get("comments") or [], key=lambda c: c["id"])
    x, account = await asyncio.gather(bot.seerr.title(issue["media"]["mediaType"], issue["media"]["tmdbId"]), bot.seerr.call("GET", f"user/{issue['createdBy']['id']}"))
    name, discord_id = unsigned(issue["comments"][0])[1:] if issue["comments"] else ("", 0)
    plex_user = 0
    # Only trust the line at the end when the bot can have written it
    if not discord_id or account["id"] != bot.OWNER_SEERR_ID:
        name, plex_user = account.get("displayName") or "?", number(account.get("plexId"))
        discord_id = int(next(iter(bot.discord_ids(account.get("settings"))), 0)) or (bot.OWNER_ID if account["id"] == bot.OWNER_SEERR_ID else 0)
    return issue, x, f"<@{discord_id}>" if discord_id else md(name), discord_id, plex_user


async def tell(discord_id, view):
    """A private message. False when it can't be delivered."""
    if not discord_id:
        return False
    try:
        await (bot.client.get_user(discord_id) or await bot.client.fetch_user(discord_id)).send(view=view)
        return True
    except (discord.Forbidden, discord.NotFound) as err:
        log.warning("no private message to %s: %s", discord_id, err)
        return False


async def refresh():
    """Show it now instead of within a minute. The report is safe in Seerr, so trouble here can wait."""
    try:
        await problems.update(await problems_channel())
    except (discord.HTTPException, SeerrError, aiohttp.ClientError, asyncio.TimeoutError) as err:
        log.warning("problem cards not updated: %r", err)


# ----------------------------- buttons and forms ------------------------------------
async def private(inter):
    """Everything the bot says back is a new message only that person sees, never an edit of the card with the button."""
    await inter.response.defer(ephemeral=True, thinking=True)


async def open_form(inter, value):
    """A form must be the first answer, and within three seconds."""
    kind, tmdb, season, episode = await asyncio.wait_for(resolve(value), 1.2)
    if not kind:
        await private(inter)
        return await inter.edit_original_response(view=render_problem("That one isn’t on Plex anymore", "Use `/problem` and type the title to look for it."))
    x = await asyncio.wait_for(bot.seerr.title(kind, tmdb), 1.5)
    if (x.get("mediaInfo") or {}).get("status") not in THERE:
        await private(inter)
        return await inter.edit_original_response(view=not_there(x))
    await inter.response.send_modal(report_form(kind, x, season, episode))


async def ask_what(inter):
    """The button without a title: offers what they watched last."""
    await private(inter)
    seen = await watched(inter.user.id)
    hint = "Type `/problem` in any channel, then the title of the movie or show."
    if not seen:
        return await inter.edit_original_response(view=message(bot.CYAN, f"### What’s it about?\n{hint}"))
    menu = ui.Select(custom_id="problem:pick", placeholder="Pick what you watched", options=[discord.SelectOption(label=title, value=value, description=text) for value, title, text in seen])
    await inter.edit_original_response(view=message(bot.CYAN, "### What’s it about?\nThis is what you watched last.", ui.ActionRow(menu), f"-# Something else? {hint}"))


async def same(account, user, media_id, season, episode):
    """Did they report this already, and is it still open?"""
    found = (await bot.seerr.call("GET", "issue?take=100&sort=added&filter=open"))["results"]
    for i in found:
        if i["createdBy"]["id"] != (account or bot.OWNER_SEERR_ID):     # Seerr refuses this as a filter
            continue
        by = unsigned(min(i["comments"], key=lambda c: c["id"]))[2] if i.get("comments") else 0
        if i["media"]["id"] == media_id and (i["problemSeason"], i["problemEpisode"]) == (season, episode) and by == (0 if account else user.id):
            return True
    return False


async def report(inter, kind, tmdb, season):
    """The form was sent."""
    await private(inter)
    said, episode = answers(inter.data), 0
    x = await bot.seerr.title(kind, tmdb)
    media, what = x.get("mediaInfo") or {}, said.get("what") if said.get("what") in KINDS else "other"
    if media.get("status") not in THERE:
        return await inter.edit_original_response(view=not_there(x))
    if kind == "tv":
        season, episode = which_episode(said.get("episode", ""), number(said.get("season")) or season)
    name, _, sort = KINDS[what]
    account, place = await account_of(inter.user.id), where(season, episode)
    if await same(account, inter.user, media["id"], season, episode):
        return await inter.edit_original_response(view=render_problem("You already reported this", f"{md(bot.ADMIN_NAME)} knows, and you’ll get a message when it’s fixed."))
    text = f"{name}\n\n{said.get('details', '')}".strip()
    body = {"mediaId": media["id"], "issueType": sort, "problemSeason": season, "problemEpisode": episode,
            "message": text if account else signed(text, inter.user), **({"userId": account} if account else {})}
    made = await bot.seerr.call("POST", "issue", body)
    log.info("%s reported %s %s: %s (issue %s)", inter.user, named(x), place, name, made["id"])
    file = in_file(await plex_item(media, season, episode))
    await inter.edit_original_response(view=render_thanks(x, place, name, tip(what, file)))
    await refresh()


async def fixed(inter, n):
    await private(inter)
    problems.reached.pop(n, None)
    await bot.seerr.call("POST", f"issue/{n}/resolved")
    await refresh()
    reached = problems.reached.get(n)
    await inter.edit_original_response(view=message(GREEN, "Closed, and they got a message." if reached else "Closed.") if reached is not False else render_problem(
        "Closed", "I couldn’t send them a message. They may have private messages from this server turned off."))


async def reply(inter, n):
    """The owner wrote back."""
    await private(inter)
    text = answers(inter.data).get("text", "")
    issue, x, person, discord_id, _ = await load(n)
    if not await tell(discord_id, render_to_reporter(issue, x, text)):
        return await inter.edit_original_response(view=render_problem("Not sent", f"I can’t send {person} a private message. They may have those turned off for this server."))
    await bot.seerr.call("POST", f"issue/{n}/comment", {"message": text})
    await inter.edit_original_response(view=message(GREEN, f"Sent to {person}."))
    await refresh()


async def answer(inter, n):
    """The person who reported it wrote back. If it was closed, that opens it again."""
    await private(inter)
    text = answers(inter.data).get("text", "") or "It’s still not right."
    issue, x, *_ = await load(n)
    if issue["status"] == RESOLVED:
        await bot.seerr.call("POST", f"issue/{n}/open")
    # Signed, because the bot's own key is the only one that may always comment
    await bot.seerr.call("POST", f"issue/{n}/comment", {"message": signed(text, inter.user)})
    await inter.edit_original_response(view=message(GREEN, f"{md(bot.ADMIN_NAME)} got your message."))
    await refresh()
    await problems.answer(n, inter.user.display_name, text, " · ".join(filter(None, (named(x), where(issue["problemSeason"], issue["problemEpisode"])))))


async def pressed(inter, custom_id, values):
    action, *rest = custom_id.split(":")[1:]
    if action == "ask":                     # the button on a card
        return await open_form(inter, ":".join(rest))
    if action == "start":                   # the button without a title
        return await ask_what(inter)
    if action == "pick":
        return await open_form(inter, values[0])
    if action == "tell":
        return await report(inter, rest[0], int(rest[1]), number(rest[2]) if len(rest) > 2 else 0)
    n = int(rest[0])
    if action == "answer":
        return await inter.response.send_modal(message_form("Your answer", f"problem:answered:{n}", "What would you like to say?", required=False))
    if action == "answered":
        return await answer(inter, n)
    if inter.user.id != bot.OWNER_ID:       # the channel is private, but that is only a setting in Discord
        await private(inter)
        return await inter.edit_original_response(view=render_problem("Not available", "Only the owner can use this."))
    if action == "fixed":
        await fixed(inter, n)
    elif action == "reply":
        await inter.response.send_modal(message_form("Reply", f"problem:replied:{n}", "They get this as a private message"))
    elif action == "replied":
        await reply(inter, n)


@app_commands.command(name="problem", description="Something wrong with a movie or show? Say it here")
@app_commands.describe(title="Start typing, then pick from the list")
async def cmd_problem(inter: discord.Interaction, title: app_commands.Range[str, 1, 200]):
    try:
        if re.fullmatch(r"(movie|tv|plex):[\d:]+", title):
            return await open_form(inter, title)
        await private(inter)                # typed and sent without picking from the list
        found = [x for x in await bot.seerr.search(title.strip()) if (x.get("mediaInfo") or {}).get("status") in (PARTIAL, AVAILABLE)]
        if not found:
            return await inter.edit_original_response(view=render_problem(
                f"“{md(shortened(title, 80))}” isn’t on Plex", "Check the spelling. If it’s missing, ask for it with `/request`."))
        options = [discord.SelectOption(label=named(x)[:100], value=value, description="Movie" if x["mediaType"] == "movie" else "TV") for value, x in bot.unique(found)[:10]]
        await inter.edit_original_response(view=message(bot.CYAN, "### Which one?", ui.ActionRow(ui.Select(custom_id="problem:pick", placeholder="Pick a title", options=options))))
    except Exception as err:                # whatever it was, the person must get an answer
        await bot.failed(inter, err)


@cmd_problem.autocomplete("title")
async def ac_problem(inter, current: str):
    try:                                    # Discord waits three seconds at most
        if len(current.strip()) < 2:
            return [app_commands.Choice(name=f"{title} · {text}"[:100], value=value) for value, title, text in await asyncio.wait_for(watched(inter.user.id), 2.5)]
        found = await bot.seerr.search(current.strip(), 2.5)
    except (SeerrError, aiohttp.ClientError, asyncio.TimeoutError) as err:
        log.warning("search failed: %r", err)
        return []
    on_plex = [(value, x) for value, x in bot.unique(found) if (x.get("mediaInfo") or {}).get("status") in (PARTIAL, AVAILABLE)]
    return [app_commands.Choice(name=f"{shortened(named(x), 90)} · {'Movie' if x['mediaType'] == 'movie' else 'TV'}"[:100], value=value) for value, x in on_plex[:20]]


@tasks.loop(minutes=1)
async def keep_problems():
    try:
        await bot.client.wait_until_ready()
        await problems.update(await problems_channel())
        problems.failures = 0
    except Exception as err:                # an error here must not end the loop
        problems.failures += 1
        log.warning("problem cards not updated: %r", err)
        if problems.failures == 10:
            await bot.warn("problems", "Problem reports aren’t updating", f"`{str(err) or type(err).__name__}`\nCheck that Seerr is running.")


if bot.PROBLEMS_CHANNEL_ID:
    bot.handlers["problem"] = pressed
    bot.tree.add_command(cmd_problem, guild=bot.guild)
    bot.more_loops.append(keep_problems)

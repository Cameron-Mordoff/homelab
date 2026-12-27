"""
media-requests - ask for movies and shows in Discord, through Seerr

  /request title:<search>     search as you type, look at the card, press Request
  /link person: account:      owner only: says which Seerr account a Discord user has

The search list says what is already on Plex. The card shows artwork, a short description
and a trailer, and for shows a menu of the seasons that are still missing. Everything is
only visible to the person who typed the command.

Requests are made as that person's own Seerr account, so their limits and permissions
apply. Someone who isn't linked yet is told so, and the owner gets a note.

REQUESTS_CHANNEL_ID gets one small card per request, also for requests made on Seerr's own
page. The card is edited when something changes, so turn Seerr's Discord messages off.

"Report a problem" is in problems.py, and main.py starts both.
Private progress messages are not sent from here: request-status.sh does that with the same bot.
Nothing is stored. Buttons carry what they need, and a card's request number is in the card
itself, so everything keeps working after a restart.

Config comes from environment variables, see CONFIG. Replaces Doplarr (archived in 2026).
"""

import asyncio
import logging
import os
import re
import time
from dataclasses import dataclass, field
from datetime import date, datetime, timezone
from urllib.parse import quote

import aiohttp
import discord
from discord import app_commands, ui
from discord.ext import tasks
from yarl import URL

# ----------------------------- CONFIG ---------------------------------------
TOKEN = os.environ.get("DISCORD_BOT_TOKEN", "")
GUILD_ID = int(os.environ.get("GUILD_ID", "0"))
OWNER_ID = int(os.environ.get("OWNER_ID", "0"))                 # Discord user id, may use /link
OWNER_SEERR_ID = int(os.environ.get("OWNER_SEERR_ID", "1"))     # used for the owner until they are linked
ADMIN_NAME = os.environ.get("ADMIN_NAME", "The admin")          # how people know the owner
WARN_CHANNEL_ID = int(os.environ.get("WARN_CHANNEL_ID") or 0)
REQUESTS_CHANNEL_ID = int(os.environ.get("REQUESTS_CHANNEL_ID") or 0)   # optional, one card per request
PROBLEMS_CHANNEL_ID = int(os.environ.get("PROBLEMS_CHANNEL_ID") or 0)   # optional, turns on "Report a problem" (problems.py)
CARD_DAYS = float(os.environ.get("CARD_DAYS", "1"))             # older requests without a card don't get one
SEERR_URL = os.environ.get("SEERR_URL", "http://localhost:5055").rstrip("/")
SEERR_API_KEY = os.environ.get("SEERR_API_KEY", "")
PING_URL = os.environ.get("PING_URL", "")                       # optional, called every 5 minutes while all is well
# -----------------------------------------------------------------------------

log = logging.getLogger("media-requests")
CYAN, VIOLET, GREEN, AMBER, GREY = 0x22A7B8, 0x8F6BFF, 0x35D399, 0xFFB648, 0x5B6680    # movie, TV, on Plex, problem, declined
IMAGES = "https://image.tmdb.org/t/p"

# Seerr's numbers
PENDING, PROCESSING, PARTIAL, AVAILABLE, BLOCKED = 2, 3, 4, 5, 6        # media; 1 = unknown and 7 = deleted can be requested
WAITING, DECLINED, FAILED, COMPLETED = 1, 3, 4, 5                       # requests; 2 = approved


# ----------------------------- Seerr -----------------------------------------
class SeerrError(Exception):
    def __init__(self, status, message):
        super().__init__(f"Seerr said {status}: {message}")
        self.status, self.message = status, message


class Seerr:
    def __init__(self, url, key):
        self.url, self.key, self.http = url, key, None
        self._people, self._people_at = {}, 0.0

    async def call(self, method, path, body=None, user=None, timeout=15):
        if self.http is None:
            self.http = aiohttp.ClientSession()
        headers = {"X-Api-Key": self.key}
        if user:
            headers["X-API-User"] = str(user)
        # encoded=True: Seerr wants every reserved character escaped, and yarl would undo some
        async with self.http.request(method, URL(f"{self.url}/api/v1/{path}", encoded=True), json=body, headers=headers,
                                     timeout=aiohttp.ClientTimeout(total=timeout)) as r:
            try:
                data = await r.json(content_type=None)
            except ValueError:
                data = None
            # 202 is Seerr's "nothing left to request"
            if r.status not in (200, 201, 204):
                raise SeerrError(r.status, (data or {}).get("message") or r.reason)
            return data

    async def search(self, text, timeout=15):
        found = await self.call("GET", f"search?page=1&query={quote(text, safe='')}", timeout=timeout)
        found = [x for x in found["results"] if x.get("mediaType") in ("movie", "tv")]
        # Half a word matches obscure titles first ("sever" is a film), so well-known ones go up
        bare = lambda name: re.sub(r"^(the|an?) ", "", name.lower().strip())
        starts = lambda x: bare(x.get("title") or x.get("name") or "").startswith(bare(text))
        return sorted(found, key=lambda x: -(x.get("popularity") or 0) * (10 if starts(x) else 1))

    async def popular(self, timeout=15):
        return [x for x in (await self.call("GET", "discover/trending", timeout=timeout))["results"] if x.get("mediaType") in ("movie", "tv")]

    async def title(self, kind, tmdb):
        return await self.call("GET", f"{kind}/{tmdb}")

    async def quota(self, user, kind):
        """How many requests are left this week, None = no limit."""
        q = (await self.call("GET", f"user/{user}/quota")).get(kind) or {}
        return max(0, q.get("remaining", 0)) if q.get("limit") else None

    async def request(self, user, kind, tmdb, seasons):
        body = {"mediaType": kind, "mediaId": tmdb}
        if kind == "tv":
            body["seasons"] = seasons
        return await self.call("POST", "request", body, user=user, timeout=45)

    async def accounts(self):
        return (await self.call("GET", "user?take=1000&sort=displayname"))["results"]

    async def person(self, discord_id):
        """The Seerr account of a Discord user, or None. Remembered for five minutes."""
        if str(discord_id) not in self._people or time.monotonic() - self._people_at > 300:
            full = await asyncio.gather(*(self.call("GET", f"user/{u['id']}") for u in await self.accounts()))
            self._people = {str(d): u["id"] for u in full for d in discord_ids(u.get("settings"))}
            self._people_at = time.monotonic()
        return self._people.get(str(discord_id))

    async def link(self, account, discord_id):
        """One Discord user, one account: takes the id away from any other account first."""
        for u in await self.accounts():
            path = f"user/{u['id']}/settings/notifications"
            now = await self.call("GET", path)
            ids = discord_ids(now)
            want = [str(discord_id)] if u["id"] == account else [i for i in ids if i != str(discord_id)]
            if want != ids:
                await self.call("POST", path, {**now, "discordIds": want})
        self._people_at = 0.0


def discord_ids(settings):
    settings = settings or {}
    return [str(i) for i in settings.get("discordIds") or [settings.get("discordId")] if i]


# ----------------------------- what a card says -------------------------------
@dataclass
class Card:
    """A title and what can be done with it. render() turns it into a Discord message."""
    kind: str
    tmdb: int
    name: str
    facts: str = ""
    about: str = ""
    lines: list = field(default_factory=list)       # where it stands
    small: str = ""
    color: int = CYAN
    image: str = ""
    links: list = field(default_factory=list)       # (label, url)
    seasons: list = field(default_factory=list)     # (number, description) that can be asked for
    chosen: list = field(default_factory=list)
    most: int = 25                                  # seasons that may be picked at once
    button: str = ""                                # empty = nothing to request
    on_plex: bool = False


def named(x):
    """Dune (2021)"""
    year = (x.get("releaseDate") or x.get("firstAirDate") or "")[:4]
    return (x.get("title") or x.get("name") or "?") + (f" ({year})" if year else "")


def standing(x):
    """The few words after a title in a list."""
    status = (x.get("mediaInfo") or {}).get("status")
    return {PENDING: "requested", PROCESSING: "on the way", PARTIAL: "partly on Plex", AVAILABLE: "on Plex", BLOCKED: "not available"}.get(status, "")


def tail(x):
    return " · ".join(filter(None, ("Movie" if x["mediaType"] == "movie" else "TV", standing(x))))


def label(x):
    name, room = named(x), 100 - len(tail(x)) - 3
    return f"{name if len(name) <= room else name[:room - 1] + '…'} · {tail(x)}"


def unique(results):
    """[("tv:95396", result)], Seerr can list a title twice."""
    once = {}
    for x in results:
        once.setdefault(f"{x['mediaType']}:{x['id']}", x)
    return list(once.items())


def day(d):
    return f"{d:%B} {d.day}" + ("" if abs((d - date.today()).days) < 300 else f", {d.year}")


def as_date(text):
    try:
        return date.fromisoformat((text or "")[:10])
    except ValueError:
        return None


def ranges(numbers):
    """[1, 2, 3, 5] -> 1–3, 5"""
    runs = []
    for n in sorted(numbers):
        if runs and runs[-1][1] == n - 1:
            runs[-1][1] = n
        else:
            runs.append([n, n])
    return ", ".join(str(a) if a == b else f"{a}–{b}" for a, b in runs)


def seasons_in_words(numbers):
    return f"season{'' if len(numbers) == 1 else 's'} {ranges(numbers)}"


def shortened(text, room=280):
    text = " ".join((text or "").split())
    if len(text) <= room:
        return text
    end = text.rfind(". ", room // 2, room)
    return text[:end + 1] if end > 0 else text[:room].rsplit(" ", 1)[0] + "…"


def progress(media):
    """Downloading, 43% - from the queue Seerr keeps track of."""
    files = [d for d in media.get("downloadStatus") or [] if d.get("size")]
    if not files:
        return ""
    total = sum(d["size"] for d in files)
    return f"Downloading, {round(100 * (total - sum(d.get('sizeLeft') or 0 for d in files)) / total)}%"


def home_release(x):
    """First US digital or disc release. Downloads only start around then."""
    us = next((r for r in (x.get("releases") or {}).get("results", []) if r.get("iso_3166_1") == "US"), {})
    return min((d for d in (as_date(r.get("release_date")) for r in us.get("release_dates", []) if r.get("type") in (4, 5)) if d), default=None)


def certificate(x, kind):
    if kind == "tv":
        return next((r.get("rating") for r in (x.get("contentRatings") or {}).get("results", []) if r.get("iso_3166_1") == "US"), "")
    us = next((r for r in (x.get("releases") or {}).get("results", []) if r.get("iso_3166_1") == "US"), {})
    return next((r["certification"] for r in us.get("release_dates", []) if r.get("certification")), "")


def runtime(x):
    h, m = divmod(x.get("runtime") or 0, 60)
    return " ".join(filter(None, (f"{h} h" if h else "", f"{m} min" if m else "")))


def facts(kind, x, *extra):
    first, *rest = extra
    return " · ".join(filter(None, (first, ", ".join(g["name"] for g in x.get("genres", [])[:2]), certificate(x, kind), *rest)))


def trailer(x):
    url = next((v["url"] for v in x.get("relatedVideos") or [] if v.get("type") == "Trailer" and v.get("site") == "YouTube" and v.get("url")), "")
    return [("Trailer", url)] if url else []


def describe(kind, x, left, chosen=None):
    """left = requests left this week, None = no limit."""
    media, today = x.get("mediaInfo") or {}, date.today()
    status = media.get("status")
    card = Card(kind, x["id"], named(x), about=shortened(x.get("overview")), color=CYAN if kind == "movie" else VIOLET)
    length = runtime(x)
    if kind == "tv":
        n = sum(s["seasonNumber"] > 0 and bool(s.get("episodeCount")) for s in x.get("seasons", []))
        length = f"{n} season{'' if n == 1 else 's'}" if n else ""
    card.facts = facts(kind, x, length, f"{x['voteAverage']:.1f} on TMDB" if x.get("voteAverage") else "")
    if x.get("backdropPath"):
        card.image = f"{IMAGES}/w780{x['backdropPath']}"
    elif x.get("posterPath"):
        card.image = f"{IMAGES}/w342{x['posterPath']}"
    if media.get("mediaUrl") and status in (PARTIAL, AVAILABLE):
        card.links.append(("Watch on Plex", media["mediaUrl"]))
        card.on_plex = True
    card.links += trailer(x)

    if status == BLOCKED:
        card.lines.append("This one can’t be requested.")
        return card
    (_movie if kind == "movie" else _show)(card, x, media, status, left, chosen, today)
    return card


def not_home_yet(x, today):
    home, cinema = home_release(x), as_date(x.get("releaseDate"))
    if home and home > today:
        return f"Not out at home yet, expected {day(home)}."
    if not home and cinema and cinema > today:
        return f"In theaters from {day(cinema)}, at home later."
    if not home and cinema and (today - cinema).days < 120:
        return "Still in theaters, so it can take a while."
    return ""


def _movie(card, x, media, status, left, _, today):
    if status == AVAILABLE:
        card.lines.append("**On Plex now**")
        card.color = GREEN
    elif status in (PENDING, PROCESSING, PARTIAL):
        waiting = f"{not_home_yet(x, today)} It downloads as soon as a good copy is out." if not_home_yet(x, today) else "It’s being looked for."
        card.lines.append(f"**Already requested**  {progress(media) or waiting}")
    elif left == 0:
        card.lines.append("You’ve used all your movie requests for this week. Try again in a few days.")
    else:
        card.button = "Request"
        if note := not_home_yet(x, today):
            card.lines.append(f"{note} You can ask for it now.")
        if left is not None and left <= 3:
            card.small = f"{left} movie request{'' if left == 1 else 's'} left this week"


def _show(card, x, media, status, left, chosen, today):
    have, partly, asked = set(), set(), set()
    for s in media.get("seasons") or []:
        {AVAILABLE: have, PARTIAL: partly, PENDING: asked, PROCESSING: asked}.get(s.get("status"), set()).add(s["seasonNumber"])
    for r in media.get("requests") or []:
        if not r.get("is4k") and r.get("status") not in (DECLINED, FAILED, COMPLETED):
            asked |= {s["seasonNumber"] for s in r.get("seasons") or []}
    asked -= have | partly
    free, soon = [], []
    for s in x.get("seasons", []):
        n, starts = s["seasonNumber"], as_date(s.get("airDate"))
        if n == 0 or n in have | partly | asked:
            continue
        if not s.get("episodeCount") or not starts:
            soon.append(n)
            continue
        episodes = f"{s['episodeCount']} episode{'' if s['episodeCount'] == 1 else 's'}"
        free.append((n, f"{episodes}, starts {day(starts)}" if starts > today else f"{episodes}, {starts.year}"))

    known = have | partly | asked | {n for n, _ in free}
    if have:
        card.lines.append("**On Plex**  " + ("All seasons" if have == known and len(have) > 1 else seasons_in_words(have).capitalize()))
    airing = (x.get("nextEpisodeToAir") or {}).get("seasonNumber")
    if partly:
        why = "new episodes are added by themselves" if partly == {airing} else "some episodes are missing"
        card.lines.append(f"**Partly on Plex**  {seasons_in_words(partly).capitalize()}, {why}")
    if asked:
        card.lines.append(f"**On the way**  {seasons_in_words(asked).capitalize()}" + (f". {progress(media)}" if progress(media) else ""))
    if have and have == known:
        card.color = GREEN
    if not free:
        if not known:
            card.lines.append("No episodes have been announced yet.")
        elif soon and not asked and not partly:
            card.lines.append(f"{seasons_in_words(soon).capitalize()} {'has' if len(soon) == 1 else 'have'} no date yet.")
        return
    if left == 0:
        card.lines.append("You’ve used all your season requests for this week. Try again in a few days.")
        return

    card.most = min(len(free), 25, left if left is not None else 25)
    numbers = [n for n, _ in free]
    picked = [n for n in numbers if n in (chosen or [])] or numbers
    card.chosen = picked[:card.most]
    card.seasons = free[:25] if len(free) > 1 else []
    card.button = "Request all seasons" if card.chosen == numbers and len(numbers) > 1 and not have | partly | asked else f"Request {seasons_in_words(card.chosen)}"
    if left is not None and (left <= 3 or left < len(free)):
        card.small = f"{left} season{'' if left == 1 else 's'} left this week"
    if len(free) > 25:
        card.small = " · ".join(filter(None, (card.small, f"The menu shows 25 of {len(free)} missing seasons")))


# ----------------------------- how a card looks -------------------------------
md = discord.utils.escape_markdown


def message(color, *parts):
    view = ui.LayoutView(timeout=600)       # the buttons outlive this, on_interaction handles them
    view.add_item(ui.Container(*(ui.TextDisplay(p) if isinstance(p, str) else p for p in parts), accent_color=color))
    return view


def picture(url, alt):
    return ui.MediaGallery(discord.MediaGalleryItem(url, description=alt[:256]))


def link_buttons(links):
    return [ui.Button(label=text, url=url) for text, url in links]


def report_button(kind, tmdb):
    """Goes to problems.py. Empty list when that is off."""
    return [ui.Button(label="Report a problem", custom_id=f"problem:ask:{kind}:{tmdb}")] if PROBLEMS_CHANNEL_ID else []


def render(card):
    parts = [f"-# {'MOVIE' if card.kind == 'movie' else 'TV SHOW'}\n### {md(card.name)}" + (f"\n{md(card.facts)}" if card.facts else "")]
    if card.about:
        parts.append(md(card.about))
    # A backdrop goes on top, a lone poster next to the text
    if "/w780" in card.image:
        parts.insert(0, picture(card.image, f"Artwork for {card.name}"))
    elif card.image:
        parts = [ui.Section(*(ui.TextDisplay(p) for p in parts), accessory=ui.Thumbnail(card.image, description=f"Poster for {card.name}"[:256]))]
    if card.lines:
        parts += [ui.Separator(), "\n".join(card.lines)]
    if card.seasons:
        parts.append(ui.ActionRow(ui.Select(
            custom_id=f"media:seasons:{card.kind}:{card.tmdb}", placeholder="Pick seasons", min_values=1, max_values=card.most,
            options=[discord.SelectOption(label=f"Season {n}", value=str(n), description=about[:100], default=n in card.chosen) for n, about in card.seasons])))
    buttons = link_buttons(card.links)
    if card.button:
        buttons.insert(0, ui.Button(label=card.button[:80], style=discord.ButtonStyle.primary,
                                    custom_id=f"media:go:{card.kind}:{card.tmdb}:{','.join(map(str, card.chosen))}"[:100]))
    if card.on_plex:
        buttons += report_button(card.kind, card.tmdb)
    if buttons:
        parts.append(ui.ActionRow(*buttons))
    if card.small:
        parts.append(f"-# {card.small}")
    return message(card.color, *parts)


def render_done(card, waiting):
    what = f"**{md(card.name)}**" + (f", {seasons_in_words(card.chosen)}" if card.kind == "tv" else "")
    then = (f"{md(ADMIN_NAME)} has to say yes first. You’ll get a message once it’s on its way." if waiting
            else "You’ll get a message here in Discord within 10 minutes. It shows the progress and updates by itself.")
    parts = [f"-# REQUESTED\n{what}\n{then}"]
    if "/w780" in card.image:
        parts.insert(0, picture(card.image, f"Artwork for {card.name}"))
    if buttons := link_buttons(link for link in card.links if link[0] == "Trailer"):
        parts.append(ui.ActionRow(*buttons))
    return message(GREEN, *parts)


def render_choice(text, results):
    if not results:
        return message(AMBER, f"### Nothing found for “{md(shortened(text, 80))}”\nCheck the spelling, or try just the first few words.")
    options = [discord.SelectOption(label=named(x)[:100], value=value, description=tail(x)) for value, x in unique(results)[:10]]
    return message(CYAN, f"### Which one?\nThese match “{md(shortened(text, 80))}”.",
                   ui.ActionRow(ui.Select(custom_id="media:pick", placeholder="Pick a title", options=options)))


def render_problem(title, text):
    return message(AMBER, f"### {title}\n{text}")


# ----------------------------- the cards in the channel -------------------------
CARD_ID = 1_000_000         # + the request number = the id of the card's outer box, which is how it is found again


def outcome(request, x):
    """What became of a request: (text, color, finished)."""
    kind, media = request["type"], request["media"]
    four = "4k" if request.get("is4k") else ""
    if request["status"] == WAITING:
        return "Waiting for approval", AMBER, False
    if request["status"] == DECLINED:
        return "Declined", GREY, True
    if request["status"] == FAILED:
        return f"Couldn’t be started. {md(ADMIN_NAME)} has been told.", AMBER, False
    if request["status"] == COMPLETED or (kind == "movie" and media.get(f"status{four}") == AVAILABLE):
        return "**Ready to watch**", GREEN, True
    color = CYAN if kind == "movie" else VIOLET
    if kind == "movie":
        return not_home_yet(x, date.today()) or "On its way", color, False
    now = {s["seasonNumber"]: s.get(f"status{four}") for s in media.get("seasons") or []}
    states = [now.get(s["seasonNumber"]) for s in request.get("seasons") or []]
    if states and all(s == AVAILABLE for s in states):
        return "**Ready to watch**", GREEN, True
    if AVAILABLE in states or PARTIAL in states:
        airing = (x.get("nextEpisodeToAir") or {}).get("seasonNumber")
        more = "new ones are added as they air" if airing in [s["seasonNumber"] for s in request["seasons"]] else "the rest is on its way"
        return f"**Some episodes are ready**, {more}", color, False
    return "On its way", color, False


def render_request(request, x, person):
    """The public card. person = a mention or a name."""
    kind, media = request["type"], request["media"]
    text, color, _ = outcome(request, x)
    length = runtime(x) if kind == "movie" else seasons_in_words([s["seasonNumber"] for s in request.get("seasons") or []]).capitalize()
    about = (f"-# {'MOVIE' if kind == 'movie' else 'TV SHOW'} · requested by {person}\n### {md(named(x))}\n"
             f"{md(facts(kind, x, length, '4K' if request.get('is4k') else ''))}\n{text}")
    parts = [ui.Section(ui.TextDisplay(about), accessory=ui.Thumbnail(f"{IMAGES}/w342{x['posterPath']}", description=f"Poster for {named(x)}"[:256]))
             if x.get("posterPath") else ui.TextDisplay(about)]
    url = media.get("mediaUrl4k" if request.get("is4k") else "mediaUrl")
    ready = "ready" in text.lower()
    buttons = link_buttons(([("Watch on Plex", url)] if url and ready else []) + trailer(x))
    if ready and not request.get("is4k"):
        buttons += report_button(kind, media["tmdbId"])
    if buttons:
        parts.append(ui.ActionRow(*buttons))
    view = ui.LayoutView(timeout=None)
    view.add_item(ui.Container(*parts, accent_color=color, id=CARD_ID + request["id"]))
    return view


def words(component):
    """Everything a card says and links to, to see whether it changed."""
    found = [component[k] for k in ("content", "url") if isinstance(component.get(k), str)]
    for child in component.get("components") or []:
        found += words(child)
    return found


# ----------------------------- the bot ----------------------------------------
seerr = Seerr(SEERR_URL, SEERR_API_KEY)


class Bot(discord.Client):
    async def setup_hook(self):
        await tree.sync(guild=guild)
        if REQUESTS_CHANNEL_ID:
            keep_cards.start()
        for loop in more_loops:
            loop.start()
        if PING_URL:
            check_in.start()

    async def close(self):
        if seerr.http:
            await seerr.http.close()
        await super().close()


client = Bot(intents=discord.Intents(guilds=True), allowed_mentions=discord.AllowedMentions.none())
guild = discord.Object(id=GUILD_ID)
busy = set()            # (person, title) being requested right now
told = {}               # what #warnings heard about, and when
more_loops = []         # other files add theirs here


async def warn(key, title, text):
    """One card in the warnings channel, the same thing at most once every six hours."""
    log.warning("%s: %s", title, text)
    if not WARN_CHANNEL_ID or time.monotonic() - told.get(key, -1e9) < 6 * 3600:
        return
    told[key] = time.monotonic()
    try:
        channel = client.get_channel(WARN_CHANNEL_ID) or await client.fetch_channel(WARN_CHANNEL_ID)
        await channel.send(embed=discord.Embed(title=title, description=text[:2000], color=AMBER).set_footer(text="media-requests"))
    except discord.HTTPException as err:
        log.warning("couldn't post that: %s", err)


async def who(inter):
    """The Seerr account to act as, or None after telling the person they aren't linked."""
    account = await seerr.person(inter.user.id)
    if account is None and inter.user.id == OWNER_ID:
        account = OWNER_SEERR_ID
    if account is None:
        await inter.edit_original_response(view=render_problem(
            "You’re almost set up", f"Your Discord isn’t connected to your Plex account yet. {md(ADMIN_NAME)} has been told and will fix it."))
        await warn(f"link {inter.user.id}", "Someone can’t request yet",
                   f"<@{inter.user.id}> tried `/request`, but isn’t linked to a Seerr account. Use `/link` to connect them.")
    return account


async def load(account, kind, tmdb, chosen=None):
    title, left = await asyncio.gather(seerr.title(kind, tmdb), seerr.quota(account, kind))
    return describe(kind, title, left, chosen)


async def failed(inter, err):
    log.error("interaction failed", exc_info=err)
    try:
        if not inter.response.is_done():    # a new private message: never edit the card the button was on
            await inter.response.defer(ephemeral=True, thinking=True)
        await inter.edit_original_response(view=render_problem("That didn’t work", f"Something went wrong on the server. {md(ADMIN_NAME)} has been told."))
    except discord.HTTPException:
        pass
    await warn(f"error {type(err).__name__}", "A request in Discord failed", f"`{str(err) or type(err).__name__}`\nCheck that Seerr is running.")


async def show_request(inter, text):
    """/request, after the answer was deferred."""
    account = await who(inter)
    if account is None:
        return
    picked = re.fullmatch(r"(movie|tv):(\d{1,10})", text)
    if picked:
        return await inter.edit_original_response(view=render(await load(account, picked[1], int(picked[2]))))
    # Typed and sent without picking from the list
    results = await seerr.search(text)
    if len(results) == 1:
        return await inter.edit_original_response(view=render(await load(account, results[0]["mediaType"], results[0]["id"])))
    await inter.edit_original_response(view=render_choice(text, results))


async def make_request(inter, account, kind, tmdb, seasons):
    if (account, kind, tmdb) in busy:       # pressed twice
        return
    busy.add((account, kind, tmdb))
    try:
        card = await load(account, kind, tmdb, seasons)
        # Someone else may have asked in the meantime, or the limit was reached: show how it stands now
        if not card.button or (kind == "tv" and card.chosen != seasons):
            return await inter.edit_original_response(view=render(card))
        try:
            made = await seerr.request(account, kind, tmdb, card.chosen)
        except SeerrError as err:
            if err.status == 403:
                return await inter.edit_original_response(view=render_problem("That can’t be requested", md(err.message)))
            if err.status in (202, 409):
                return await inter.edit_original_response(view=render(await load(account, kind, tmdb)))
            raise
        log.info("%s requested %s %s %s", inter.user, kind, card.name, card.chosen or "")
        await inter.edit_original_response(view=render_done(card, waiting=made.get("status") == WAITING))
    finally:
        busy.discard((account, kind, tmdb))


async def pressed(inter, custom_id, values):
    """A button or menu under /request."""
    await inter.response.defer()
    account = await who(inter)
    if account is None:
        return
    action, *rest = custom_id.split(":")[1:]
    if action == "pick":
        kind, tmdb = values[0].split(":")
        return await inter.edit_original_response(view=render(await load(account, kind, int(tmdb))))
    kind, tmdb = rest[0], int(rest[1])
    if action == "seasons":
        return await inter.edit_original_response(view=render(await load(account, kind, tmdb, sorted(map(int, values)))))
    if action == "go":
        await make_request(inter, account, kind, tmdb, [int(n) for n in rest[2].split(",") if n])


handlers = {"media": pressed}               # what comes before the first ":" of a button or form


@client.event
async def on_interaction(inter):
    custom_id = (inter.data or {}).get("custom_id", "")
    handler = handlers.get(custom_id.partition(":")[0])
    if handler is None or inter.type not in (discord.InteractionType.component, discord.InteractionType.modal_submit):
        return
    try:
        await handler(inter, custom_id, inter.data.get("values") or [])
    except Exception as err:                # whatever it was, the person must get an answer
        await failed(inter, err)


@app_commands.command(name="request", description="Ask for a movie or show")
@app_commands.describe(title="Start typing, then pick from the list")
async def cmd_request(inter: discord.Interaction, title: app_commands.Range[str, 1, 200]):
    await inter.response.defer(ephemeral=True)
    try:
        await show_request(inter, title.strip())
    except Exception as err:
        await failed(inter, err)


@cmd_request.autocomplete("title")
async def ac_request(_, current: str):
    try:                                    # Discord waits three seconds at most
        found = await (seerr.search(current.strip(), 2.5) if len(current.strip()) > 1 else seerr.popular(2.5))
    except (SeerrError, aiohttp.ClientError, asyncio.TimeoutError) as err:
        log.warning("search failed: %s", err)
        return []
    return [app_commands.Choice(name=label(x), value=value) for value, x in unique(found)[:20]]


@app_commands.command(name="link", description="Connect someone's Discord to their Seerr account")
@app_commands.describe(person="Who", account="Their Plex or Seerr account")
@app_commands.default_permissions(administrator=True)
async def cmd_link(inter: discord.Interaction, person: discord.Member, account: str):
    await inter.response.defer(ephemeral=True)
    if inter.user.id != OWNER_ID:           # hiding the command is only a setting in Discord
        return await inter.edit_original_response(view=render_problem("Not available", "Only the owner can use this."))
    try:
        names = {str(u["id"]): u["displayName"] for u in await seerr.accounts()}
        if account not in names:
            return await inter.edit_original_response(view=render_problem("Pick an account from the list", "Start typing and choose one of the suggestions."))
        if person.bot:
            return await inter.edit_original_response(view=render_problem("That’s a bot", "Pick a person."))
        await seerr.link(int(account), person.id)
        if await seerr.person(person.id) != int(account):
            raise SeerrError(200, "the link was not saved")
        log.info("linked %s to Seerr user %s", person, account)
        await inter.edit_original_response(view=message(GREEN, (
            f"### Connected\n<@{person.id}> is **{md(names[account])}** in Seerr.\nThey can use `/request` now, and get messages about their requests.")))
    except Exception as err:
        await failed(inter, err)


@cmd_link.autocomplete("account")
async def ac_link(inter: discord.Interaction, current: str):
    if inter.user.id != OWNER_ID:
        return []
    try:
        people = await asyncio.wait_for(seerr.accounts(), 2.5)
    except (SeerrError, aiohttp.ClientError, asyncio.TimeoutError):
        return []
    return [app_commands.Choice(name=u["displayName"][:100], value=str(u["id"])) for u in people if current.lower() in u["displayName"].lower()][:25]


tree = app_commands.CommandTree(client)
tree.add_command(cmd_request, guild=guild)
tree.add_command(cmd_link, guild=guild)


@tasks.loop(minutes=5)
async def check_in():
    """Silence means trouble: only checks in while Discord is connected and Seerr answers."""
    try:
        await client.wait_until_ready()
        await seerr.call("GET", "status")
        if not client.is_closed() and client.latency < 60:
            async with seerr.http.get(PING_URL, timeout=aiohttp.ClientTimeout(total=10)):
                pass
    except Exception as err:                # an error here must not end the loop
        log.warning("no check-in: %s", err)


async def own_cards(channel, base):
    """{number: message} of the cards the bot posted in a channel, see CARD_ID."""
    found = {}
    async for m in channel.history(limit=300):
        box = m.components[0] if m.author.id == client.user.id and m.components else None
        if box and (getattr(box, "id", 0) or 0) > base:
            found[box.id - base] = m
    return found


class Cards:
    """One message per request in the channel, edited when something changes."""
    def __init__(self):
        self.messages, self.finished, self.read, self.failures = {}, set(), False, 0

    async def update(self, channel):
        if not self.read:
            self.messages = {n: (m, words(m.components[0].to_dict())) for n, m in (await own_cards(channel, CARD_ID)).items()}
            self.read = True
        latest = (await seerr.call("GET", "request?take=20&sort=added&filter=all"))["results"]
        fresh = {r["id"] for r in latest if (datetime.now(timezone.utc) - datetime.fromisoformat(r["createdAt"])).total_seconds() < CARD_DAYS * 86400}
        for number in sorted((fresh | set(self.messages)) - self.finished):
            await self.one(channel, number)

    async def one(self, channel, number):
        message, said = self.messages.get(number, (None, None))
        try:
            request = await seerr.call("GET", f"request/{number}")
        except SeerrError as err:
            if err.status != 404:
                raise
            if message:                     # withdrawn in Seerr
                await message.delete()
                del self.messages[number]
            return
        x = await seerr.title(request["type"], request["media"]["tmdbId"])
        by = request["requestedBy"]
        ids = discord_ids((await seerr.call("GET", f"user/{by['id']}")).get("settings"))
        view = render_request(request, x, f"<@{ids[0]}>" if ids else md(by["displayName"]))
        now = words(view.to_components()[0])
        if now != said:
            try:
                message = await (message.edit(view=view) if message else channel.send(view=view))
            except discord.NotFound:        # someone deleted the card: leave it at that
                self.finished.add(number)
                return
            self.messages[number] = (message, now)
            log.info("card for request %s: %s", number, outcome(request, x)[0])
            if request["status"] == FAILED:
                await warn(f"failed {number}", f"{named(x)} couldn’t be requested", "Seerr couldn’t hand it to Radarr or Sonarr. Open the request in Seerr and press Retry.")
        if outcome(request, x)[2]:
            self.finished.add(number)


cards = Cards()


@tasks.loop(minutes=1)
async def keep_cards():
    try:
        await client.wait_until_ready()
        await cards.update(client.get_channel(REQUESTS_CHANNEL_ID) or await client.fetch_channel(REQUESTS_CHANNEL_ID))
        cards.failures = 0
    except Exception as err:                # an error here must not end the loop
        cards.failures += 1
        log.warning("cards not updated: %r", err)
        if cards.failures == 10:
            await warn("cards", "Request cards aren’t updating", f"`{str(err) or type(err).__name__}`\nCheck that Seerr is running.")


@client.event
async def on_ready():
    log.info("ready as %s", client.user)


def run():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    missing = [n for n in ("DISCORD_BOT_TOKEN", "GUILD_ID", "OWNER_ID", "SEERR_API_KEY") if not os.environ.get(n)]
    if missing:
        raise SystemExit("not set: " + ", ".join(missing))
    client.run(TOKEN, log_handler=None)

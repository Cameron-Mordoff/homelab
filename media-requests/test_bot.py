"""Runs the bot's own code against a stand-in Seerr and a stand-in Discord interaction."""
import asyncio
import json
from datetime import date, timedelta
from types import SimpleNamespace

import pytest
from aiohttp import web

import bot

SOON, PAST = str(date.today() + timedelta(days=40)), "2020-05-01"


def movie(status=None, **more):
    return {"id": 1, "title": "Film", "releaseDate": PAST, "runtime": 95, "overview": "Words.", "backdropPath": "/b.jpg",
            "releases": {"results": [{"iso_3166_1": "US", "release_dates": [{"type": 4, "release_date": PAST, "certification": "PG"}]}]},
            "mediaInfo": {"status": status} if status else None, **more}


def show(states=None, requests=(), seasons=(1, 2, 3), **more):
    return {"id": 2, "name": "Show", "firstAirDate": PAST, "seasons": [{"seasonNumber": 0, "episodeCount": 4, "airDate": PAST}]
            + [{"seasonNumber": n, "episodeCount": 8, "airDate": PAST} for n in seasons],
            "mediaInfo": {"status": 4, "seasons": [{"seasonNumber": n, "status": s} for n, s in (states or {}).items()], "requests": list(requests)}, **more}


# ----------------------------- what a card says -------------------------------
@pytest.mark.parametrize("status, button", [(None, "Request"), (1, "Request"), (7, "Request"), (2, ""), (3, ""), (5, ""), (6, "")])
def test_movie_can_only_be_requested_when_missing(status, button):
    assert bot.describe("movie", movie(status), None).button == button


def test_movie_not_out_yet_says_when():
    coming = movie(releases={"results": [{"iso_3166_1": "US", "release_dates": [{"type": 4, "release_date": SOON}]}]})
    card = bot.describe("movie", coming, None)
    assert card.button and "Not out at home yet" in card.lines[0]


def test_weekly_limit():
    assert not bot.describe("movie", movie(), 0).button
    assert not bot.describe("tv", show(), 0).button
    card = bot.describe("tv", show(), 2)
    assert (card.chosen, card.most, card.small) == ([1, 2], 2, "2 seasons left this week")


def test_seasons_that_can_be_asked_for():
    card = bot.describe("tv", show({1: 5, 2: 4}), None)
    assert card.button == "Request season 3" and not card.seasons       # one left: no menu needed
    asked = [{"status": 2, "is4k": False, "seasons": [{"seasonNumber": 3}]}]
    assert not bot.describe("tv", show({1: 5, 2: 5}, asked), None).button
    declined = [{"status": 3, "is4k": False, "seasons": [{"seasonNumber": 3}]}]
    assert bot.describe("tv", show({1: 5, 2: 5}, declined), None).button == "Request season 3"
    assert bot.describe("tv", show(), None).button == "Request all seasons"
    assert bot.describe("tv", show(), None, [3, 1, 99]).chosen == [1, 3]


def test_only_an_airing_season_promises_new_episodes():
    said = lambda x: " ".join(bot.describe("tv", x, None).lines)
    assert "some episodes are missing" in said(show({1: 4}))
    assert "added by themselves" in said(show({1: 4}, nextEpisodeToAir={"seasonNumber": 1}))


def test_everything_fits_discords_limits():
    long = show(seasons=range(1, 41), name="N" * 300, overview="word " * 400)
    card = bot.describe("tv", long, None)
    parts = bot.render(card).to_components()[0]["components"]
    menu = next(c["components"][0] for c in parts if c["type"] == 1 and c["components"][0]["type"] == 3)
    assert len(menu["options"]) == 25 and "25 of 40" in card.small
    for c in parts:
        for b in c.get("components", []):
            assert len(b.get("custom_id") or "") <= 100 and len(b.get("label") or "") <= 80
    assert len(bot.label({"mediaType": "tv", "name": "N" * 300, "id": 2})) <= 100


def test_every_chosen_season_survives_the_button():
    card = bot.describe("tv", show(seasons=range(10, 35)), None)
    go = next(b for c in bot.render(card).to_components()[0]["components"] if c["type"] == 1 for b in c["components"] if ":go:" in (b.get("custom_id") or ""))
    assert [int(n) for n in go["custom_id"].split(":")[4].split(",")] == card.chosen


def test_ranges():
    assert bot.ranges([5, 1, 2, 3]) == "1–3, 5"


# ----------------------------- the whole way through ---------------------------
class FakeSeerr:
    def __init__(self):
        self.posts, self.queries, self.answer, self.tv = [], [], (201, {"id": 9, "status": 2}), show({1: 5})
        self.ids = {1: [], 2: ["222"], 3: ["333"]}
        self.app = web.Application()
        self.app.router.add_route("*", "/api/v1/{path:.*}", self.handle)

    async def handle(self, r):
        path = r.match_info["path"]
        if r.headers.get("X-Api-Key") != "key":
            return web.json_response({"message": "no"}, status=403)
        if path == "search":
            self.queries.append(r.raw_path.split("query=")[1])
            return web.json_response({"results": [{"mediaType": "person", "id": 5}, {"mediaType": "movie", "id": 1, "title": "Film", "popularity": 1},
                                                  {"mediaType": "tv", "id": 2, "name": "Show", "popularity": 9}]})
        if path == "movie/1":
            return web.json_response(movie())
        if path == "tv/2":
            return web.json_response(self.tv)
        if path == "user":
            return web.json_response({"results": [{"id": n, "displayName": f"P{n}"} for n in self.ids]})
        if path.endswith("/quota"):
            return web.json_response({"movie": {"limit": 10, "remaining": 10}, "tv": {"limit": 5, "remaining": 5}})
        if path.endswith("/settings/notifications"):
            n = int(path.split("/")[1])
            if r.method == "POST":
                body = await r.json()
                assert body["pushoverSound"] == "kept"          # other settings must survive
                self.ids[n] = body["discordIds"]
            return web.json_response({"discordIds": self.ids[n], "pushoverSound": "kept"})
        if path.startswith("user/"):
            n = int(path.split("/")[1])
            return web.json_response({"id": n, "settings": {"discordIds": self.ids[n]}})
        if path == "request":
            await asyncio.sleep(0.05)
            self.posts.append((r.headers.get("X-API-User"), await r.json()))
            return web.json_response(self.answer[1], status=self.answer[0])
        raise AssertionError(path)


class Interaction:
    def __init__(self, user, **data):
        self.user, self.data, self.type, self.shown, self.deferred = SimpleNamespace(id=user), data, bot.discord.InteractionType.component, [], False
        self.response = self

    async def defer(self, **_):
        self.deferred = True

    async def edit_original_response(self, view):
        assert self.deferred
        self.shown.append(json.dumps(view.to_components(), ensure_ascii=False))


@pytest.fixture
def run(monkeypatch):
    """run(async function taking the stand-in Seerr) -> what was posted to #warnings"""
    def go(scenario):
        async def main():
            fake, warned = FakeSeerr(), []
            runner = web.AppRunner(fake.app)
            await runner.setup()
            site = web.TCPSite(runner, "127.0.0.1", 0)
            await site.start()
            real = bot.Seerr(f"http://127.0.0.1:{site._server.sockets[0].getsockname()[1]}", "key")
            async def warn(key, title, text):
                warned.append(title)
            monkeypatch.setattr(bot, "seerr", real)
            monkeypatch.setattr(bot, "warn", warn)
            monkeypatch.setattr(bot, "OWNER_ID", 111)
            try:
                await scenario(fake)
            finally:
                if real.http:
                    await real.http.close()
                await runner.cleanup()
            return warned
        return asyncio.run(main())
    return go


def test_request_is_made_as_that_person(run):
    async def scenario(fake):
        i = Interaction(222, custom_id="media:go:tv:2:3")
        await bot.on_interaction(i)
        assert fake.posts == [("2", {"mediaType": "tv", "mediaId": 2, "seasons": [3]})]
        assert "REQUESTED" in i.shown[-1] and "season 3" in i.shown[-1]
        await bot.on_interaction(owner := Interaction(111, custom_id="media:go:movie:1:"))
        assert fake.posts[-1] == ("1", {"mediaType": "movie", "mediaId": 1}) and "REQUESTED" in owner.shown[-1]
    assert run(scenario) == []


def test_pressing_twice_requests_once(run):
    async def scenario(fake):
        await asyncio.gather(*(bot.on_interaction(Interaction(222, custom_id="media:go:movie:1:")) for _ in range(3)))
        assert len(fake.posts) == 1 and not bot.busy
    assert run(scenario) == []


def test_someone_else_was_faster(run):
    async def scenario(fake):
        fake.tv = show({1: 5, 3: 3})
        i = Interaction(222, custom_id="media:go:tv:2:2,3")
        await bot.on_interaction(i)
        assert not fake.posts and "Request season 2" in i.shown[-1]
    assert run(scenario) == []


def test_unlinked_person_is_told_and_nothing_is_requested(run):
    async def scenario(fake):
        i = Interaction(999, custom_id="media:go:movie:1:")
        await bot.on_interaction(i)
        assert not fake.posts and "isn’t connected" in i.shown[-1]
    assert run(scenario) == ["Someone can’t request yet"]


@pytest.mark.parametrize("answer, expected, warned", [
    ((403, {"message": "Movie Quota exceeded."}), "Quota exceeded", []),
    ((409, {"message": "exists"}), "Film", []),
    ((201, {"id": 1, "status": 1}), "has to say yes first", []),
    ((500, {"message": "boom"}), "That didn’t work", ["A request in Discord failed"])])
def test_seerrs_answers(run, answer, expected, warned):
    async def scenario(fake):
        fake.answer = answer
        i = Interaction(222, custom_id="media:go:movie:1:")
        await bot.on_interaction(i)
        assert expected in i.shown[-1] and not bot.busy
    assert run(scenario) == warned


def test_search(run):
    async def scenario(fake):
        found = await bot.ac_request(None, "it's: a & b/50%+")
        assert [c.value for c in found] == ["tv:2", "movie:1"]           # better known first, no people
        assert fake.queries == ["it%27s%3A%20a%20%26%20b%2F50%25%2B"]
        i = Interaction(222)
        await i.defer()
        await bot.show_request(i, "film")
        assert "Which one?" in i.shown[-1]
        await bot.show_request(i, "movie:1")
        assert "media:go:movie:1:" in i.shown[-1]
        await bot.on_interaction(pick := Interaction(222, custom_id="media:pick", values=["tv:2"]))
        await bot.on_interaction(menu := Interaction(222, custom_id="media:seasons:tv:2", values=["3"]))
        assert "media:go:tv:2:2,3" in pick.shown[-1] and "media:go:tv:2:3" in menu.shown[-1]
    assert run(scenario) == []


def test_link(run):
    async def scenario(fake):
        await bot.seerr.link(1, 222)            # moves from account 2 to account 1
        assert fake.ids == {1: ["222"], 2: [], 3: ["333"]}
        assert await bot.seerr.person(222) == 1
        i = Interaction(222)
        await bot.cmd_link.callback(i, SimpleNamespace(id=5, bot=False), "3")
        assert "Only the owner" in i.shown[-1] and fake.ids[3] == ["333"]
        await bot.cmd_link.callback(owner := Interaction(111), SimpleNamespace(id=5, bot=False), "3")
        assert "Connected" in owner.shown[-1] and fake.ids[3] == ["5"]
    assert run(scenario) == []


def test_other_components_are_left_alone(run):
    async def scenario(fake):
        i = Interaction(222, custom_id="book:approve:1")
        await bot.on_interaction(i)
        assert not i.deferred
    assert run(scenario) == []

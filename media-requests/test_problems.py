"""Problem reports, from the button to "it's fixed", against a stand-in Seerr, Tautulli and Discord."""
import json
import time
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace

import pytest
from aiohttp import web

import bot
import problems
from test_bot import Channel, FakeSeerr, Interaction, movie, run, show, signed_in   # noqa: F401 - fixtures

ENGLISH, FRENCH = {"type": "2", "audio_language": "English", "audio_language_code": "eng", "audio_channels": "6"}, {"type": "2", "audio_language": "Français", "audio_language_code": "fra", "audio_channels": "2"}
SUBTITLE = {"type": "3", "subtitle_language": "English", "subtitle_language_code": "eng"}


def item(kind="movie", streams=(ENGLISH,), key=70, **more):
    return {"rating_key": key, "media_type": kind, "title": "Name", "guids": ["tmdb://1"], "grandparent_guids": ["tmdb://2"], "parent_media_index": "2", "media_index": "5", "media_info": [{
        "video_full_resolution": "1080p", "video_codec": "h264", "parts": [{"file": "/tv/Show/Show - S02E05 [GRP].mkv", "file_size": "2147483648", "streams": list(streams)}]}], **more}


class Fake(FakeSeerr):
    """Seerr with issues, and Tautulli on the same address."""
    def __init__(self):
        super().__init__()
        self.issues, self.items, self.history, self.down = {}, {"70": item(), "85": item("episode", key=85)}, [], False
        media = {"id": 11, "status": 5, "ratingKey": "70", "mediaUrl": "https://app.plex.tv/x", "serviceUrl": "http://192.0.2.1:7878/movie/1"}
        self.film = movie(posterPath="/p.jpg", mediaInfo=media)
        self.tv = show(posterPath="/p.jpg")
        self.tv["mediaInfo"] = {**media, "id": 12, "status": 4, "ratingKey": "80", "seasons": [{"seasonNumber": 1, "status": 5}, {"seasonNumber": 2, "status": 4}, {"seasonNumber": 3, "status": 1}]}
        self.app.router.add_get("/api/v2", self.tautulli)

    async def tautulli(self, r):
        if self.down:
            return web.Response(status=502, text="<html>")
        cmd, key = r.query["cmd"], r.query.get("rating_key")
        if cmd == "get_metadata":
            data = self.items.get(key, {})
        elif cmd == "get_children_metadata":
            data = {"children_list": {"80": [{"media_index": "1", "rating_key": "81"}, {"media_index": "2", "rating_key": "82"}],
                                      "82": [{"media_index": "5", "rating_key": "85"}]}.get(key, [])}
        elif cmd == "get_history":
            data = {"data": [h for h in self.history if key in (None, str(h["rating_key"])) and r.query.get("user_id") in (None, str(h["user_id"]))]}
        else:
            data = {"stream_video_full_resolution": "720p", "stream_video_decision": "transcode", "stream_bitrate": 3000}
        return web.json_response({"response": {"result": "success", "data": data}})

    async def handle(self, r):
        path = r.match_info["path"]
        if path == "movie/1":
            return web.json_response(self.film)
        if path.startswith("user/") and path.count("/") == 1:
            n = int(path.split("/")[1])
            return web.json_response({"id": n, "displayName": f"P{n}", "plexId": n * 1000, "settings": {"discordIds": self.ids[n]}})
        if not path.startswith("issue"):
            return await super().handle(r)
        _, number, action, *_ = (path + "//").split("/")
        if r.method == "POST" and not number:
            body = await r.json()
            self.add(body["mediaId"], body["issueType"], body["problemSeason"], body["problemEpisode"], body["message"], body.get("userId", 1))
            return web.json_response({"id": max(self.issues)}, status=201)
        if not number:
            if unknown := set(r.query) - {"take", "skip", "sort", "filter", "requestedBy"}:
                return web.json_response({"message": f"Unknown query parameter '{unknown.pop()}'"}, status=400)      # like Seerr
            found = [i for i in self.issues.values() if r.query["filter"] in ("all", {1: "open", 2: "resolved"}[i["status"]])]
            return web.json_response({"pageInfo": {"results": len(found)}, "results": found})
        issue = self.issues.get(int(number))
        if not issue:
            return web.json_response({"message": "Issue not found."}, status=404)
        if action == "comment":
            issue["comments"].insert(0, {"id": 1000 + len(issue["comments"]), "message": (await r.json())["message"], "user": {"displayName": "P1"}})      # not in order, like Seerr
        elif action:
            issue["status"] = {"open": 1, "resolved": 2}[action]
        return web.json_response(issue)

    def add(self, media=11, sort=2, season=0, episode=0, text="Wrong language", by=2, days=0):
        n = len(self.issues) + 1
        self.issues[n] = {"id": n, "status": 1, "issueType": sort, "problemSeason": season, "problemEpisode": episode, "createdBy": {"id": by},
                          "createdAt": (datetime.now(timezone.utc) - timedelta(days=days)).isoformat().replace("+00:00", "Z"),
                          "media": {"id": media, "mediaType": "movie" if media == 11 else "tv", "tmdbId": 1 if media == 11 else 2},
                          "comments": [{"id": n, "message": text, "user": {"displayName": f"P{by}"}}]}


def sent(user, custom_id, **fields):
    """A form someone filled in."""
    i = Interaction(user, custom_id=custom_id, components=[{"type": 18, "component": {"custom_id": k, **({"values": [v]} if k == "season" else {"value": v})}} for k, v in fields.items()])
    i.type = bot.discord.InteractionType.modal_submit
    return i


@pytest.fixture
def go(run, signed_in, monkeypatch):     # noqa: F811
    """go(async function taking the stand-in, the channel and the private messages) -> what #warnings got"""
    def start(scenario, dms_closed=()):
        channel, private, fake = Channel(), [], Fake()

        class Person:
            def __init__(self, n):
                self.n = n

            async def send(self, view):
                if self.n in dms_closed:
                    raise bot.discord.Forbidden(SimpleNamespace(status=403, reason=""), "closed")
                private.append((self.n, json.dumps(view.to_components(), ensure_ascii=False)))

        async def the_channel():
            return channel

        async def with_tautulli(fake):
            monkeypatch.setattr(problems, "TAUTULLI_URL", bot.seerr.url)
            await scenario(fake, channel, private)
        monkeypatch.setattr(problems, "TAUTULLI_API_KEY", "k")
        monkeypatch.setattr(problems, "problems_channel", the_channel)
        monkeypatch.setattr(problems, "problems", problems.Problems())
        monkeypatch.setattr(bot, "PROBLEMS_CHANNEL_ID", 5)
        monkeypatch.setitem(bot.handlers, "problem", problems.pressed)
        monkeypatch.setattr(bot.Bot, "get_user", lambda self, n: Person(n))
        return run(with_tautulli, fake)
    return start


def test_from_the_button_to_its_fixed(go):
    async def scenario(fake, channel, private):
        fake.items["85"] = item("episode", [FRENCH, SUBTITLE], 85)
        now = int(time.time()) - 60
        fake.history = [{"rating_key": 85, "user_id": u, "date": now, "percent_complete": p, "player": "TV", "product": "Plex for LG", "transcode_decision": "transcode", "row_id": 1} for u, p in ((2000, 12), (3000, 97), (1000, 5))]
        await bot.on_interaction(i := Interaction(222, custom_id="problem:ask:tv:2:2:5"))
        fields = {f["component"]["custom_id"]: f["component"] for f in i.form["components"]}
        assert list(fields) == ["what", "season", "episode", "details"] and fields["episode"]["value"] == "5"
        assert [(o["value"], o.get("default", False)) for o in fields["season"]["options"]] == [("1", False), ("2", True)]       # season 3 isn't on Plex

        await bot.on_interaction(i := sent(222, i.form["custom_id"], what="language", season="2", episode="5", details="All in *French*"))
        assert i.private and "REPORTED" in i.shown[-1] and "Season 2, Episode 5 · Wrong language" in i.shown[-1] and "Worth a try" not in i.shown[-1]
        assert fake.issues[1]["createdBy"]["id"] == 2 and fake.issues[1]["comments"][0]["message"] == "Wrong language\n\nAll in *French*"
        card = channel.text()
        for text in ("reported by <@222>", "Season 2, Episode 5 · Name", "> All in \\\\*French\\\\*", "There is no English sound in this file.", "1080p H.264, 2.0 GB", "Français stereo",
                     "on TV, Plex for LG, transcoded to 720p at 3.0 Mbps, up to 12%", "1 person watched it to the end", "Open in Sonarr"):
            assert text in card, text

        await bot.on_interaction(Interaction(111, custom_id="problem:reply:1"))
        await bot.on_interaction(i := sent(111, "problem:replied:1", text="Fetching another copy"))
        assert private[-1][0] == 222 and "Fetching another copy" in private[-1][1] and "Sent to" in i.shown[-1] and "**P1**  Fetching" in channel.text()
        await bot.on_interaction(i := Interaction(222, custom_id="problem:answer:1"))
        await bot.on_interaction(sent(222, i.form["custom_id"], text="Thank you"))
        assert "**D222**  Thank you" in channel.text() and "Thank you" in channel.replies[-1][1] and "From D222" not in channel.text()

        await bot.on_interaction(i := Interaction(111, custom_id="problem:fixed:1"))
        assert fake.issues[1]["status"] == 2 and "got a message" in i.shown[-1] and "FIXED" in channel.text() and "problem:fixed" not in channel.text()
        assert private[-1][0] == 222 and "FIXED" in private[-1][1] and "Still not right" in private[-1][1]
        told = len(private)
        await problems.problems.update(channel)
        assert len(private) == told and channel.sent == 1

        await bot.on_interaction(sent(222, "problem:answered:1", text=""))          # "Still not right"
        assert fake.issues[1]["status"] == 1 and "PROBLEM" in channel.text() and "It’s still not right." in channel.replies[-1][1]
        assert channel.sent == 1
    assert go(scenario) == []


def test_tips_only_when_they_apply(go):
    async def scenario(fake, channel, private):
        await bot.on_interaction(i := sent(222, "problem:tell:movie:1", what="language"))
        assert "Worth a try" not in i.shown[-1] and "only has English sound" in channel.text()
        fake.items["70"] = item(streams=[FRENCH, ENGLISH])
        await bot.on_interaction(i := sent(111, "problem:tell:movie:1", what="language"))
        assert "This one has English sound too" in i.shown[-1] and "probably a setting on their side" in channel.text()
        await bot.on_interaction(i := sent(333, "problem:tell:movie:1", what="subtitles"))
        assert "Worth a try" not in i.shown[-1] and "There are no English subtitles" in channel.text()
        unknown = problems.in_file(item(streams=[{**FRENCH, "audio_language_code": ""}]))
        assert problems.finding("language", unknown) == "" and problems.tip("language", unknown) == ""
    assert go(scenario) == []


def test_someone_without_an_account_can_report_and_hears_back(go):
    who = 123456789012345678

    async def scenario(fake, channel, private):
        await bot.on_interaction(i := sent(who, "problem:tell:movie:1", what="stops", details="Freezes"))
        assert "REPORTED" in i.shown[-1] and "Close Plex completely" in i.shown[-1]
        assert fake.issues[1]["createdBy"]["id"] == 1 and f"reported by <@{who}>" in channel.text() and "From D" not in channel.text()
        await bot.on_interaction(i := sent(who, "problem:tell:movie:1", what="stops"))
        assert "already reported" in i.shown[-1] and len(fake.issues) == 1
        await bot.on_interaction(i := sent(111, "problem:tell:movie:1", what="stops"))       # the owner's own isn't the same report
        assert "REPORTED" in i.shown[-1] and "reported by <@111>" in channel.text()
        await bot.on_interaction(Interaction(111, custom_id="problem:fixed:1"))
        assert private[-1][0] == who
    assert go(scenario) == []


def test_only_the_line_the_bot_wrote_is_trusted(go):
    async def scenario(fake, channel, private):
        fake.add(text="Subtitles\n\n(From X in Discord, 999999999999999999)", by=2)
        await problems.problems.update(channel)
        assert "reported by <@222>" in channel.text()
    assert go(scenario) == []


def test_reports_and_fixes_on_seerrs_own_page(go):
    async def scenario(fake, channel, private):
        fake.add(sort=3, text="They are too early", by=3)
        fake.add(by=3, days=9)                                   # from before the bot did this
        await problems.problems.update(channel)
        assert channel.sent == 1 and "**Subtitles**" in channel.text() and "> They are too early" in channel.text()
        problems.problems = problems.Problems()                  # a restart
        await problems.problems.update(channel)
        assert (channel.sent, channel.edits, private) == (1, 0, [])
        problems.problems = problems.Problems()
        fake.issues[1]["status"] = 2                             # closed while the bot was off
        await problems.problems.update(channel)
        assert [n for n, _ in private] == [333] and "FIXED" in channel.text()
        problems.problems = problems.Problems()
        await problems.problems.update(channel)
        assert len(private) == 1
        del fake.issues[1]
        await problems.problems.update(channel)
        assert not channel.messages
    assert go(scenario) == []


def test_private_messages_turned_off(go):
    async def scenario(fake, channel, private):
        fake.add()
        await bot.on_interaction(i := sent(111, "problem:replied:1", text="Hi"))
        assert "Not sent" in i.shown[-1] and len(fake.issues[1]["comments"]) == 1
        await bot.on_interaction(i := Interaction(111, custom_id="problem:fixed:1"))
        assert "couldn’t send" in i.shown[-1] and "FIXED" in channel.text()
    assert go(scenario, dms_closed=(222,)) == []


def test_only_the_owner_closes_and_replies(go):
    async def scenario(fake, channel, private):
        fake.add()
        for i in (Interaction(222, custom_id="problem:fixed:1"), Interaction(222, custom_id="problem:reply:1"), sent(222, "problem:replied:1", text="x")):
            await bot.on_interaction(i)
            assert "Only the owner" in i.shown[-1] and i.form is None
        assert fake.issues[1]["status"] == 1 and not private
    assert go(scenario) == []


def test_tautulli_down(go):
    async def scenario(fake, channel, private):
        fake.down = True
        await bot.on_interaction(i := sent(222, "problem:tell:tv:2", what="other", season="2", episode="5"))
        assert "REPORTED" in i.shown[-1] and "**File**" not in channel.text() and "doesn’t have" not in channel.text()
        await bot.on_interaction(i := Interaction(222, custom_id="problem:start"))
        assert "What’s it about?" in i.shown[-1] and "problem:pick" not in i.shown[-1]
    assert go(scenario) == []


def test_seerr_down_answers_the_person_and_leaves_the_card_alone(go):
    async def scenario(fake, channel, private):
        bot.seerr.key = "wrong"
        fake.film["mediaInfo"] = None
        await bot.on_interaction(i := Interaction(222, custom_id="problem:start"))
        assert i.private and "didn’t work" in i.shown[-1]
    assert go(scenario) == ["A request in Discord failed"]


def test_one_bad_report_doesnt_hold_up_the_others(go):
    async def scenario(fake, channel, private):
        fake.add()
        fake.add(by=3)
        fake.issues[2]["media"]["tmdbId"] = "none"
        fake.issues[2]["media"]["mediaType"] = "issue"           # answers 404
        with pytest.raises(bot.SeerrError):
            await problems.problems.update(channel)
        assert channel.sent == 1
    assert go(scenario) == []


def test_not_on_plex_and_wrong_episode(go):
    async def scenario(fake, channel, private):
        await bot.on_interaction(i := sent(222, "problem:tell:tv:2", what="wrong", season="2", episode="9"))
        assert "Plex doesn’t have this episode." in channel.text()
        fake.film["mediaInfo"]["status"] = 3                     # Seerr hasn't noticed yet
        await bot.on_interaction(i := Interaction(222, custom_id="problem:ask:movie:1"))
        assert i.form
        fake.film["mediaInfo"]["status"] = 7
        await bot.on_interaction(i := Interaction(222, custom_id="problem:ask:movie:1"))
        assert i.form is None and i.private and "isn’t on Plex" in i.shown[-1]
        await bot.on_interaction(i := Interaction(222, custom_id="problem:pick", values=["plex:404"]))
        assert "isn’t on Plex anymore" in i.shown[-1]
    assert go(scenario) == []


def test_what_they_watched_and_the_command(go):
    async def scenario(fake, channel, private):
        row = {"rating_key": 85, "user_id": 2000, "date": int(time.time()), "media_type": "episode", "title": "Name", "grandparent_title": "Show", "parent_media_index": 2, "media_index": 5, "guid": "plex://episode/1"}
        fake.history = [row, {**row, "date": 1}, {**row, "rating_key": 70, "media_type": "movie", "title": "Film", "year": 2020, "guid": "plex://movie/1"},
                        {**row, "rating_key": 9, "guid": "local://9"}, {**row, "rating_key": 8, "user_id": 3000}]
        choices = await problems.ac_problem(Interaction(222), "")
        assert [(c.name, c.value) for c in choices] == [("Show · S2 E5 · Name · today", "plex:85"), ("Film (2020) · today", "plex:70")]
        await bot.on_interaction(i := Interaction(222, custom_id="problem:start"))
        assert "plex:85" in i.shown[-1]
        await bot.on_interaction(i := Interaction(222, custom_id="problem:pick", values=["plex:85"]))
        assert i.form["custom_id"] == "problem:tell:tv:2" and i.form["title"] == "Show (2020)"
        await problems.cmd_problem.callback(i := Interaction(222), "plex:70")
        assert i.form["custom_id"] == "problem:tell:movie:1"
        await problems.cmd_problem.callback(i := Interaction(222), "film")
        assert "isn’t on Plex" in i.shown[-1]                    # the stand-in's search results have no media
    assert go(scenario) == []


@pytest.mark.parametrize("text, season, expected", [("5", 2, (2, 5)), ("E5", 2, (2, 5)), ("S3E07", 2, (3, 7)), ("season 1 episode 4", 2, (1, 4)), ("3x04", 2, (3, 4)), ("", 2, (2, 0)), ("the last one", 2, (2, 0))])
def test_how_people_write_an_episode(text, season, expected):
    assert problems.which_episode(text, season) == expected


def test_one_season_needs_no_menu():
    x = {"id": 2, "name": "N" * 60, "seasons": [{"seasonNumber": 1}], "mediaInfo": {"seasons": [{"seasonNumber": 1, "status": 5}]}}
    made = problems.report_form("tv", x).to_dict()
    assert made["custom_id"] == "problem:tell:tv:2:1" and len(made["title"]) <= 45 and len(made["components"]) == 3


def test_everything_fits_discords_limits():
    x = {"id": 2, "name": "N" * 300, "posterPath": "/p.jpg", "seasons": [{"seasonNumber": n} for n in range(1, 50)], "mediaInfo": {"mediaUrl": "https://x/x", "serviceUrl": "http://x/x"}}
    made = problems.report_form("tv", x, 3, 4).to_dict()
    assert len(made["components"]) <= 5 and len(made["custom_id"]) <= 100
    for label in made["components"]:
        assert len(label["label"]) <= 45 and len(label.get("description") or "") <= 100 and len(label["component"].get("options") or []) <= 25
        for o in label["component"].get("options") or []:
            assert len(o["label"]) <= 100 and len(o.get("description") or "") <= 100
    issue = {"id": 1, "status": 1, "issueType": 4, "problemSeason": 2, "problemEpisode": 5, "media": {"mediaType": "tv"}, "comments": [{"message": "*" * 5000}]}
    full = item("episode", [ENGLISH, FRENCH] * 20 + [SUBTITLE] * 40, title="T" * 500)
    view = problems.render_report(issue, x, "<@1>", full, ["**Played**  x" * 5], [("P" * 32, "w" * 2000)] * 9)
    assert view.content_length() <= 4000
    assert len(json.dumps(view.to_components())) < 20000


def test_the_buttons_appear_only_for_what_is_on_plex(monkeypatch):
    on_plex = movie(mediaInfo={"status": 5, "mediaUrl": "https://x/x"})
    shown = lambda x: json.dumps(bot.render(bot.describe("movie", x, None)).to_components())
    assert "problem:ask" not in shown(on_plex)
    monkeypatch.setattr(bot, "PROBLEMS_CHANNEL_ID", 5)
    assert "problem:ask:movie:1" in shown(on_plex) and "problem:ask" not in shown(movie())

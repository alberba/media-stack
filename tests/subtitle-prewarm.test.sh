#!/usr/bin/env bash
# Tests for the extras Profile's subtitle-prewarm: its nightly window, which subtitle it
# asks for, and the requests it sends to a fake Jellyfin. Needs python3.
# Usage: tests/subtitle-prewarm.test.sh
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"

PYTHONPATH="$REPO/stacks/extras/subtitle-prewarm" python3 -B - <<'EOF'
import datetime
import http.server
import json
import os
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse

import main

main.HEARTBEAT = os.path.join(tempfile.mkdtemp(), "alive")
WINDOW = main.parse_window("03:00-07:00")
NIGHT = datetime.datetime(2026, 11, 30, 3, 30)


def at(hour, minute=0, day=30):
    return datetime.datetime(2026, 11, day, hour, minute)


def source(id_, *streams, etag="e1", path="/data/media/x.mkv"):
    return {"Id": id_, "ETag": etag, "Path": path, "MediaStreams": list(streams)}


def sub(index, codec="subrip", external=False, text=True):
    return {"Type": "Subtitle", "Index": index, "Codec": codec, "IsExternal": external, "IsTextSubtitleStream": text}


VIDEO = {"Type": "Video", "Index": 0, "Codec": "hevc"}


class FakeClient:
    def __init__(self, items, playing=None, fail=()):
        self._items = items
        self.playing = list(playing or [])
        self.fail = set(fail)
        self.fetched = []

    def items(self):
        yield from self._items

    def someone_is_playing(self):
        return self.playing.pop(0) if self.playing else False

    def fetch_subtitle(self, item_id, source_id, index, fmt):
        if item_id in self.fail:
            raise urllib.error.HTTPError("u", 500, "boom", {}, None)
        self.fetched.append((item_id, source_id, index, fmt))


class Config(unittest.TestCase):
    def test_defaults(self):
        config = main.load_config({})
        self.assertEqual(config["url"], "http://jellyfin:8096")
        self.assertEqual(config["api_key"], "")
        self.assertEqual(config["window"], (datetime.time(3), datetime.time(7)))

    def test_trailing_slash_is_dropped(self):
        self.assertEqual(main.load_config({"JELLYFIN_URL": "http://jf:8096/"})["url"], "http://jf:8096")

    def test_a_bad_window_fails_loudly(self):
        for bad in ("3am", "03:00", "07:00-07:00", "25:00-07:00"):
            with self.assertRaises(ValueError, msg=bad):
                main.parse_window(bad)


class Window(unittest.TestCase):
    def test_same_day_window(self):
        self.assertEqual(main.window_start(at(3), WINDOW), at(3))
        self.assertEqual(main.window_start(at(6, 59), WINDOW), at(3))
        self.assertIsNone(main.window_start(at(7), WINDOW))
        self.assertIsNone(main.window_start(at(2, 59), WINDOW))

    def test_window_across_midnight_belongs_to_the_night_it_opened(self):
        window = main.parse_window("23:00-06:00")
        self.assertEqual(main.window_start(at(23, 30, day=29), window), at(23, day=29))
        self.assertEqual(main.window_start(at(2, day=30), window), at(23, day=29))
        self.assertIsNone(main.window_start(at(12), window))


class WhichSubtitle(unittest.TestCase):
    def test_first_embedded_text_subtitle(self):
        self.assertEqual(main.subtitle_to_request(source("s", VIDEO, sub(2), sub(3))), (2, "srt"))

    def test_skips_external_and_image_subtitles(self):
        s = source("s", VIDEO, sub(2, external=True), sub(3, codec="PGSSUB", text=False), sub(4, codec="ass"))
        self.assertEqual(main.subtitle_to_request(s), (4, "ass"))

    def test_nothing_to_extract(self):
        self.assertIsNone(main.subtitle_to_request(source("s", VIDEO, sub(2, external=True))))
        self.assertIsNone(main.subtitle_to_request({"Id": "s"}))


class RunNight(unittest.TestCase):
    def run_night(self, client, done=None, times=None, sleeps=None):
        clock = iter(times) if times else None
        return main.run_night(client, WINDOW, set() if done is None else done,
                              now=(lambda: next(clock)) if clock else (lambda: NIGHT),
                              sleep=(sleeps.append if sleeps is not None else lambda _: None))

    def test_asks_once_per_file_and_remembers_it(self):
        items = [{"Id": "a", "Name": "A", "MediaSources": [source("sa", VIDEO, sub(2))]},
                 {"Id": "b", "Name": "B", "MediaSources": [source("sb", VIDEO)]}]
        client, done = FakeClient(items), set()
        self.assertTrue(self.run_night(client, done))
        self.assertEqual(client.fetched, [("a", "sa", 2, "srt")])
        self.assertEqual(done, {"sa:e1", "sb:e1"})
        client.fetched.clear()
        self.assertTrue(self.run_night(client, done))
        self.assertEqual(client.fetched, [], "a second night asked again about unchanged files")

    def test_a_replaced_file_is_asked_about_again(self):
        done = {"sa:old"}
        client = FakeClient([{"Id": "a", "MediaSources": [source("sa", sub(2), etag="new")]}])
        self.run_night(client, done)
        self.assertEqual(len(client.fetched), 1)

    def test_stops_when_the_window_closes(self):
        items = [{"Id": i, "MediaSources": [source("s" + i, sub(2))]} for i in "abc"]
        client = FakeClient(items)
        self.assertFalse(self.run_night(client, times=[at(6, 50), at(7, 1)]))
        self.assertEqual([f[0] for f in client.fetched], ["a"])

    def test_waits_while_someone_is_watching(self):
        client, sleeps = FakeClient([{"Id": "a", "MediaSources": [source("sa", sub(2))]}], playing=[True, True, False]), []
        self.assertTrue(self.run_night(client, sleeps=sleeps))
        self.assertEqual(sleeps, [main.BUSY_WAIT, main.BUSY_WAIT])
        self.assertEqual(len(client.fetched), 1)

    def test_a_failed_file_does_not_stop_the_night_and_is_retried_later(self):
        items = [{"Id": "a", "MediaSources": [source("sa", sub(2))]}, {"Id": "b", "MediaSources": [source("sb", sub(2))]}]
        client, done = FakeClient(items, fail={"a"}), set()
        self.assertTrue(self.run_night(client, done))
        self.assertEqual([f[0] for f in client.fetched], ["b"])
        self.assertNotIn("sa:e1", done)

    def test_jellyfin_down_ends_the_night_without_crashing(self):
        class Down(FakeClient):
            def items(self):
                raise urllib.error.URLError("refused")
        self.assertFalse(self.run_night(Down([])))


class FakeJellyfin(http.server.BaseHTTPRequestHandler):
    requests = []

    def log_message(self, *args):
        pass

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        query = dict(urllib.parse.parse_qsl(url.query))
        FakeJellyfin.requests.append((url.path, query, self.headers.get("Authorization")))
        if url.path == "/Sessions":
            body = json.dumps([{"Id": "x"}]).encode()
        elif url.path == "/Items":
            start, limit = int(query["StartIndex"]), int(query["Limit"])
            items = [{"Id": f"i{n}", "MediaSources": [source(f"s{n}", VIDEO, sub(3))]} for n in range(3)]
            body = json.dumps({"Items": items[start:start + limit], "TotalRecordCount": 3}).encode()
        elif url.path.startswith("/Videos/"):
            body = b"1\n00:00:01,000 --> 00:00:02,000\nhi\n"
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class AgainstAFakeJellyfin(unittest.TestCase):
    def test_requests_carry_the_key_and_ask_for_each_file(self):
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeJellyfin)
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(server.shutdown)
        main.PAGE_SIZE = 2
        client = main.Jellyfin(f"http://127.0.0.1:{server.server_port}", "k3y")
        self.assertTrue(main.run_night(client, WINDOW, set(), now=lambda: NIGHT))
        paths = [r[0] for r in FakeJellyfin.requests]
        self.assertEqual(paths.count("/Items"), 2, "did not page through the library")
        self.assertEqual([p for p in paths if p.startswith("/Videos/")],
                         [f"/Videos/i{n}/s{n}/Subtitles/3/Stream.srt" for n in range(3)])
        self.assertTrue(all(r[2] == 'MediaBrowser Token="k3y"' for r in FakeJellyfin.requests))
        items_query = next(r[1] for r in FakeJellyfin.requests if r[0] == "/Items")
        self.assertEqual((items_query["SortBy"], items_query["SortOrder"]), ("DateCreated", "Descending"))
        self.assertTrue(os.path.exists(main.HEARTBEAT), "no heartbeat while working")


unittest.main(argv=["subtitle-prewarm"], verbosity=2)
EOF

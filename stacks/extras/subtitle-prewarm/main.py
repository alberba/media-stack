"""Extracts the embedded subtitles of Jellyfin's library at night.

A Viewer who turns on an embedded subtitle waits while Jellyfin reads the whole file to
pull every subtitle track out of it (about 40 s for a 9 GB episode); playback stalls
meanwhile. Jellyfin keeps the result in its App data, so it only happens the first time.
This service asks Jellyfin for one subtitle of each movie and episode during a nightly
window, so that first time happens with nobody watching.

It only reads: Jellyfin does the extraction, and writes nothing next to the media, so
seeding files are untouched. Jellyfin checks its own cache, so a file replaced later is
extracted again. Newest items first; it pauses while anyone is playing something and
stops starting new items when the window closes, carrying on the next night.

Settings, from .env:
  JELLYFIN_API_KEY         an API key (Jellyfin > Dashboard > API Keys). Empty: idle.
  JELLYFIN_URL             default http://jellyfin:8096
  SUBTITLE_PREWARM_WINDOW  local hours it may work in, default 03:00-07:00
"""

import datetime
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

HEARTBEAT = "/tmp/alive"
PAGE_SIZE = 100
# Jellyfin gives up on an extraction after 30 minutes by default.
EXTRACTION_TIMEOUT = 35 * 60
BUSY_WAIT = 10 * 60
IDLE_WAIT = 5 * 60
# Format to ask for each text codec; any text format triggers the full extraction.
FORMATS = {"subrip": "srt", "srt": "srt", "ass": "ass", "ssa": "ssa", "webvtt": "vtt", "vtt": "vtt"}


def log(message):
    print(f"{datetime.datetime.now():%Y-%m-%d %H:%M:%S} {message}", flush=True)


def beat():
    """Proves to the healthcheck that the loop is alive; it allows an hour between beats."""
    with open(HEARTBEAT, "w"):
        pass


def parse_window(text):
    """'03:00-07:00' -> (time(3), time(7)). The end may be past midnight: '23:00-06:00'."""
    try:
        start, end = (datetime.time.fromisoformat(part.strip()) for part in text.split("-"))
    except ValueError:
        raise ValueError(f"SUBTITLE_PREWARM_WINDOW must look like 03:00-07:00, got {text!r}") from None
    if start == end:
        raise ValueError("SUBTITLE_PREWARM_WINDOW must not start and end at the same time")
    return start, end


def load_config(env):
    return {
        "url": (env.get("JELLYFIN_URL") or "http://jellyfin:8096").rstrip("/"),
        "api_key": env.get("JELLYFIN_API_KEY") or "",
        "window": parse_window(env.get("SUBTITLE_PREWARM_WINDOW") or "03:00-07:00"),
    }


def window_start(now, window):
    """When the window containing `now` opened, or None when `now` is outside it."""
    start, end = window
    today = datetime.datetime.combine(now.date(), start)
    if start < end:
        return today if start <= now.time() < end else None
    if now.time() >= start:
        return today
    if now.time() < end:
        return today - datetime.timedelta(days=1)
    return None


def subtitle_to_request(source):
    """(index, format) of the first embedded text subtitle of a media source, or None.

    Asking for one makes Jellyfin extract all of them. External files and image
    subtitles (PGS, VobSub) need no extraction to be shown, so they are skipped."""
    for stream in source.get("MediaStreams") or []:
        if stream.get("Type") == "Subtitle" and not stream.get("IsExternal") and stream.get("IsTextSubtitleStream"):
            return stream["Index"], FORMATS.get((stream.get("Codec") or "").lower(), "srt")
    return None


class Jellyfin:
    def __init__(self, url, api_key):
        self.url = url
        self.headers = {"Authorization": f'MediaBrowser Token="{api_key}"'}

    def _open(self, path, params=None, timeout=60):
        query = f"?{urllib.parse.urlencode(params)}" if params else ""
        request = urllib.request.Request(self.url + path + query, headers=self.headers)
        return urllib.request.urlopen(request, timeout=timeout)

    def get_json(self, path, params=None):
        with self._open(path, params) as response:
            return json.load(response)

    def someone_is_playing(self):
        sessions = self.get_json("/Sessions", {"activeWithinSeconds": 600})
        return any(session.get("NowPlayingItem") for session in sessions)

    def items(self):
        """Movies and episodes with their media sources, newest first."""
        start = 0
        while True:
            page = self.get_json("/Items", {
                "Recursive": "true", "IncludeItemTypes": "Movie,Episode", "Fields": "MediaSources",
                "SortBy": "DateCreated", "SortOrder": "Descending",
                "EnableImages": "false", "EnableUserData": "false",
                "StartIndex": start, "Limit": PAGE_SIZE,
            })
            items = page.get("Items") or []
            yield from items
            start += len(items)
            if not items or start >= page.get("TotalRecordCount", 0):
                return

    def fetch_subtitle(self, item_id, source_id, index, fmt):
        """Returns once Jellyfin has extracted the file's subtitles (or had them cached)."""
        path = f"/Videos/{item_id}/{urllib.parse.quote(source_id)}/Subtitles/{index}/Stream.{fmt}"
        with self._open(path, timeout=EXTRACTION_TIMEOUT) as response:
            while response.read(65536):
                pass


def run_night(client, window, done, now=datetime.datetime.now, sleep=time.sleep):
    """Works through the library until it is done or the window closes.

    `done` remembers the media sources already handled (id and ETag, which changes
    when the file does), so later nights only ask about new or replaced files.
    Returns True when the whole library was gone through."""
    counts = {"extracted": 0, "failed": 0}
    try:
        for item in client.items():
            for source in item.get("MediaSources") or []:
                beat()
                key = f"{source.get('Id')}:{source.get('ETag')}"
                if key in done:
                    continue
                request = subtitle_to_request(source)
                if request is None:
                    done.add(key)
                    continue
                while True:
                    if window_start(now(), window) is None:
                        log(f"window closed: {counts['extracted']} extracted, {counts['failed']} failed; carrying on next night")
                        return False
                    if not client.someone_is_playing():
                        break
                    log("someone is watching; waiting")
                    sleep(BUSY_WAIT)
                    beat()
                began = time.monotonic()
                try:
                    client.fetch_subtitle(item["Id"], source["Id"], *request)
                except (urllib.error.HTTPError, TimeoutError) as error:
                    counts["failed"] += 1
                    log(f"failed: {item.get('Name')} ({source.get('Path')}): {error}")
                    continue
                done.add(key)
                seconds = time.monotonic() - began
                if seconds >= 1:
                    counts["extracted"] += 1
                    log(f"extracted in {seconds:.0f}s: {source.get('Path')}")
    except (urllib.error.URLError, OSError) as error:
        log(f"cannot reach Jellyfin: {error}; trying again later")
        return False
    log(f"library done: {counts['extracted']} extracted, {counts['failed']} failed")
    return True


def main():
    config = load_config(os.environ)
    if not config["api_key"]:
        log("JELLYFIN_API_KEY is empty: nothing to do. Create one in Jellyfin > Dashboard > API Keys.")
    client = Jellyfin(config["url"], config["api_key"])
    done = set()
    finished_window = None
    while True:
        beat()
        opened = window_start(datetime.datetime.now(), config["window"])
        if config["api_key"] and opened and opened != finished_window:
            if run_night(client, config["window"], done):
                finished_window = opened
        time.sleep(IDLE_WAIT)


if __name__ == "__main__":
    main()

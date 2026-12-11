"""Use OpenPlaud's read-only calendar matcher for an App recording interval."""
import datetime
import json
import os
from pathlib import Path
import runpy
import sys
from types import SimpleNamespace

KEYS = {"PLAUD_GOOGLE_CALENDAR_EVENTS_JSON", "PLAUD_GOOGLE_CALENDAR_ICS_URLS",
        "PLAUD_GOOGLE_CALENDAR_TIMEOUT_SECONDS", "PLAUD_CALENDAR_TIMEZONE"}
root = Path(os.environ.get("MEETING_OPENPLAUD_DIR", str(Path.home() / "Projects/openplaud")))
env = root / ".env"
if env.is_file():
    for line in env.read_text(encoding="utf-8", errors="replace").splitlines():
        key, sep, value = line.partition("=")
        if sep and key.strip() in KEYS:
            os.environ.setdefault(key.strip(), value.strip().strip("'\""))
if not any(os.environ.get(key) for key in ("PLAUD_GOOGLE_CALENDAR_EVENTS_JSON", "PLAUD_GOOGLE_CALENDAR_ICS_URLS")):
    print("null")
    raise SystemExit(0)

from zoneinfo import ZoneInfo
tz = ZoneInfo(os.environ.get("PLAUD_CALENDAR_TIMEZONE", "Asia/Shanghai"))
start, end = (datetime.datetime.fromtimestamp(float(value), tz) for value in sys.argv[1:])
sys.path.insert(0, str(root))
pipeline = runpy.run_path(str(root / "plaud-meeting-pipeline.py"))
event, _ = pipeline["calendar_lookup_for_plaud_file"](SimpleNamespace(start_local=start, end_local=end))
if event:
    def overlap(candidate):
        begin = pipeline["parse_calendar_datetime"](candidate.get("start"))
        finish = pipeline["parse_calendar_datetime"](candidate.get("end"))
        if begin is None or finish is None:
            return 0
        return (min(end.replace(tzinfo=None), finish) - max(start.replace(tzinfo=None), begin)).total_seconds()

    score = overlap(event)
    for alternative in pipeline["calendar_events_for_window"](start, end):
        if not pipeline["usable_calendar_event"](alternative) or overlap(alternative) < score:
            continue
        same_event = bool(event.get("event_key")) and event["event_key"] == alternative.get("event_key")
        if not same_event and any(event.get(key) != alternative.get(key)
                                  for key in ("title", "calendar", "start", "end", "event_key")):
            event = None
            break
fields = ("title", "start", "end", "calendar", "calendar_id", "event_id", "event_key", "source")
print(json.dumps({key: event[key] for key in fields if isinstance(event.get(key), str)} if event else None, ensure_ascii=False))

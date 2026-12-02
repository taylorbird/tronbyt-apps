"""tbird-calendar: upcoming events from several Google (or any iCal) calendars.

A 64x32 agenda of today's (and the next few days') events, colour-coded by
calendar, that escalates as an event approaches:

  agenda    the default view: date header, then up to four rows
  heads-up  an event starts within `warn_minutes`: a full-screen countdown
  urgent    an event starts within `urgent_minutes`: the countdown flashes

Calendars are fetched and parsed here (no third-party proxy), so a Google
"secret address in iCal format" never leaves the Tronbyt server.

`mode=alert` (used by the companion pusher in docker/) renders ONLY when an
event is in its heads-up or urgent stage, and with text that stays constant for
the whole stage, so the companion can push each stage exactly once as an
interrupt. In every other case it renders nothing (a 0-byte file).

The iCalendar parser below is adapted from the "Next Event" app in
github.com/tronbyt/apps (apps/nextevent/next_event.star, Apache-2.0); see
NOTICE. Changes: every instance inside a time window instead of only the next
start, DTEND/DURATION support, and an earlier cutoff for multi-day events.
"""

load("encoding/json.star", "json")
load("http.star", "http")
load("render.star", "render")
load("schema.star", "schema")
load("time.star", "time")

MAX_CALENDARS = 4
DEFAULT_COLORS = ["#3b82f6", "#22c55e", "#f59e0b", "#ec4899"]
DEFAULT_TZ = "America/New_York"
CACHE_TTL_SECONDS = 300

WHITE = "#ffffff"
GRAY = "#7a7a7a"
DIM = "#333333"
BLACK = "#000000"
AMBER = "#ffb000"
RED = "#ff3030"

FONT = "tom-thumb"  # monospace: 4px advance, 6px tall
BIG = "tb-8"

TIME_W = 19  # "12:30" in tom-thumb
TITLE_X = TIME_W + 2
TITLE_W = 64 - TITLE_X

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def main(config):
    tz = get_timezone(config)
    now = time.now().in_location(tz)
    if config.str("dev_now"):
        now = time.from_timestamp(int(config.str("dev_now"))).in_location(tz)

    if config.bool("self_test"):
        run_self_test()

    settings = read_settings(config)
    horizon = day_start(now, tz, settings["days_ahead"])

    mock = config.str("dev_mock")
    if mock:
        events, failed, configured = mock_events(mock, now, tz), 0, 1
    else:
        events, failed, configured = load_events(config, now, tz, horizon, settings)

    if configured == 0:
        return [] if settings["mode"] == "alert" else render_message("ADD A", "CALENDAR URL", AMBER)
    if failed == configured:
        return [] if settings["mode"] == "alert" else render_message("CAN'T LOAD", "CALENDAR", RED)

    if not settings["show_all_day"]:
        events = [e for e in events if not e["all_day"]]

    alert = find_alert(events, now, settings)
    if settings["mode"] == "alert":
        if alert == None:
            return []
        return render_alert(alert, now, tz, settings, failed > 0, push = True)

    if alert != None:
        return render_alert(alert, now, tz, settings, failed > 0, push = False)
    if not events and settings["hide_when_idle"]:
        return []
    return render_home(events, now, tz, settings, failed > 0)

def get_timezone(config):
    tz = config.get("$tz")
    if tz:
        return tz
    loc = config.str("location")
    if loc:
        tz = json.decode(loc).get("timezone")
        if tz:
            return tz
    return time.tz() or DEFAULT_TZ

def read_settings(config):
    return {
        "days_ahead": int(config.str("days_ahead", "2")),
        "warn": int(config.str("warn_minutes", "10")) * 60,
        "urgent": int(config.str("urgent_minutes", "2")) * 60,
        "flash": config.bool("flash", True),
        "show_all_day": config.bool("show_all_day", True),
        "hide_when_idle": config.bool("hide_when_idle", False),
        "clock": "15:04" if config.bool("use_24h", False) else "3:04",
        "mode": config.str("mode", "display"),
        "layout": config.str("layout", "both"),
    }

def day_start(now, tz, days_from_today):
    """Midnight `days_from_today` days after today's, as a unix timestamp."""
    return time.time(year = now.year, month = now.month, day = now.day + days_from_today, location = tz).unix

# ---------------------------------------------------------------------------
# Loading
# ---------------------------------------------------------------------------

def load_events(config, now, tz, horizon, settings):
    """Fetches and merges every configured calendar.

    Returns (events, failed calendar count, configured calendar count).
    Each event: title, start, end (unix), all_day, color.
    """
    events = []
    failed = 0
    configured = 0
    for i in range(MAX_CALENDARS):
        # calN_ics: feed text already downloaded by the companion (docker/),
        # which renders every minute and can't rely on pixlet's HTTP cache.
        # "-" means the companion tried and the download failed.
        inline = config.str("cal%d_ics" % (i + 1), "")
        url = config.str("cal%d_url" % (i + 1), "").strip()
        if not inline and not url:
            continue
        configured += 1
        if inline:
            body = inline if "BEGIN:VCALENDAR" in inline.upper() else None
        else:
            body = fetch_calendar(url)
        if body == None:
            failed += 1
            continue
        color = config.str("cal%d_color" % (i + 1), DEFAULT_COLORS[i])
        for e in calendar_events(body, now, tz, horizon):
            e["color"] = color
            events.append(e)
    return merge(events), failed, configured

def fetch_calendar(url):
    if url.startswith("webcal://"):
        url = "https://" + url[len("webcal://"):]
    if not url.startswith("https://") and not url.startswith("http://"):
        return None
    response = http.get(url, ttl_seconds = CACHE_TTL_SECONDS)
    if response.status_code != 200:
        return None
    body = response.body()
    return body if "BEGIN:VCALENDAR" in body.upper() else None

def merge(events):
    """Sorts events and drops the same meeting appearing on two calendars."""
    events = sorted(events, key = lambda e: (e["start"], 0 if e["all_day"] else 1, e["title"]))
    seen = {}
    out = []
    for e in events:
        key = "%d|%s" % (e["start"], e["title"].lower())
        if key in seen:
            continue
        seen[key] = True
        out.append(e)
    return out

# ---------------------------------------------------------------------------
# Alert selection
# ---------------------------------------------------------------------------

def find_alert(events, now, settings):
    """The soonest timed event in its heads-up or urgent window, or None.

    Urgent runs from `urgent` seconds before the start to one minute after it,
    so "NOW" is shown as the meeting begins.
    """
    for e in events:
        if e["all_day"]:
            continue
        ahead = e["start"] - now.unix
        if ahead <= -60:
            continue
        if ahead <= settings["urgent"]:
            return {"event": e, "stage": "urgent", "ahead": ahead}
        if ahead <= settings["warn"]:
            return {"event": e, "stage": "headsup", "ahead": ahead}
        return None  # events are sorted; nothing sooner can follow
    return None

# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------

def text_w(s):
    return 0 if not s else len(s) * 4 - 1

def fit(s, width):
    """Truncates `s` to what tom-thumb fits in `width` pixels."""
    n = (width + 1) // 4
    return s if len(s) <= n else s[:n]

def clean(title):
    """Keeps printable ASCII (the pixel fonts lack emoji) and collapses spaces."""
    chars = [c for c in title.codepoints() if ord(c) >= 32 and ord(c) < 127]
    out = " ".join("".join(chars).split())
    return out or "(No title)"

def local(unix, tz):
    return time.from_timestamp(unix).in_location(tz)

def stale_dot(stale):
    if not stale:
        return []
    return [render.Padding(pad = (63, 0, 0, 0), child = render.Box(width = 1, height = 1, color = AMBER))]

def render_message(line1, line2, color):
    return render.Root(
        child = render.Box(
            child = render.Column(
                cross_align = "center",
                children = [
                    render.Text(line1, font = FONT, color = color),
                    render.Box(height = 2),
                    render.Text(line2, font = FONT, color = WHITE),
                ],
            ),
        ),
    )

ICON_RED = "#e5484d"
ICON_PAPER = "#eeeeee"
ICON_INK = "#222222"
RING = "#9a9a9a"
GREEN = "#22c55e"

# Each view is held this many 100 ms frames when the app alternates views:
# two views x 7.5 s fill a 15 s turn in the rotation.
HOLD_FRAMES = 75

def calendar_icon(day):
    """A 12x13 page-a-day calendar: binder rings, red header, today's date on the page."""
    return render.Stack(children = [
        render.Column(children = [
            render.Box(width = 12, height = 1),
            render.Box(width = 12, height = 3, color = ICON_RED),
            render.Box(
                width = 12,
                height = 9,
                color = ICON_PAPER,
                child = render.Padding(pad = (0, 1, 0, 0), child = render.Text(str(day), font = FONT, color = ICON_INK)),
            ),
        ]),
        render.Padding(pad = (3, 0, 0, 0), child = render.Box(width = 1, height = 2, color = RING)),
        render.Padding(pad = (8, 0, 0, 0), child = render.Box(width = 1, height = 2, color = RING)),
    ])

def mini_icon():
    """A 7x7 calendar glyph for the list view's header."""
    return render.Column(children = [
        render.Box(width = 7, height = 2, color = ICON_RED),
        render.Box(width = 7, height = 5, color = ICON_PAPER),
    ])

def header(now, line2, line2_color):
    """Icon with today's date, the weekday, and a status line."""
    return render.Row(children = [
        render.Padding(pad = (1, 1, 0, 0), child = calendar_icon(now.day)),
        render.Box(width = 3, height = 1),
        render.Padding(
            pad = (0, 2, 0, 0),
            child = render.Column(children = [
                render.Text(now.format("Monday").upper(), font = FONT, color = WHITE),
                render.Box(height = 1),
                render.Text(line2, font = FONT, color = line2_color),
            ]),
        ),
    ])

def until_text(seconds):
    minutes = (seconds + 59) // 60
    if minutes < 60:
        return "IN %d MIN" % minutes
    hours = minutes // 60
    rest = minutes % 60
    return ("IN %dH %dM" % (hours, rest)) if rest else ("IN %dH" % hours)

def is_today(e, now, tz):
    return local(max(e["start"], now.unix), tz).format("2006-01-02") == now.format("2006-01-02")

def view_next_up(e, more_today, now, tz, clock):
    started = e["start"] <= now.unix
    if started:
        left, right = "NOW", "ENDS " + local(e["end"], tz).format(clock)
    else:
        left, right = local(e["start"], tz).format(clock), until_text(e["start"] - now.unix)
    if more_today > 0:
        status = "%d MORE TODAY" % more_today
    else:
        status = "LAST ONE TODAY"
    return render.Column(children = [
        header(now, status, GRAY),
        render.Box(height = 2),
        render.Row(children = [
            render.Box(width = 1, height = 15),
            render.Box(width = 2, height = 15, color = e["color"]),
            render.Box(width = 3, height = 15),
            render.Column(children = [
                render.Marquee(
                    width = 57,
                    offset_start = 0,
                    offset_end = 0,
                    child = render.Text(clean(e["title"]), font = BIG, color = WHITE),
                ),
                render.Box(height = 1),
                render.Row(
                    expanded = True,
                    main_align = "space_between",
                    children = [
                        render.Text(left, font = FONT, color = WHITE),
                        render.Padding(pad = (0, 0, 1, 0), child = render.Text(right, font = FONT, color = e["color"])),
                    ],
                ),
            ]),
        ]),
    ])

def view_done(next_event, now, tz, clock):
    if next_event == None:
        hint, hint_color = "NOTHING AHEAD", GRAY
    else:
        t = local(next_event["start"], tz)
        tomorrow = local(day_start(now, tz, 1), tz).format("2006-01-02")
        day = "TMRW" if t.format("2006-01-02") == tomorrow else t.format("Mon").upper()
        when = day if next_event["all_day"] else day + " " + t.format(clock)
        hint, hint_color = "NEXT " + when, next_event["color"]
    return render.Column(children = [
        header(now, now.format("January").upper(), GRAY),
        render.Box(height = 2),
        render.Padding(pad = (3, 0, 0, 0), child = render.Text("All done!", font = BIG, color = GREEN)),
        render.Box(height = 2),
        render.Padding(pad = (3, 0, 0, 0), child = render.Text(hint, font = FONT, color = hint_color)),
    ])

def event_day(e, now, tz):
    return local(max(e["start"], now.unix), tz).format("2006-01-02")

def day_name(e, now, tz):
    """TODAY, TOMORROW, or the weekday of the day event `e` falls on (from now)."""
    day = event_day(e, now, tz)
    if day == now.format("2006-01-02"):
        return "TODAY"
    if day == local(day_start(now, tz, 1), tz).format("2006-01-02"):
        return "TOMORROW"
    return local(max(e["start"], now.unix), tz).format("Monday").upper()

def list_label(e, header_day, now, tz, clock):
    if event_day(e, now, tz) != header_day:
        return local(e["start"], tz).format("Mon").upper()
    if e["all_day"]:
        return "ALL"
    if e["start"] <= now.unix:
        return "NOW"
    return local(e["start"], tz).format(clock)

def view_next_three(events, now, tz, clock):
    header_day = event_day(events[0], now, tz)
    rows = []
    for e in events[:3]:
        label = list_label(e, header_day, now, tz, clock)
        rows.append(render.Row(children = [
            render.Box(width = 1, height = 6),
            render.Box(width = 2, height = 6, color = e["color"]),
            render.Box(width = 2, height = 6),
            render.Text(label, font = FONT, color = e["color"]),
            render.Box(width = TIME_W - text_w(label) + 2, height = 6),
            render.Text(fit(clean(e["title"]), 64 - 7 - TIME_W - 2), font = FONT, color = WHITE),
        ]))
        rows.append(render.Box(height = 2))
    return render.Column(children = [
        render.Box(height = 1),
        render.Row(children = [
            render.Box(width = 1, height = 7),
            mini_icon(),
            render.Box(width = 3, height = 7),
            render.Padding(pad = (0, 1, 0, 0), child = render.Text(day_name(events[0], now, tz), font = FONT, color = WHITE)),
        ]),
        render.Box(height = 1),
    ] + rows)

def hold(view):
    return render.Animation(children = [view for _ in range(HOLD_FRAMES)])

def render_home(events, now, tz, settings, stale):
    clock = settings["clock"]
    timed_today = [e for e in events if not e["all_day"] and is_today(e, now, tz)]
    if timed_today:
        first = view_next_up(timed_today[0], len(timed_today) - 1, now, tz, clock)
    else:
        later = [e for e in events if not is_today(e, now, tz)]
        first = view_done(later[0] if later else None, now, tz, clock)
    second = view_next_three(events, now, tz, clock) if events else None

    layout = settings["layout"]
    if layout == "list" and second != None:
        child = second
    elif layout == "both" and second != None:
        child = render.Sequence(children = [hold(first), hold(second)])
    else:
        child = first
    return render.Root(
        delay = 100,
        child = render.Stack(children = [child] + stale_dot(stale)),
    )

def countdown_text(ahead):
    if ahead <= 0:
        return "NOW"
    return "IN %d MIN" % ((ahead + 59) // 60)

def render_alert(alert, now, tz, settings, stale, push):
    e = alert["event"]
    urgent = alert["stage"] == "urgent"
    if push:
        # Constant for the whole stage, so the companion pushes it once.
        band_text = "STARTING" if urgent else "UP NEXT"
    else:
        band_text = countdown_text(alert["ahead"])
    at_text = "at " + local(e["start"], tz).format(settings["clock"])

    window = settings["urgent"] if urgent else settings["warn"]
    if push or window <= 0:
        bar_w = 64
    else:
        bar_w = max(1, min(64, 64 * max(0, alert["ahead"]) // window))

    def frame(inverted):
        bg = e["color"] if inverted else BLACK
        fg = BLACK if inverted else WHITE
        band_bg = BLACK if inverted else e["color"]
        band_fg = e["color"] if inverted else BLACK
        return render.Box(
            width = 64,
            height = 32,
            color = bg,
            child = render.Column(children = [
                render.Box(
                    width = 64,
                    height = 8,
                    color = band_bg,
                    child = render.Padding(
                        pad = (2, 0, 0, 0),
                        child = render.Row(
                            expanded = True,
                            children = [render.Text(band_text, font = BIG, color = band_fg)],
                        ),
                    ),
                ),
                render.Padding(
                    pad = (2, 0, 1, 0),
                    child = render.WrappedText(
                        clean(e["title"]),
                        font = BIG,
                        color = fg,
                        width = 61,
                        height = 16,
                    ),
                ),
                render.Padding(
                    pad = (2, 0, 0, 0),
                    child = render.Text(at_text, font = FONT, color = fg if inverted else GRAY),
                ),
                render.Box(height = 1),
                render.Box(width = bar_w, height = 1, color = fg if inverted else e["color"]),
            ]),
        )

    if urgent and settings["flash"]:
        child = render.Animation(children = [frame(False), frame(True)])
        delay = 500
    else:
        child = frame(False)
        delay = 1000
    return render.Root(
        delay = delay,
        child = render.Stack(children = [child] + stale_dot(stale)),
    )

# ---------------------------------------------------------------------------
# Schema
# ---------------------------------------------------------------------------

def get_schema():
    fields = [
        schema.Location(
            id = "location",
            name = "Location",
            desc = "Used for the time zone if the device doesn't provide one.",
            icon = "locationDot",
        ),
    ]
    for i in range(MAX_CALENDARS):
        n = i + 1
        fields.append(schema.Text(
            id = "cal%d_url" % n,
            name = "Calendar %d iCal URL" % n,
            desc = "Google Calendar > Settings > Integrate calendar > Secret address in iCal format.",
            icon = "calendar",
        ))
        fields.append(schema.Color(
            id = "cal%d_color" % n,
            name = "Calendar %d color" % n,
            desc = "Color for this calendar's events.",
            icon = "brush",
            default = DEFAULT_COLORS[i],
        ))
    fields.extend([
        schema.Dropdown(
            id = "days_ahead",
            name = "Days to show",
            desc = "How far ahead the agenda looks.",
            icon = "calendarDays",
            default = "2",
            options = [
                schema.Option(display = "Today only", value = "1"),
                schema.Option(display = "Today + tomorrow", value = "2"),
                schema.Option(display = "3 days", value = "3"),
                schema.Option(display = "7 days", value = "7"),
            ],
        ),
        schema.Dropdown(
            id = "layout",
            name = "Views",
            desc = "What to show when no meeting is about to start.",
            icon = "tableColumns",
            default = "both",
            options = [
                schema.Option(display = "Next up, then next three", value = "both"),
                schema.Option(display = "Next up only", value = "nextup"),
                schema.Option(display = "Next three only", value = "list"),
            ],
        ),
        schema.Dropdown(
            id = "warn_minutes",
            name = "Heads-up",
            desc = "Switch to a countdown this long before an event.",
            icon = "bell",
            default = "10",
            options = [schema.Option(display = "%d min" % m, value = str(m)) for m in (5, 10, 15, 30)],
        ),
        schema.Dropdown(
            id = "urgent_minutes",
            name = "Urgent",
            desc = "Flash this long before an event.",
            icon = "triangleExclamation",
            default = "2",
            options = [schema.Option(display = "%d min" % m, value = str(m)) for m in (1, 2, 3, 5)],
        ),
        schema.Toggle(
            id = "flash",
            name = "Flash when urgent",
            desc = "Blink the screen in the urgent window.",
            icon = "bolt",
            default = True,
        ),
        schema.Toggle(
            id = "show_all_day",
            name = "Show all-day events",
            desc = "Include all-day events in the agenda.",
            icon = "sun",
            default = True,
        ),
        schema.Toggle(
            id = "hide_when_idle",
            name = "Hide when nothing's coming",
            desc = "Skip this app in the rotation when there are no events.",
            icon = "eyeSlash",
            default = False,
        ),
        schema.Toggle(
            id = "use_24h",
            name = "24-hour time",
            desc = "Show times as 14:30 instead of 2:30.",
            icon = "clock",
            default = False,
        ),
    ])
    return schema.Schema(version = "1", fields = fields)

# ---------------------------------------------------------------------------
# Development: mock presets and parser self-test
# ---------------------------------------------------------------------------

def mock_events(preset, now, tz):
    t = now.unix
    midnight = time.time(year = now.year, month = now.month, day = now.day, location = tz).unix
    tomorrow = time.time(year = now.year, month = now.month, day = now.day + 1, location = tz).unix

    def ev(title, start, minutes, cal, all_day = False):
        return {
            "title": title,
            "start": start,
            "end": start + minutes * 60,
            "all_day": all_day,
            "color": DEFAULT_COLORS[cal],
        }

    presets = {
        "agenda": [
            ev("Focus block", t - 20 * 60, 60, 0),
            ev("1:1 with Jordan", t + 45 * 60, 30, 0),
            ev("Pick up dry cleaning", t + 3 * 3600, 15, 1),
            ev("Quarterly planning review with leadership", t + 5 * 3600, 60, 0),
            ev("Dentist", tomorrow + 9 * 3600, 60, 1),
        ],
        "allday": [
            ev("Mom's birthday", midnight, 24 * 60, 3, all_day = True),
            ev("Standup", t + 30 * 60, 15, 0),
            ev("Gym", tomorrow + 7 * 3600, 60, 2),
        ],
        "nextup": [
            ev("1:1 with Jordan", t + 25 * 60, 30, 0),
            ev("Lunch with Sam", t + 3 * 3600, 60, 1),
            ev("Quarterly planning", t + 5 * 3600, 60, 0),
            ev("Dentist", tomorrow + 9 * 3600, 60, 1),
        ],
        "done": [
            ev("Standup", tomorrow + 9 * 3600 + 30 * 60, 15, 0),
            ev("Gym", tomorrow + 17 * 3600, 60, 2),
            ev("Dinner with Alex", tomorrow + 19 * 3600, 90, 3),
        ],
        "headsup": [
            ev("Design review: calendar app", t + 8 * 60 + 10, 30, 0),
            ev("Lunch", t + 3 * 3600, 60, 1),
        ],
        "urgent": [
            ev("Standup", t + 90, 15, 2),
        ],
        "now": [
            ev("Customer call - Acme renewal", t - 20, 30, 3),
        ],
        "empty": [],
    }
    return presets[preset]

SELF_TEST_ICS = """BEGIN:VCALENDAR
VERSION:2.0
BEGIN:VTIMEZONE
TZID:America/New_York
END:VTIMEZONE
BEGIN:VEVENT
UID:standup
SUMMARY:Standup
DTSTART;TZID=America/New_York:20261102T093000
DTEND;TZID=America/New_York:20261102T094500
RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR
EXDATE;TZID=America/New_York:20261203T093000
END:VEVENT
BEGIN:VEVENT
UID:standup
RECURRENCE-ID;TZID=America/New_York:20261204T093000
SUMMARY:Standup (moved)
DTSTART;TZID=America/New_York:20261204T110000
DTEND;TZID=America/New_York:20261204T111500
END:VEVENT
BEGIN:VEVENT
UID:lunch
SUMMARY:Lunch w/ Sam\\, downtown
DTSTART:20261202T190000Z
DURATION:PT45M
END:VEVENT
BEGIN:VEVENT
UID:bday
SUMMARY:Mom bday
DTSTART;VALUE=DATE:20261203
DTEND;VALUE=DATE:20261204
END:VEVENT
BEGIN:VEVENT
UID:cancelled
SUMMARY:Cancelled thing
STATUS:CANCELLED
DTSTART:20261202T200000Z
DTEND:20261202T210000Z
END:VEVENT
BEGIN:VEVENT
UID:past
SUMMARY:Yesterday
DTSTART:20261201T150000Z
DTEND:20261201T160000Z
END:VEVENT
BEGIN:VEVENT
UID:focus
SUMMARY:Focus
DTSTART:20261202T133000Z
DTEND:20261202T143000Z
BEGIN:VALARM
TRIGGER:-PT10M
END:VALARM
END:VEVENT
BEGIN:VEVENT
UID:vacation
SUMMARY:Vacation
DTSTART;VALUE=DATE:20261128
DTEND;VALUE=DATE:20261205
END:VEVENT
BEGIN:VEVENT
UID:monthly
SUMMARY:Rent due
DTSTART;VALUE=DATE:20260104
RRULE:FREQ=MONTHLY;BYMONTHDAY=4
END:VEVENT
END:VCALENDAR
"""

def run_self_test():
    tz = "America/New_York"
    now = time.time(year = 2026, month = 12, day = 2, hour = 9, minute = 0, location = tz)
    horizon = time.time(year = 2026, month = 12, day = 5, location = tz).unix
    got = []
    for e in merge(calendar_events(SELF_TEST_ICS, now, tz, horizon)):
        got.append("%s %s %s" % (
            local(e["start"], tz).format("Jan 2 15:04"),
            "allday" if e["all_day"] else local(e["end"], tz).format("15:04"),
            e["title"],
        ))
    want = [
        "Nov 28 00:00 allday Vacation",
        "Dec 2 08:30 09:30 Focus",
        "Dec 2 09:30 09:45 Standup",
        "Dec 2 14:00 14:45 Lunch w/ Sam, downtown",
        "Dec 3 00:00 allday Mom bday",
        "Dec 4 00:00 allday Rent due",
        "Dec 4 11:00 11:15 Standup (moved)",
    ]
    if got != want:
        fail("self_test: parser mismatch\n got: %s\nwant: %s" % (got, want))

    settings = {"warn": 600, "urgent": 120}
    events = [{"title": "x", "start": now.unix + 300, "end": now.unix + 900, "all_day": False}]
    if find_alert(events, now, settings)["stage"] != "headsup":
        fail("self_test: 5 min ahead should be headsup")
    events[0]["start"] = now.unix + 90
    if find_alert(events, now, settings)["stage"] != "urgent":
        fail("self_test: 90s ahead should be urgent")
    events[0]["start"] = now.unix + 3600
    if find_alert(events, now, settings) != None:
        fail("self_test: 1h ahead should not alert")
    print("self_test: ok")

# ---------------------------------------------------------------------------
# iCalendar (adapted from tronbyt/apps nextevent, Apache-2.0; see NOTICE)
#
# Times are handled as "local seconds": seconds since 1970-01-01T00:00 on the
# wall clock of a zone. Zones are "UTC", an IANA name, or "vtz:<TZID>" for a
# zone that is only defined by a VTIMEZONE in the feed.
# ---------------------------------------------------------------------------

DAY = 86400
MAX_PERIODS = 5000
MAX_INSTANCES = 60
MAX_OFFSET_CHANGE = 3 * 3600

# One-off events that started more than this many days ago are skipped
# without parsing. Long enough to keep a week-long all-day event that is
# still under way.
CUTOFF_DAYS = 8

EVENT_PROPS = {
    "DTEND": True,
    "DTSTART": True,
    "DURATION": True,
    "EXDATE": True,
    "RDATE": True,
    "RECURRENCE-ID": True,
    "RRULE": True,
    "STATUS": True,
    "SUMMARY": True,
    "UID": True,
}

TIMEZONE_PROPS = {
    "DTSTART": True,
    "RDATE": True,
    "RRULE": True,
    "TZOFFSETFROM": True,
    "TZOFFSETTO": True,
}

LIST_PROPS = {"EXDATE": True, "RDATE": True}
WEEKDAYS = {"MO": 0, "TU": 1, "WE": 2, "TH": 3, "FR": 4, "SA": 5, "SU": 6}
FREQUENCIES = {"DAILY": True, "WEEKLY": True, "MONTHLY": True, "YEARLY": True}
UNSUPPORTED_RULE_PARTS = {"BYWEEKNO": True, "BYYEARDAY": True}
TIME_PARTS = {"BYHOUR": 3600, "BYMINUTE": 60, "BYSECOND": 1}
DURATION_UNITS = {"W": 7 * DAY, "D": DAY, "H": 3600, "M": 60, "S": 1}

def calendar_events(ics_text, now, timezone, horizon_unix):
    """Every event instance in `ics_text` that hasn't ended at `now` and starts before `horizon_unix`.

    Returns dicts with "title", "start" and "end" (unix) and "all_day".
    """
    text = normalize_markers(unfold(ics_text))
    ctx = new_context(text, now, timezone)
    ctx["horizon"] = horizon_unix
    events = []
    for block in components(text, "VEVENT"):
        block = own_text(block)
        if not is_past_one_off(block, ctx["cutoff"]):
            events.append(parse_props(block.split("\n"), EVENT_PROPS))

    replaced = {}
    for props in events:
        if "RECURRENCE-ID" in props and "UID" in props:
            replaced.setdefault(props["UID"][0], []).append(props["RECURRENCE-ID"])

    out = []
    for props in events:
        if "DTSTART" not in props or props.get("STATUS", ("", {}))[0].upper() == "CANCELLED":
            continue
        title = unescape(props.get("SUMMARY", ("", {}))[0]).strip() or "(No title)"
        for inst in instances(ctx, props, replaced.get(props.get("UID", ("", {}))[0], [])):
            inst["title"] = title
            out.append(inst)
    return out

def instances(ctx, props, replaced):
    """The event's instances that are live (not yet ended) and start before the horizon."""
    rrule = props.get("RRULE")
    rdates = props.get("RDATE", [])
    if "RECURRENCE-ID" in props:
        rrule = None
        rdates = []

    start = parse_value(ctx, props["DTSTART"][0], props["DTSTART"][1])
    if start == None:
        return []
    zone = start["zone"]
    span = event_span(ctx, props, start)
    limit = unix_to_lsec(ctx, zone, ctx["horizon"])

    excluded = {}
    excluded_days = {}
    candidates = [start["lsec"]]
    if rrule != None or rdates:
        for prop in props.get("EXDATE", []) + replaced:
            for value in list_values(ctx, prop):
                lsec = in_zone(ctx, value, zone)
                if value["date"] or start["date"]:
                    excluded_days[lsec // DAY] = True
                else:
                    excluded[lsec] = True
        for prop in rdates:
            candidates.extend([in_zone(ctx, value, zone) for value in list_values(ctx, prop)])
        rule = parse_rrule(rrule[0], start["lsec"]) if rrule != None else None
        if rule != None and rule["until"] != None:
            rule["until"] = until_lsec(ctx, rule["until"], start)
            if rule["until"] == None:
                rule = None
        if rule != None:
            candidates.extend(occurrences(ctx, rule, start, excluded, excluded_days, span, limit))

    out = []
    seen = {}
    for lsec in sorted(candidates):
        if lsec in seen or lsec in excluded or lsec // DAY in excluded_days:
            continue
        seen[lsec] = True
        if lsec >= limit or not is_live(ctx, zone, lsec, span):
            continue
        out.append({
            "all_day": start["date"],
            "end": to_unix(ctx, zone, lsec + span),
            "start": to_unix(ctx, zone, lsec),
        })
        if len(out) >= MAX_INSTANCES:
            break
    return out

def event_span(ctx, props, start):
    """The event's length in seconds, from DTEND or DURATION."""
    if "DTEND" in props:
        end = parse_value(ctx, props["DTEND"][0], props["DTEND"][1])
        if end != None:
            span = in_zone(ctx, end, start["zone"]) - start["lsec"]
            if span > 0:
                return span
    if "DURATION" in props:
        span = parse_duration(props["DURATION"][0])
        if span != None and span > 0:
            return span
    return DAY if start["date"] else 0

def parse_duration(text):
    """Parses an RFC 5545 DURATION such as PT1H30M or P1D into seconds."""
    text = text.strip().upper()
    sign = 1
    if text.startswith("+"):
        text = text[1:]
    elif text.startswith("-"):
        sign = -1
        text = text[1:]
    if not text.startswith("P"):
        return None
    total = 0
    digits = ""
    for ch in text[1:].elems():
        if ch.isdigit():
            digits += ch
        elif ch == "T":
            continue
        elif ch in DURATION_UNITS and digits:
            total += int(digits) * DURATION_UNITS[ch]
            digits = ""
        else:
            return None
    return sign * total

def is_past_one_off(block, cutoff):
    if "\nRRULE" in block or "\nRDATE" in block or "\nRECURRENCE-ID" in block:
        return False
    start = block.find("\nDTSTART")
    if start < 0:
        return False
    line = block[start + 1:].partition("\n")[0]
    key = date_key(line.rpartition(":")[2])
    return key > 0 and key < cutoff

def list_values(ctx, prop):
    text, params = prop
    if params.get("VALUE", "").upper() == "PERIOD":
        return []
    values = []
    for item in text.split(","):
        if date_key(item) >= ctx["cutoff"]:
            value = parse_value(ctx, item, params)
            if value != None:
                values.append(value)
    return values

def until_lsec(ctx, text, start):
    value = parse_value(ctx, text, {})
    if value == None:
        return None
    if value["date"]:
        return value["lsec"] + (0 if start["date"] else DAY - 1)
    if text.strip().upper().endswith("Z"):
        return in_zone(ctx, value, start["zone"])
    return value["lsec"]

# Recurrence rules

def parse_rrule(text, start):
    rule = {
        "byday": [],
        "bymonth": [],
        "bymonthday": [],
        "bysetpos": [],
        "count": None,
        "freq": None,
        "interval": 1,
        "until": None,
        "wkst": 0,
    }
    for part in text.upper().split(";"):
        key, _, value = part.partition("=")
        key = key.strip()
        value = value.strip()
        if key == "FREQ":
            rule["freq"] = value
        elif key == "INTERVAL" or key == "COUNT":
            number = to_int(value)
            if number == None or number < 1:
                return None
            rule[key.lower()] = number
        elif key == "UNTIL":
            rule["until"] = value
        elif key == "WKST":
            if value not in WEEKDAYS:
                return None
            rule["wkst"] = WEEKDAYS[value]
        elif key == "BYDAY":
            for item in value.split(","):
                item = item.strip()
                nth = to_int(item[:-2]) if len(item) > 2 else 0
                if nth == None or item[-2:] not in WEEKDAYS:
                    return None
                rule["byday"].append((nth, WEEKDAYS[item[-2:]]))
        elif key == "BYMONTH" or key == "BYMONTHDAY" or key == "BYSETPOS":
            for item in value.split(","):
                number = to_int(item)
                if number == None or number == 0:
                    return None
                rule[key.lower()].append(number)
        elif key in TIME_PARTS:
            unit = TIME_PARTS[key]
            if to_int(value) != start % DAY // unit % (24 if unit == 3600 else 60):
                return None
        elif key in UNSUPPORTED_RULE_PARTS:
            return None
    if rule["freq"] not in FREQUENCIES:
        return None
    rule["weekdays"] = [wd for _, wd in rule["byday"]]
    return rule

def occurrences(ctx, rule, start, excluded, excluded_days, span, limit):
    """Live instances generated by `rule` that start before `limit` (local seconds)."""
    zone = start["zone"]
    start_day = start["lsec"] // DAY
    time_of_day = start["lsec"] % DAY
    year, month, day_of_month = civil_from_days(start_day)

    today = zone_now(ctx, zone) // DAY
    elapsed = max(0, elapsed_periods(rule, start_day, today) // rule["interval"])

    # One extra period back catches an instance that started earlier and is
    # still under way.
    period = 0 if rule["count"] != None else max(0, elapsed - 2)
    limit_day = limit // DAY

    found = []
    seen = 0
    for _ in range(elapsed - period + MAX_PERIODS + 1):
        if period_first_day(rule, period * rule["interval"], start_day, year, month) > limit_day:
            return found
        for day in period_days(rule, period * rule["interval"], start_day, year, month, day_of_month):
            if day < start_day:
                continue
            lsec = day * DAY + time_of_day
            if rule["until"] != None and lsec > rule["until"]:
                return found
            seen += 1
            if rule["count"] != None and seen > rule["count"]:
                return found
            if lsec >= limit:
                return found
            if lsec not in excluded and day not in excluded_days and is_live(ctx, zone, lsec, span):
                found.append(lsec)
                if len(found) >= MAX_INSTANCES:
                    return found
        period += 1
    return found

def period_first_day(rule, offset, start_day, year, month):
    """The first day of the period `offset` units after DTSTART's period."""
    freq = rule["freq"]
    if freq == "DAILY":
        return start_day + offset
    if freq == "WEEKLY":
        return week_start(start_day, rule["wkst"]) + offset * 7
    if freq == "MONTHLY":
        months = month - 1 + offset
        return days_from_civil(year + months // 12, months % 12 + 1, 1)
    return days_from_civil(year + offset, 1, 1)

def elapsed_periods(rule, start_day, day):
    if rule["freq"] == "DAILY":
        return day - start_day
    if rule["freq"] == "WEEKLY":
        return (day - week_start(start_day, rule["wkst"])) // 7
    start_year, start_month, _ = civil_from_days(start_day)
    year, month, _ = civil_from_days(day)
    if rule["freq"] == "MONTHLY":
        return (year - start_year) * 12 + month - start_month
    return year - start_year

def period_days(rule, offset, start_day, year, month, day_of_month):
    freq = rule["freq"]
    if freq == "DAILY":
        day = start_day + offset
        days = [day] if day_matches(rule, day) else []
    elif freq == "WEEKLY":
        first = week_start(start_day, rule["wkst"]) + offset * 7
        weekdays = rule["weekdays"] or [weekday(start_day)]
        days = unique_sorted([first + (wd - rule["wkst"]) % 7 for wd in weekdays])
        if rule["bymonth"]:
            days = [day for day in days if civil_from_days(day)[1] in rule["bymonth"]]
    elif freq == "MONTHLY":
        months = month - 1 + offset
        year, month = year + months // 12, months % 12 + 1
        if rule["bymonth"] and month not in rule["bymonth"]:
            days = []
        else:
            days = month_days(rule, year, month, day_of_month)
    else:
        days = year_days(rule, year + offset, month, day_of_month)
    return select_positions(days, rule["bysetpos"])

def day_matches(rule, day):
    if rule["weekdays"] and weekday(day) not in rule["weekdays"]:
        return False
    if not rule["bymonth"] and not rule["bymonthday"]:
        return True
    year, month, day_of_month = civil_from_days(day)
    if rule["bymonth"] and month not in rule["bymonth"]:
        return False
    return not rule["bymonthday"] or monthday_matches(rule["bymonthday"], year, month, day_of_month)

def month_days(rule, year, month, default_day):
    first = days_from_civil(year, month, 1)
    length = days_in_month(year, month)
    if rule["byday"]:
        days = weekdays_between(rule["byday"], first, first + length - 1)
        if rule["bymonthday"]:
            days = [day for day in days if monthday_matches(rule["bymonthday"], year, month, day - first + 1)]
    elif rule["bymonthday"]:
        days = [first + n - 1 if n > 0 else first + length + n for n in rule["bymonthday"]]
        days = [day for day in days if day >= first and day < first + length]
    elif default_day <= length:
        days = [first + default_day - 1]
    else:
        days = []
    return unique_sorted(days)

def year_days(rule, year, default_month, default_day):
    days = []
    if rule["bymonth"]:
        for month in rule["bymonth"]:
            days.extend(month_days(rule, year, month, default_day))
    elif rule["byday"]:
        first = days_from_civil(year, 1, 1)
        days = weekdays_between(rule["byday"], first, days_from_civil(year, 12, 31))
        if rule["bymonthday"]:
            matching = []
            for day in days:
                y, m, d = civil_from_days(day)
                if monthday_matches(rule["bymonthday"], y, m, d):
                    matching.append(day)
            days = matching
    elif rule["bymonthday"]:
        for month in range(1, 13):
            days.extend(month_days(rule, year, month, default_day))
    else:
        days = month_days(rule, year, default_month, default_day)
    return unique_sorted(days)

def weekdays_between(byday, first, last):
    days = []
    for nth, wd in byday:
        if nth == 0:
            days.extend(range(first + (wd - weekday(first)) % 7, last + 1, 7))
        elif nth > 0:
            days.append(first + (wd - weekday(first)) % 7 + (nth - 1) * 7)
        else:
            days.append(last - (weekday(last) - wd) % 7 + (nth + 1) * 7)
    return [day for day in days if day >= first and day <= last]

def monthday_matches(bymonthday, year, month, day_of_month):
    return day_of_month in bymonthday or day_of_month - days_in_month(year, month) - 1 in bymonthday

def select_positions(days, positions):
    if not positions:
        return days
    count = len(days)
    return unique_sorted([days[n - 1 if n > 0 else count + n] for n in positions if n <= count and -n <= count])

def unique_sorted(days):
    return sorted({day: True for day in days}.keys())

# Dates, times and zones

def parse_value(ctx, text, params):
    text = text.strip().upper()
    if len(text) < 8 or not text[:8].isdigit():
        return None
    day = days_from_civil(int(text[:4]), int(text[4:6]), int(text[6:8]))
    if len(text) == 8 or params.get("VALUE", "").upper() == "DATE":
        return {"date": True, "lsec": day * DAY, "zone": ctx["tz"]}
    clock = text[9:].rstrip("Z")
    if text[8] != "T" or len(clock) < 4 or not clock.isdigit():
        return None
    seconds = int(clock[:2]) * 3600 + int(clock[2:4]) * 60 + int(clock[4:6] or "0")
    if text.endswith("Z"):
        zone = "UTC"
    elif params.get("TZID"):
        zone = resolve_tzid(ctx, params["TZID"])
    else:
        zone = ctx["tz"]
    return {"date": False, "lsec": day * DAY + seconds, "zone": zone}

def date_key(text):
    digits = text.strip()[:8]
    return int(digits) if len(digits) == 8 and digits.isdigit() else 0

def date_key_of(day):
    year, month, day_of_month = civil_from_days(day)
    return year * 10000 + month * 100 + day_of_month

def resolve_tzid(ctx, tzid):
    zone = ctx["tzids"].get(tzid)
    if zone != None:
        return zone

    zone = ctx["tz"]
    found = False
    parts = tzid.strip().strip("/").split("/")
    for i in range(len(parts)):
        name = "/".join(parts[i:])
        if name and name != "Local" and time.is_valid_timezone(name):
            zone = name
            found = True
            break

    if not found and tzid in ctx["vtimezones"]:
        observances = parse_vtimezone(ctx, ctx["vtimezones"][tzid])
        if observances:
            zone = "vtz:" + tzid
            ctx["vtz_observances"][zone] = observances

    ctx["tzids"][tzid] = zone
    return zone

def zone_now(ctx, zone):
    if zone not in ctx["now_lsec"]:
        ctx["now_lsec"][zone] = unix_to_lsec(ctx, zone, ctx["now"])
    return ctx["now_lsec"][zone]

def is_live(ctx, zone, lsec, span):
    """Whether an instance starting at `lsec` and lasting `span` seconds hasn't ended."""
    end = lsec + span
    ahead = end - zone_now(ctx, zone)
    if ahead > MAX_OFFSET_CHANGE or ahead < -MAX_OFFSET_CHANGE:
        return ahead > 0
    return to_unix(ctx, zone, end) > ctx["now"]

def in_zone(ctx, value, zone):
    if value["date"] or value["zone"] == zone:
        return value["lsec"]
    return unix_to_lsec(ctx, zone, to_unix(ctx, value["zone"], value["lsec"]))

def to_unix(ctx, zone, lsec):
    if zone == "UTC":
        return lsec
    if zone.startswith("vtz:"):
        return lsec - vtimezone_offset(ctx["vtz_observances"][zone], lsec, False)
    year, month, day = civil_from_days(lsec // DAY)
    seconds = lsec % DAY
    t = time.time(
        year = year,
        month = month,
        day = day,
        hour = seconds // 3600,
        minute = seconds % 3600 // 60,
        second = seconds % 60,
        location = zone,
    )
    earlier = unix_to_lsec(ctx, zone, t.unix - DAY) - (t.unix - DAY)
    if days_from_civil(t.year, t.month, t.day) * DAY + t.hour * 3600 + t.minute * 60 + t.second != lsec:
        return lsec - earlier
    first = lsec - earlier
    if first < t.unix and unix_to_lsec(ctx, zone, first) == lsec:
        return first
    return t.unix

def unix_to_lsec(ctx, zone, unix):
    if zone == "UTC":
        return unix
    if zone.startswith("vtz:"):
        return unix + vtimezone_offset(ctx["vtz_observances"][zone], unix, True)
    t = time.from_timestamp(unix).in_location(zone)
    return days_from_civil(t.year, t.month, t.day) * DAY + t.hour * 3600 + t.minute * 60 + t.second

def parse_vtimezone(ctx, block):
    observances = []
    for kind in ("STANDARD", "DAYLIGHT"):
        for sub in components(block, kind):
            props = parse_props(sub.split("\n"), TIMEZONE_PROPS)
            offset = parse_offset(props["TZOFFSETTO"][0]) if "TZOFFSETTO" in props else None
            previous = parse_offset(props["TZOFFSETFROM"][0]) if "TZOFFSETFROM" in props else offset
            start = parse_value(ctx, props["DTSTART"][0], {}) if "DTSTART" in props else None
            if offset == None or previous == None or start == None:
                continue
            rdates = []
            for prop in props.get("RDATE", []):
                rdates.extend([parse_value(ctx, item, {}) for item in prop[0].split(",")])
            observances.append({
                "offset": offset,
                "previous": previous,
                "rdates": [value["lsec"] for value in rdates if value != None],
                "rule": parse_rrule(props["RRULE"][0], start["lsec"]) if "RRULE" in props else None,
                "start": start["lsec"],
            })
    return observances

def vtimezone_offset(observances, seconds, utc):
    offset = observances[0]["offset"]
    latest = None
    for observance in observances:
        if utc:
            onset = latest_onset(observance, seconds + observance["previous"])
        else:
            onset = latest_onset(observance, seconds - max(0, observance["offset"] - observance["previous"]))
        if onset != None and (latest == None or onset - observance["previous"] > latest):
            latest = onset - observance["previous"]
            offset = observance["offset"]
    return offset

def latest_onset(observance, lsec):
    if observance["start"] > lsec:
        return None
    latest = observance["start"]
    for onset in observance["rdates"]:
        if onset <= lsec and onset > latest:
            latest = onset

    rule = observance["rule"]
    if rule == None or rule["freq"] != "YEARLY":
        return latest
    start_year, start_month, start_day = civil_from_days(observance["start"] // DAY)
    year = civil_from_days(lsec // DAY)[0]
    for y in (year, year - 1):
        days = year_days(rule, y, start_month, start_day) if y >= start_year else []
        if not days or (rule["until"] != None and date_key_of(days[0]) > date_key(rule["until"])):
            continue
        onset = days[0] * DAY + observance["start"] % DAY
        if onset <= lsec:
            return max(latest, onset)
    return latest

def parse_offset(text):
    text = text.strip()
    if len(text) < 5 or text[0] not in "+-" or not text[1:].isdigit():
        return None
    seconds = int(text[1:3]) * 3600 + int(text[3:5]) * 60 + int(text[5:7] or "0")
    return -seconds if text[0] == "-" else seconds

def new_context(text, now, timezone):
    vtimezones = {}
    for block in components(text, "VTIMEZONE"):
        tzid = parse_props(own_text(block).split("\n"), {"TZID": True}).get("TZID")
        if tzid != None:
            vtimezones[tzid[0]] = block
    t = now.in_location(timezone)
    return {
        "cutoff": date_key_of(days_from_civil(t.year, t.month, t.day) - CUTOFF_DAYS),
        "now": now.unix,
        "now_lsec": {},
        "tz": timezone,
        "tzids": {},
        "vtimezones": vtimezones,
        "vtz_observances": {},
    }

# Calendar arithmetic on days since 1970-01-01 (proleptic Gregorian).

def days_from_civil(year, month, day):
    if month <= 2:
        year -= 1
    era = year // 400
    year_of_era = year - era * 400
    day_of_year = (153 * (month + (9 if month <= 2 else -3)) + 2) // 5 + day - 1
    day_of_era = year_of_era * 365 + year_of_era // 4 - year_of_era // 100 + day_of_year
    return era * 146097 + day_of_era - 719468

def civil_from_days(days):
    days += 719468
    era = days // 146097
    day_of_era = days - era * 146097
    year_of_era = (day_of_era - day_of_era // 1460 + day_of_era // 36524 - day_of_era // 146096) // 365
    day_of_year = day_of_era - (365 * year_of_era + year_of_era // 4 - year_of_era // 100)
    shifted_month = (5 * day_of_year + 2) // 153
    day = day_of_year - (153 * shifted_month + 2) // 5 + 1
    month = shifted_month + 3 if shifted_month < 10 else shifted_month - 9
    return year_of_era + era * 400 + (1 if month <= 2 else 0), month, day

def weekday(day):
    return (day + 3) % 7

def week_start(day, wkst):
    return day - (weekday(day) - wkst) % 7

def days_in_month(year, month):
    if month == 2:
        return 29 if year % 4 == 0 and (year % 100 != 0 or year % 400 == 0) else 28
    return 30 if month in (4, 6, 9, 11) else 31

# Content lines

def unfold(text):
    text = "\n" + text.replace("\r\n", "\n").replace("\r", "\n")
    return text.replace("\n ", "").replace("\n\t", "")

def normalize_markers(text):
    if "\nBEGIN:VEVENT" in text:
        return text
    lines = text.split("\n")
    for i, line in enumerate(lines):
        prefix = line[:6].upper()
        if prefix.startswith("BEGIN:") or prefix.startswith("END:"):
            lines[i] = line.upper()
    return "\n".join(lines)

def components(text, name):
    return [chunk.partition("\nEND:" + name)[0] for chunk in text.split("\nBEGIN:" + name)[1:]]

def own_text(body):
    parts = body.split("\nBEGIN:")
    own = parts[0]
    for part in parts[1:]:
        name = part.partition("\n")[0].strip()
        own += "\n" + part.partition("\nEND:" + name)[2]
    return own

def parse_props(lines, wanted):
    props = {}
    for line in lines:
        colon = line.find(":")
        if colon < 1:
            continue
        semi = line.find(";", 0, colon)
        name = (line[:semi] if semi > 0 else line[:colon]).upper()
        if name not in wanted:
            continue
        params = {}
        if semi > 0:
            if "\"" in line[semi:colon]:
                colon = unquoted_colon(line)
                if colon < 0:
                    continue
            for param in line[semi + 1:colon].split(";"):
                key, _, value = param.partition("=")
                params[key.strip().upper()] = value.strip().strip("\"")
        prop = (line[colon + 1:].strip(), params)
        if name in LIST_PROPS:
            props.setdefault(name, []).append(prop)
        elif name not in props:
            props[name] = prop
    return props

def unquoted_colon(line):
    position = 0
    for i, chunk in enumerate(line.split("\"")):
        if i % 2 == 0 and ":" in chunk:
            return position + chunk.find(":")
        position += len(chunk) + 1
    return -1

def unescape(text):
    return "\\".join([
        part.replace("\\n", " ").replace("\\N", " ").replace("\\,", ",").replace("\\;", ";")
        for part in text.split("\\\\")
    ])

def to_int(text):
    text = text.strip()
    digits = text.lstrip("+-")
    if not digits.isdigit() or len(text) - len(digits) > 1:
        return None
    return -int(digits) if text.startswith("-") else int(digits)

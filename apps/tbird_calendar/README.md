# tbird-calendar — Tronbyt app

A 64×32 [Tronbyt](https://github.com/tronbyt)/Tidbyt app that merges up to
four Google (or any iCal) calendars into one color-coded agenda, and escalates
as your next meeting gets close:

| Stage | When (defaults) | What you see |
|---|---|---|
| Next up | otherwise, if something's left today | calendar icon with today's date, then the next meeting with a countdown in its calendar's color (NOW / ENDS when one is running) |
| All done | nothing left today | "All done!" plus the next event coming up |
| Next three | alternates with the above (setting **Views**) | the next three events: colored bar, time in the calendar's color, title; header names the day |
| Heads-up | ≤ 10 min before | full-screen `IN 8 MIN`, title, start time, draining bar |
| Urgent | ≤ 2 min before → 1 min after start | same, flashing (inverted every 0.5 s); `NOW` at start |

Feeds are downloaded and parsed **inside the app** (RRULE, EXDATE, moved
instances, TZID/VTIMEZONE, DTEND/DURATION). Unlike Universal iCal, your
Google secret iCal URL is never sent to a third-party service.

An amber pixel in the top-right corner means one of the calendars failed to load.

## Two ways to run it

**A. Web UI app (alerts only during rotation).** Add the app in the Tronbyt
web UI and fill in the calendar URLs. Heads-up/urgent views show whenever
the app's turn comes up in the rotation. Two ways to get it there:

- **Custom apps repo (updates itself).** Connect this repo once (see the
  [root README](../../README.md)); the app appears as **tbird-calendar**.
- **One-off upload.** Upload `tbird_calendar.star` in the web UI.
  Re-upload after every change.

**B. Companion container (recommended: real interrupts).** A tiny container
on the same box as tronbyt-server (`docker/` here) downloads the feeds every
5 min and, every minute, renders the app:

- keeps the app's rotation slot current (`/push`, `background: true`), and
- the first minute an event enters heads-up, and again when it enters
  urgent, pushes with `background: false` + a sound, so the display **drops
  whatever it's showing** and shows the countdown.

With B you don't install anything in the web UI. The pushed slot shows up in
the rotation by itself, and the calendar URLs live only in the container's env.

### Setup (B)

```
# run from the repo root
docker build -f apps/tbird_calendar/docker/Dockerfile -t tbirdcalendar .   # arm64 on a Pi, amd64 on a PC
cp apps/tbird_calendar/docker/env.example apps/tbird_calendar/docker/.env  # fill in; keep out of git
docker run -d --name tbirdcalendar --restart unless-stopped --env-file apps/tbird_calendar/docker/.env tbirdcalendar
docker logs -f tbirdcalendar
```

Google calendar URLs: Google Calendar → Settings → pick the calendar →
*Integrate calendar* → **Secret address in iCal format**. Shared calendars
you don't own may only have a public address, or none at all.

## Development

```
pixlet render apps/tbird_calendar/tbird_calendar.star dev_mock=agenda --format gif --magnify 8 -o apps/tbird_calendar/previews/agenda.gif
pixlet render apps/tbird_calendar/tbird_calendar.star self_test=true dev_mock=agenda -o /tmp/x.webp   # parser asserts
pixlet render apps/tbird_calendar/tbird_calendar.star dev_mock=urgent mode=alert -o /tmp/a.webp       # 0 bytes = no alert
pixlet serve apps/tbird_calendar/tbird_calendar.star                                                # live config UI
```

`dev_mock` presets: `nextup`, `agenda` (in a meeting), `done`, `allday`, `headsup`, `urgent`, `now`, `empty`. `layout=nextup|list|both` picks the view.
Previews of each are in `previews/`.

## Credits

The iCalendar parser is adapted from tronbyt/apps' *Next Event* (Apache-2.0).
See `NOTICE`.

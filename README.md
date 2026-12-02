# tronbyt-apps

My Tronbyt/Tidbyt apps, laid out as a **tronbyt-server custom apps
repository**: one repo, any number of apps, all showing up in the web UI's
app list.

| App | What it does |
|---|---|
| [tbird-calendar](apps/tbird_calendar/) | Up to 4 Google/iCal calendars as one agenda; countdown + flashing alert before meetings, with an optional companion that interrupts the display |

## Connect this repo to tronbyt-server (once)

1. The repo is private, so the server needs a GitHub token that can read it.
   GitHub → Settings → Developer settings → Fine-grained tokens → new token
   scoped to **only this repository**, **Contents: Read-only**. Set it as
   `GITHUB_TOKEN` on the tronbyt-server container (never in this repo) and
   restart the container.
2. Web UI → your user settings → custom apps repository URL:
   `https://github.com/taylorbird/tronbyt-apps.git`
3. Every app below `apps/` now appears in the app list. Pushes to `main`
   reach the server when the repo is refreshed: re-save the URL, or set
   `CUSTOM_APPS_AUTO_REFRESH=true` on the server (every 12 h).

## Adding an app

tronbyt-server lists each folder in `apps/` as one app. In each folder it
reads only the top level:

```
apps/<id>/            folder name = the app's ID on the server
  <name>.star         the app (exactly one .star at this level)
  manifest.yaml       name, summary, desc, author (name is what the list shows)
  <name>.webp         preview shown in the app list (optional)
  ...                 anything else (docs, previews/, docker/) is ignored
```

Anything an app needs besides the `.star` (companion containers, notes,
preview GIFs) lives inside that app's folder.

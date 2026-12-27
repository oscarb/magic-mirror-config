---
name: update-magic-mirror
description: >-
  Automates upgrading MagicMirror² in this repository when a new karsten13/magicmirror
  Docker image or upstream MagicMirror release is available. Use whenever the user asks
  to update or upgrade MagicMirror, sync MMM-My-Calendar or CSS/config with a new
  MagicMirror release, check what changed in a new release, or verify an upgrade with
  warning checks and screenshots.
---

# Update MagicMirror² Workflow

This repository mounts `./css`, `./config`, and `./modules` into the `magic-mirror` container (`karsten13/magicmirror:latest`) managed via `docker-compose` (`COMPOSE_FILE` is configured in the host environment).

Because `css/` shadows `/opt/magic_mirror/css` inside the container and `modules/MMM-My-Calendar/` is a customized fork of MagicMirror's built-in `calendar` module (weekly 7-day grid + Swedish red/flag days), upgrades require syncing upstream changes without overwriting custom code.

Before modifying any files, read [customizations-and-history.md](./references/customizations-and-history.md) for the exact file-by-file map of custom vs. upstream code and known upgrade traps.

---

## Step 1: Pre-Flight & Pull Target Image

1. Check `git status` and `git diff` from the repository root so uncommitted work (e.g. local fixes in `MMM-My-Calendar.js` or `swedish_days.json`) is preserved and accounted for.
2. Check the currently running container version vs. local baseline:
   ```bash
   docker exec magic-mirror node -p "require('/opt/magic_mirror/package.json').version"
   ```
3. Only pull a newer Docker image when the user wants to upgrade to the latest release (skip `pull` if syncing repo files to an image already pulled/running; `COMPOSE_FILE` is already set in the environment so `-f` is not needed):
   ```bash
   docker-compose pull magic-mirror
   ```

## Step 2: Extract Mint Upstream Files & Inspect Deltas

Run [extract-upstream.sh](./scripts/extract-upstream.sh) to extract untouched upstream files (`css/`, `defaultmodules/`, `__config/`, `package.json`, `index.html`, `js/vendor.js`) from `karsten13/magicmirror:latest` into a scratch directory and print a delta report against `modules/default-save/` (last synced upstream snapshot) and current workspace files:

```bash
./.agents/skills/update-magic-mirror/scripts/extract-upstream.sh /tmp/mm-upstream
```

Review the script output carefully:
- **Upstream `calendar` delta** (`modules/default-save/calendar` → upstream `defaultmodules/calendar`): every upstream bugfix, refactor, added/deleted file, or changed internal data structure.
- **Upstream `css/` delta**: changes to `css/main.css` AND any new files in `css/` (e.g. `roboto.css`, `font-awesome.css`).
- **Upstream `clock`, `alert`, `newsfeed` deltas**: check whether DOM structure or class names used in `css/custom.css` changed.
- **Swedish days year check**: if `swedish_days.json` is for a previous year, refresh it via `./modules/MMM-My-Calendar/updateswedishdays.sh`.

## Step 3: Sync Upstream-Only Files

1. **`css/` directory (shadowed bind mount)**:
   - `css/main.css` has **no custom edits**—copy mint upstream `css/main.css` over `css/main.css`.
   - Copy **all** other upstream stylesheet files present in `/tmp/mm-upstream/css/` (such as `roboto.css`, `font-awesome.css`, etc.) into `css/` so browser `<link>` tags never 404.
   - Copy `__config/custom.css.sample` → `css/custom.css.sample` and `__config/config.js.sample` → `config/config.js.sample` if updated.
   - **Never overwrite `css/custom.css`**. Instead, if `defaultmodules/clock` or `index.html` region containers changed DOM selectors, update selectors in `css/custom.css` accordingly.

2. **`modules/MMM-My-Calendar/` pure upstream files**:
   - Copy pure upstream files (`calendarfetcher.js`, `calendarutils.js`, `debug.js`, `windowsZones.json`, `calendarfetcherutils.js`) from `/tmp/mm-upstream/defaultmodules/calendar/`, verifying `require(...)` paths:
     - Since `modules/MMM-My-Calendar` and `defaultmodules/calendar` are both 2 directories deep under `/opt/magic_mirror`, `require("logger")`, `require("#http_fetcher")`, and `require("../../js/...")` work identically. Watch out only if any file uses `../../../js/...` (change to `../../js/...`).
   - Check if upstream added new helper files to `defaultmodules/calendar/` (as happened with `calendarfetcherutils.js` in v2.25.0) or deleted obsolete ones, and mirror that in `modules/MMM-My-Calendar/`.

## Step 4: Merge Customizations into Hybrid Files

Consult [customizations-and-history.md](./references/customizations-and-history.md) for exact code blocks and invariants when updating these files:

1. **`modules/MMM-My-Calendar/node_helper.js`**:
   - Start from mint upstream `defaultmodules/calendar/node_helper.js` and re-apply the two Swedish-calendar additions:
     - `const swedishDays = require("./swedish_days.json");` at top.
     - `else if (notification === "ADD_SWEDISH_CALENDAR")` branch sending `this.sendSocketNotification("SWEDISH_DAYS", { data: swedishDays });`.

2. **`modules/MMM-My-Calendar/MMM-My-Calendar.js`**:
   - Start from mint upstream `defaultmodules/calendar/calendar.js` (or apply upstream diffs cleanly) and ensure all **6 custom areas** are intact and compatible with any upstream internal changes:
     1. `Module.register("MMM-My-Calendar", {` header & registration name.
     2. Custom `defaults`: `numberOfDays: 7`, `pastDaysCount: 1`, `fetchInterval: 5 * 60 * 1000`, `animationSpeed: 1000`, `broadcastPastEvents: true`, and safe `limitDays` handling (**watch out** for upstream `limitDays` loops in `createEventList`—see trap note in reference doc!).
     3. `start()`: `this.swedishDays = {}; this.fetchSwedishDays();`.
     4. `socketNotificationReceived`: allow `notification === "SWEDISH_DAYS"` past the `this.identifier !== payload.id` check and assign `this.swedishDays = payload.data`.
     5. `getDom()`: keep upstream early error/empty-loading returns, then use the `// Begin WEEKLY TABLE` … `// End WEEKLY TABLE` 7-column table renderer. Verify every helper called inside `getDom()` (`this.createEventList(true)`, `CalendarUtils.capFirst(...)`, `this.colorForUrl(...)`, and event object fields `startDate`, `endDate`, `fullDayEvent`, `title`, `url`) still matches upstream signatures and data shapes.
     6. `fetchSwedishDays ()` method sending `"ADD_SWEDISH_CALENDAR"`.

3. **`modules/MMM-My-Calendar/calendar.css`**:
   - Keep `.MMM-My-Calendar` custom weekly table and `.redDay` / `.fullDayEvent` styles intact.

4. **`config/config.js`**:
   - `config/config.js` is tracked in git using `${ENV_VAR}` placeholders, which MagicMirror substitutes **in memory at runtime** from `./secrets.env`.
   - If upstream deprecates any config option, update `config/config.js` while keeping all `${ENV_VAR}` placeholders intact.
   - **Never print, log, or commit secrets** from `secrets.env` (or `config/config.js-old`).

5. **Update baseline snapshot (`modules/default-save/`)**:
   - Once `MMM-My-Calendar` is aligned, sync upstream `defaultmodules/` into `modules/default-save/` (with writable permissions in case container UID `1000` owned prior files) so git tracks the exact upstream baseline for the next upgrade:
     ```bash
     docker run --rm --user root -v "$(pwd)/modules:/m" --entrypoint sh karsten13/magicmirror:latest -c 'rm -rf /m/default-save && cp -R /opt/magic_mirror/defaultmodules /m/default-save && chmod -R a+rwX /m/default-save'
     ```

6. **Optional third-party sub-repositories**:
   - Only update `modules/MMM-OpenWeatherMapForecast`, `modules/MMM-Skolmaten`, or `modules/MMM-AccuWeatherForecast` if requested or if broken by a MagicMirror update. If updating `MMM-OpenWeatherMapForecast`, **preserve the custom `"7c"` PNG iconset** (`icons/7c/*.png` and `"7c"` entry in `MMM-OpenWeatherMapForecast.js`).

## Step 5: Recreate Container & Run Full Verification

1. Restart or recreate the `magic-mirror` container so server-side helpers (`node_helper.js`, `calendarfetcher*.js`) reload:
   ```bash
   docker-compose up -d --force-recreate magic-mirror
   ```
2. Run [verify-upgrade.sh](./scripts/verify-upgrade.sh), passing a path **outside the repository** (such as `/tmp/magic-mirror-verify.png` or the conversation's scratch directory) for the verification screenshot so personal calendar events shown on the mirror are never written inside the git working tree:
   ```bash
   ./.agents/skills/update-magic-mirror/scripts/verify-upgrade.sh /tmp/magic-mirror-verify.png
   ```
   Under the hood, Stage 5 of `verify-upgrade.sh` runs an ephemeral `ghcr.io/puppeteer/puppeteer:latest` container on the `magic-mirror` Docker network (or run this command directly if re-taking a standalone screenshot/console check):
   ```bash
   MM_NET="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' magic-mirror | awk '{print $1}')"
   MM_TZ="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' magic-mirror | sed -n 's/^TZ=//p' | head -n 1)"
   docker run --init --cap-add=SYS_ADMIN --rm --network "${MM_NET}" \
     -e TZ="${MM_TZ:-UTC}" \
     -v /tmp:/out \
     ghcr.io/puppeteer/puppeteer:latest node -e '
       const puppeteer = require("puppeteer");
       (async () => {
         const browser = await puppeteer.launch({ args: ["--no-sandbox", "--disable-dev-shm-usage"] });
         const page = await browser.newPage();
         await page.setViewport({ width: 1024, height: 1366 });
         page.on("console", m => ["warning", "error"].includes(m.type()) && console.log(m.type(), m.text()));
         page.on("pageerror", e => console.log("pageerror", e.message));
         page.on("response", r => r.status() >= 400 && console.log("http", r.status(), r.url()));
         await page.goto("http://magic-mirror:8080", { waitUntil: "networkidle2", timeout: 30000 });
         await new Promise(r => setTimeout(r, 8000));
         await page.screenshot({ path: "/out/magic-mirror-verify.png" });
         await browser.close();
       })();
     '
   ```
3. Inspect both the script's text report AND view the generated PNG screenshot using `read_file`:
   - **Zero new warnings/errors**:
     - `node --check` passes on all custom JS files.
     - `npm run config:check` reports no syntax, module structure, or deprecation errors/warnings.
     - Container logs (`docker logs`) show no new `[WARN]` or `[ERROR]` lines from MagicMirror core or `MMM-My-Calendar`, and confirm `ADD_SWEDISH_CALENDAR` + `Calendar-Fetcher: Broadcasting ... events`.
     - Headless Chromium console output shows **zero** HTTP 404/MIME stylesheet errors, **zero** `PAGEERROR` exceptions, and **zero** new `[BROWSER WARNING]` deprecation messages.
   - **Visual check on screenshot**:
     - Top-left: Quicksand digital clock (`HH:mm`) above Swedish date and `vecka <W>`.
     - Top-right: Weather icon (`7c` PNG) and temperature (`feelslike` and `.summary` hidden).
     - Upper third: 7-column weekly calendar table with Swedish weekday headers, red styling on Sundays/holidays (`redDay`), `🇸🇪` on flag days, colored pill backgrounds on full-day events, and colored text on timed events.
     - Lower third: Remote compliment text rendered cleanly.
     - Bottom bar: Swedish newsfeed headline (and school lunch when active).

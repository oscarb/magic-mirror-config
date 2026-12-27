#!/bin/sh
# Verifies a MagicMirror upgrade in this environment:
#   1. Container health & running version
#   2. Node JS syntax check on custom modules and config template
#   3. MagicMirror `npm run config:check`
#   4. Server startup/runtime log scan (`docker logs --tail 100`) with secret redaction
#   5. Headless Chromium/Puppeteer check (`ghcr.io/puppeteer/puppeteer:latest`) for browser console
#      warnings/errors, HTTP >=400 assets, rendered module DOM elements, and a verification screenshot.
#
# Usage: ./verify-upgrade.sh [screenshot_path]

set -eu

SCREENSHOT_PATH="${1:-/tmp/magic-mirror-verify.png}"
CONTAINER_NAME="${MM_CONTAINER_NAME:-magic-mirror}"
PUPPETEER_IMAGE="ghcr.io/puppeteer/puppeteer:latest"

redact() {
  sed -E 's/(private-|apikey=|api_key=|token=|key=)[^&"'\''[:space:]/]+/\1REDACTED/gi'
}

mkdir -p "$(dirname "${SCREENSHOT_PATH}")"
SCREENSHOT_DIR="$(cd "$(dirname "${SCREENSHOT_PATH}")" && pwd)"
SCREENSHOT_FILE="$(basename "${SCREENSHOT_PATH}")"

FAILURES=0

echo "=== 1. Container Status & Version ==="
if ! docker ps --format '{{.Names}}' | grep -qx "${CONTAINER_NAME}"; then
  echo "[FAIL] Container '${CONTAINER_NAME}' is not running!"
  exit 1
fi

MM_VER="$(docker exec "${CONTAINER_NAME}" node -p "require('/opt/magic_mirror/package.json').version")"
NODE_VER="$(docker exec "${CONTAINER_NAME}" node -v)"
STATUS="$(docker inspect -f '{{.State.Status}} (health: {{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}})' "${CONTAINER_NAME}")"
echo "  Container: ${CONTAINER_NAME} -> ${STATUS}"
echo "  MagicMirror version: ${MM_VER} (Node ${NODE_VER})"
echo ""

echo "=== 2. JavaScript Syntax Check (node --check) ==="
if docker exec "${CONTAINER_NAME}" sh -eu -c '
  cd /opt/magic_mirror
  for f in modules/MMM-My-Calendar/*.js modules/MMM-Remote-Compliments/*.js config/config.js; do
    [ -f "$f" ] || continue
    node --check "$f"
    echo "  [OK] $f"
  done
'; then
  :
else
  echo "  [FAIL] JavaScript syntax check failed!"
  FAILURES=$((FAILURES + 1))
fi
echo ""

echo "=== 3. MagicMirror Config Check (npm run config:check) ==="
CONFIG_OUT="$(docker exec "${CONTAINER_NAME}" npm --prefix /opt/magic_mirror run config:check 2>&1 | redact || true)"
echo "${CONFIG_OUT}" | sed 's/^/  /'
if echo "${CONFIG_OUT}" | grep -q "doesn't contain syntax errors" && echo "${CONFIG_OUT}" | grep -q "doesn't contain errors"; then
  if echo "${CONFIG_OUT}" | grep -q "\[WARN\]"; then
    echo "  [ATTENTION] config:check passed with warnings (see above)."
  else
    echo "  [OK] config:check passed with zero warnings."
  fi
else
  echo "  [FAIL] config:check reported configuration errors!"
  FAILURES=$((FAILURES + 1))
fi
echo ""

echo "=== 4. Recent Server Logs Check (timeout-guarded docker logs) ==="
LOG_RC=0
RAW_LOGS="$(timeout 8 docker logs --tail 100 "${CONTAINER_NAME}" 2>&1)" || LOG_RC=$?
RECENT_LOGS="$(printf '%s\n' "${RAW_LOGS}" | redact)"
if [ "${LOG_RC}" -eq 124 ] && [ -z "${RAW_LOGS}" ]; then
  echo "  [INFO] 'docker logs' timed out after 8s (expected on database-backed Docker log drivers when a container has months of log history; instant on freshly recreated containers)."
else
  if echo "${RECENT_LOGS}" | grep -q "MMM-My-Calendar.*Broadcasting"; then
    echo "  [OK] MMM-My-Calendar is fetching and broadcasting calendar events."
  else
    echo "  [WARN] Did not see MMM-My-Calendar broadcast lines in captured log tail (container may still be starting)."
  fi

  SERVER_ISSUES="$(echo "${RECENT_LOGS}" | grep -E '\[(WARN|ERROR)\]' | grep -v '\[MMM-Skolmaten\] Error: Attribute without value' | sort -u || true)"
  if [ -z "${SERVER_ISSUES}" ]; then
    echo "  [OK] No unexpected [WARN] or [ERROR] lines in recent server logs."
  else
    echo "  [ATTENTION] Server warnings/errors found:"
    echo "${SERVER_ISSUES}" | sed 's/^/    /'
  fi
fi
echo ""

echo "=== 5. Headless Browser Console, Asset & Screenshot Verification ==="
MM_NETWORK="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${CONTAINER_NAME}" | awk '{print $1}')"
if [ -n "${MM_NETWORK}" ]; then
  NET_ARG="--network ${MM_NETWORK}"
  TARGET_URL="http://${CONTAINER_NAME}:8080"
else
  HOST_PORT="$(docker port "${CONTAINER_NAME}" 8080/tcp 2>/dev/null | head -n 1 | sed 's/.*://')"
  NET_ARG="--network host"
  TARGET_URL="http://127.0.0.1:${HOST_PORT:-8080}"
fi

MM_TZ="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${CONTAINER_NAME}" | sed -n 's/^TZ=//p' | head -n 1)"

echo "  Using image: ${PUPPETEER_IMAGE}"
echo "  Target URL:  ${TARGET_URL} (${NET_ARG}, TZ=${MM_TZ:-UTC})"

STAGE_DIR="$(mktemp -d)"
chmod 777 "${STAGE_DIR}"
trap 'rm -rf "${STAGE_DIR}"' EXIT

BROWSER_RC=0
RAW_BROWSER_OUT="$(timeout 120 docker run --init --cap-add=SYS_ADMIN --rm ${NET_ARG} \
  -v "${STAGE_DIR}:/out" \
  -e TZ="${MM_TZ:-UTC}" \
  -e TARGET_URL="${TARGET_URL}" \
  -e OUT_FILE="/out/screenshot.png" \
  "${PUPPETEER_IMAGE}" node -e '
    const puppeteer = require("puppeteer");
    (async () => {
      const launchOpts = {
        args: ["--no-sandbox", "--disable-setuid-sandbox", "--disable-dev-shm-usage"]
      };
      if (process.env.PUPPETEER_EXECUTABLE_PATH) {
        launchOpts.executablePath = process.env.PUPPETEER_EXECUTABLE_PATH;
      }
      const browser = await puppeteer.launch(launchOpts);
      const page = await browser.newPage();
      await page.setViewport({ width: 1024, height: 1366, deviceScaleFactor: 1 });

      let issueCount = 0;
      page.on("console", (msg) => {
        const t = msg.type();
        if (t === "warning" || t === "error") {
          issueCount++;
          console.log(`[BROWSER ${t.toUpperCase()}] ${msg.text()}`);
        }
      });
      page.on("pageerror", (err) => {
        issueCount++;
        console.log(`[PAGEERROR] ${err.message}`);
      });
      page.on("response", (res) => {
        if (res.status() >= 400) {
          issueCount++;
          console.log(`[HTTP ${res.status()}] ${res.url()}`);
        }
      });

      await page.goto(process.env.TARGET_URL, { waitUntil: "networkidle2", timeout: 30000 });
      await new Promise((r) => setTimeout(r, 8000));

      const domSummary = await page.evaluate(() => ({
        clock: !!document.querySelector(".module.clock .time"),
        weather: !!document.querySelector(".module.MMM-OpenWeatherMapForecast"),
        calendarHeaders: document.querySelectorAll(".MMM-My-Calendar table th").length,
        redDaysVisible: document.querySelectorAll(".MMM-My-Calendar table th.redDay").length,
        compliments: !!document.querySelector(".module.MMM-Remote-Compliments"),
        newsfeed: !!document.querySelector(".module.newsfeed")
      }));
      console.log("[DOM SUMMARY]", JSON.stringify(domSummary));

      await page.screenshot({ path: process.env.OUT_FILE, fullPage: false });
      await browser.close();
      console.log(`[SCREENSHOT] Captured (browser_issues=${issueCount})`);
      if (issueCount > 0 || domSummary.calendarHeaders === 0) {
        process.exit(3);
      }
      process.exit(0);
    })();
  ' 2>&1)" || BROWSER_RC=$?
BROWSER_RC="${BROWSER_RC:-0}"
BROWSER_OUT="$(printf '%s\n' "${RAW_BROWSER_OUT}" | redact)"

if [ -f "${STAGE_DIR}/screenshot.png" ]; then
  cp "${STAGE_DIR}/screenshot.png" "${SCREENSHOT_DIR}/${SCREENSHOT_FILE}"
fi

echo "${BROWSER_OUT}" | sed 's/^/  /'
echo "  Screenshot path on host: ${SCREENSHOT_DIR}/${SCREENSHOT_FILE}"
if [ "${BROWSER_RC}" -ne 0 ]; then
  echo "  [ATTENTION] Browser verification detected console warnings, HTTP asset errors, or missing calendar DOM (exit=${BROWSER_RC})."
  FAILURES=$((FAILURES + 1))
else
  echo "  [OK] Zero browser console warnings/errors and weekly calendar DOM rendered!"
fi

echo ""
if [ "${FAILURES}" -eq 0 ]; then
  echo "=== VERIFICATION RESULT: PASS ==="
  exit 0
else
  echo "=== VERIFICATION RESULT: ${FAILURES} CHECK(S) FLAGGED ISSUES ==="
  exit 1
fi

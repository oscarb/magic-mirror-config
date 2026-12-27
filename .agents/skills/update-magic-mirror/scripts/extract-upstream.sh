#!/bin/sh
# Extracts mint upstream files from karsten13/magicmirror Docker image (bypassing host volume mounts)
# and prints a structured upgrade delta report against the workspace and modules/default-save/.
#
# Usage: ./extract-upstream.sh [output_dir] [docker_image]

set -eu

REPO_ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
OUT_DIR="${1:-/tmp/mm-upstream}"
IMAGE="${2:-karsten13/magicmirror:latest}"

echo "=== Extracting mint upstream files from ${IMAGE} into ${OUT_DIR} ==="
rm -rf "${OUT_DIR}"
mkdir -p "${OUT_DIR}"

docker run --rm --entrypoint sh "${IMAGE}" -c '
  cd /opt/magic_mirror
  PATHS="package.json index.html CHANGELOG.md css"
  [ -d __config ] && PATHS="$PATHS __config"
  [ -d config ] && PATHS="$PATHS config"
  [ -f js/vendor.js ] && PATHS="$PATHS js/vendor.js"
  if [ -d defaultmodules ]; then
    PATHS="$PATHS defaultmodules"
  elif [ -d __modules/default ]; then
    PATHS="$PATHS __modules/default"
  elif [ -d modules/default ]; then
    PATHS="$PATHS modules/default"
  fi
  tar -cf - $PATHS
' | tar -C "${OUT_DIR}" -xf -

UPSTREAM_VERSION="$(sed -n 's/.*"version":[[:space:]]*"\([^"]*\)".*/\1/p' "${OUT_DIR}/package.json" | head -n 1)"
if [ -d "${OUT_DIR}/defaultmodules" ]; then
  UPSTREAM_DEFAULT_MODS="${OUT_DIR}/defaultmodules"
elif [ -d "${OUT_DIR}/__modules/default" ]; then
  UPSTREAM_DEFAULT_MODS="${OUT_DIR}/__modules/default"
else
  UPSTREAM_DEFAULT_MODS="${OUT_DIR}/modules/default"
fi

echo "Extracted MagicMirror upstream version: ${UPSTREAM_VERSION}"
echo "Upstream default modules directory:     ${UPSTREAM_DEFAULT_MODS}"
echo ""

echo "=== 1. CSS Directory Check (shadowed by ./css bind mount) ==="
echo "Upstream css/ files:"
ls -1 "${OUT_DIR}/css" | sed 's/^/  - /'
echo "Missing from workspace ./css/:"
MISSING_CSS=0
for f in "${OUT_DIR}/css/"*; do
  base="$(basename "$f")"
  if [ ! -e "${REPO_ROOT}/css/${base}" ]; then
    echo "  [MISSING] css/${base}"
    MISSING_CSS=1
  fi
done
[ "${MISSING_CSS}" -eq 0 ] && echo "  (none)"

echo ""
echo "Diff stat for css/main.css (workspace vs. upstream ${UPSTREAM_VERSION}):"
if diff -u "${REPO_ROOT}/css/main.css" "${OUT_DIR}/css/main.css" > "${OUT_DIR}/main.css.diff"; then
  echo "  css/main.css is identical to upstream."
else
  wc -l < "${OUT_DIR}/main.css.diff" | xargs -I{} echo "  css/main.css differs ({} diff lines -> see ${OUT_DIR}/main.css.diff)"
fi
echo ""

echo "=== 2. Upstream Calendar Delta (modules/default-save/calendar -> upstream ${UPSTREAM_VERSION}) ==="
if [ -d "${REPO_ROOT}/modules/default-save/calendar" ]; then
  diff -rq "${REPO_ROOT}/modules/default-save/calendar" "${UPSTREAM_DEFAULT_MODS}/calendar" || true
  diff -ru "${REPO_ROOT}/modules/default-save/calendar" "${UPSTREAM_DEFAULT_MODS}/calendar" > "${OUT_DIR}/upstream-calendar-delta.diff" || true
  echo "Full upstream calendar diff written to: ${OUT_DIR}/upstream-calendar-delta.diff"
else
  echo "  modules/default-save/calendar not found; skipping baseline delta."
fi
echo ""

echo "=== 3. Active Default Modules Delta (clock, alert, newsfeed vs. modules/default-save) ==="
for mod in clock alert newsfeed; do
  if [ -d "${REPO_ROOT}/modules/default-save/${mod}" ] && [ -d "${UPSTREAM_DEFAULT_MODS}/${mod}" ]; then
    CHANGES="$(diff -rq "${REPO_ROOT}/modules/default-save/${mod}" "${UPSTREAM_DEFAULT_MODS}/${mod}" || true)"
    if [ -z "${CHANGES}" ]; then
      echo "  [${mod}] unchanged since baseline"
    else
      echo "  [${mod}] changed since baseline:"
      echo "${CHANGES}" | sed 's/^/    /'
    fi
  fi
done
echo ""

echo "=== 4. MMM-My-Calendar vs. Mint Upstream Calendar (${UPSTREAM_VERSION}) ==="
for f in "${UPSTREAM_DEFAULT_MODS}/calendar/"*; do
  base="$(basename "$f")"
  target="${base}"
  [ "${base}" = "calendar.js" ] && target="MMM-My-Calendar.js"
  if [ ! -e "${REPO_ROOT}/modules/MMM-My-Calendar/${target}" ]; then
    echo "  [NEW UPSTREAM FILE] ${base} is missing from modules/MMM-My-Calendar/"
  elif diff -q "${f}" "${REPO_ROOT}/modules/MMM-My-Calendar/${target}" >/dev/null 2>&1; then
    echo "  [IDENTICAL]         ${target}"
  else
    LINES="$(diff -u "${f}" "${REPO_ROOT}/modules/MMM-My-Calendar/${target}" | wc -l)"
    echo "  [DIFFERS]           ${target} (${LINES} diff lines vs upstream ${base})"
  fi
done
echo ""

echo "=== 5. Swedish Red/Flag Days Year Check ==="
CURRENT_YEAR="$(date +'%Y')"
SWEDISH_YEAR="$(sed -n 's/.*"startdatum":[[:space:]]*"\([0-9]\{4\}\).*/\1/p' "${REPO_ROOT}/modules/MMM-My-Calendar/swedish_days.json" | head -n 1)"
echo "  Current year: ${CURRENT_YEAR} | swedish_days.json year: ${SWEDISH_YEAR:-unknown}"
if [ "${SWEDISH_YEAR:-}" != "${CURRENT_YEAR}" ]; then
  echo "  [ACTION NEEDED] Run ./modules/MMM-My-Calendar/updateswedishdays.sh to update swedish_days.json for ${CURRENT_YEAR}!"
fi

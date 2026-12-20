#!/usr/bin/env bash
set -euo pipefail

REPO="pyjamacafe/DemoRig"
APP_NAME="DemoRig.app"
LEGACY_APP_NAME="ScreenScribble.app"
LEGACY_BUNDLE_ID="com.screenscribble.app"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
TARGET_APP="${INSTALL_DIR}/${APP_NAME}"
LEGACY_APP="${INSTALL_DIR}/${LEGACY_APP_NAME}"
REQUESTED_VERSION="${1:-${VERSION:-}}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: DemoRig is a macOS application." >&2
  exit 1
fi

fetch_text() {
  local url="$1"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO- "$url"
  else
    echo "Error: Neither curl nor wget is available." >&2
    exit 1
  fi
}

download_file() {
  local url="$1"
  local dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fL --progress-bar "$url" -o "$dest"
  else
    wget -q --show-progress "$url" -O "$dest"
  fi
}

if [[ -n "$REQUESTED_VERSION" ]]; then
  if [[ ! "$REQUESTED_VERSION" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
    echo "Error: Invalid version '${REQUESTED_VERSION}'. Expected SemVer (e.g. 1.2.3 or v1.2.3)." >&2
    exit 1
  fi
  TAG="v${REQUESTED_VERSION#v}"
  API_URL="https://api.github.com/repos/${REPO}/releases/tags/${TAG}"
else
  API_URL="https://api.github.com/repos/${REPO}/releases/latest"
fi

echo "==> Checking GitHub Releases (${REPO})..."
RELEASE_JSON="$(fetch_text "$API_URL")"

ZIP_URL=""
CHECKSUM_URL=""
if command -v python3 >/dev/null 2>&1; then
  PARSED_URLS="$(
    printf '%s' "$RELEASE_JSON" | REPO="$REPO" python3 -c '
import json, os, re, sys
try:
    data = json.load(sys.stdin)
except Exception as exc:
    print(f"Error: Failed to parse GitHub release JSON: {exc}", file=sys.stderr)
    sys.exit(1)
repo = os.environ["REPO"]
allowed_prefix = f"https://github.com/{repo}/releases/download/"

def is_ios_asset(lower_name: str) -> bool:
    if lower_name.endswith(".ipa"):
        return True
    tokens = [t for t in re.split(r"[^a-z0-9]+", lower_name) if t]
    return any(t == "ios" or (t.startswith("ios") and t[3:].isdigit()) for t in tokens)

zip_candidates = []
checksum_exact = ""
checksum_fallback = ""
for asset in data.get("assets") or []:
    if not isinstance(asset, dict):
        continue
    name = asset.get("name") or ""
    lower = name.lower()
    url = asset.get("browser_download_url") or ""
    if not url.startswith(allowed_prefix):
        continue
    if lower.endswith(".zip") and not is_ios_asset(lower):
        zip_candidates.append((lower, url))
    if not checksum_exact and lower == "sha256sums.txt":
        checksum_exact = url
    elif not checksum_fallback and "sha256" in lower:
        checksum_fallback = url

zip_url = next((u for n, u in zip_candidates if "macos" in n), "") or (zip_candidates[0][1] if zip_candidates else "")
checksum_url = checksum_exact or checksum_fallback
print(zip_url)
print(checksum_url)
'
  )"
  ZIP_URL="$(printf '%s\n' "$PARSED_URLS" | sed -n '1p')"
  CHECKSUM_URL="$(printf '%s\n' "$PARSED_URLS" | sed -n '2p')"
else
  ZIP_URL="$(
    { printf '%s\n' "$RELEASE_JSON" \
      | grep -Eio "\"browser_download_url\"[[:space:]]*:[[:space:]]*\"https://github\.com/${REPO}/releases/download/[^\"]*macos[^\"]*\.zip\"" \
      | grep -Eio "https://github\.com/${REPO}/releases/download/[^\"]+\.zip" \
      | sed -n '1p'; } || true
  )"
  if [[ -z "$ZIP_URL" ]]; then
    ZIP_URL="$(
      { printf '%s\n' "$RELEASE_JSON" \
        | grep -Eo "\"browser_download_url\"[[:space:]]*:[[:space:]]*\"https://github\.com/${REPO}/releases/download/[^\"]+\.zip\"" \
        | grep -Eo "https://github\.com/${REPO}/releases/download/[^\"]+\.zip" \
        | grep -Eiv '(^|[^a-z0-9])ios[0-9]*([^a-z0-9]|$)' \
        | sed -n '1p'; } || true
    )"
  fi
  CHECKSUM_URL="$(
    { printf '%s\n' "$RELEASE_JSON" \
      | grep -Eio "\"browser_download_url\"[[:space:]]*:[[:space:]]*\"https://github\.com/${REPO}/releases/download/[^\"]*/SHA256SUMS\.txt\"" \
      | grep -Eio "https://github\.com/${REPO}/releases/download/[^\"]+" \
      | sed -n '1p'; } || true
  )"
  if [[ -z "$CHECKSUM_URL" ]]; then
    CHECKSUM_URL="$(
      { printf '%s\n' "$RELEASE_JSON" \
        | grep -Eio "\"browser_download_url\"[[:space:]]*:[[:space:]]*\"https://github\.com/${REPO}/releases/download/[^\"]*sha256[^\"]*\"" \
        | grep -Eio "https://github\.com/${REPO}/releases/download/[^\"]+" \
        | sed -n '1p'; } || true
    )"
  fi
fi

if [[ -z "$ZIP_URL" ]]; then
  echo "Error: Could not find a release .zip asset at ${API_URL}." >&2
  exit 1
fi

if [[ -z "$CHECKSUM_URL" ]]; then
  echo "Error: Could not find a SHA-256 checksum asset at ${API_URL}; refusing unverified install." >&2
  exit 1
fi

ZIP_NAME="$(basename "$ZIP_URL")"
if [[ -z "$ZIP_NAME" || "$ZIP_NAME" == *"/"* || "$ZIP_NAME" == *".."* ]]; then
  echo "Error: Invalid release archive filename '${ZIP_NAME}'." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
LOCAL_ZIP="${TMP_DIR}/release.zip"

echo "==> Downloading ${ZIP_NAME}..."
download_file "$ZIP_URL" "$LOCAL_ZIP"

echo "==> Verifying SHA-256 checksum..."
CHECKSUM_TEXT="$(fetch_text "$CHECKSUM_URL" | tr -d '\r')"
EXPECTED_SHA="$(
  { printf '%s\n' "$CHECKSUM_TEXT" \
    | awk -v file="$ZIP_NAME" '
      NF >= 2 {
        digest = tolower($1)
        sub(/^[ \t]*[^ \t]+[ \t]+/, "")
        sub(/[ \t]+$/, "")
        sub(/^\*/, "")
        sub(/^\.\//, "")
        if ($0 == file) {
          print digest
          exit
        }
      }
    '; } || true
)"

if [[ -z "$EXPECTED_SHA" ]]; then
  echo "Error: No SHA-256 checksum entry found for ${ZIP_NAME} in ${CHECKSUM_URL}." >&2
  exit 1
fi

if [[ ! "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]]; then
  echo "Error: Invalid SHA-256 digest '${EXPECTED_SHA}' for ${ZIP_NAME}." >&2
  exit 1
fi

ACTUAL_SHA="$(shasum -a 256 "$LOCAL_ZIP" | awk '{ print tolower($1) }')"
if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
  echo "Error: SHA-256 checksum mismatch for ${ZIP_NAME}." >&2
  echo "  Expected: ${EXPECTED_SHA}" >&2
  echo "  Actual:   ${ACTUAL_SHA}" >&2
  exit 1
fi
echo "    SHA-256 verified."

echo "==> Extracting ${APP_NAME}..."
ditto -x -k "$LOCAL_ZIP" "${TMP_DIR}/extracted"

EXTRACTED_APP="${TMP_DIR}/extracted/${APP_NAME}"
if [[ ! -d "$EXTRACTED_APP" || -L "$EXTRACTED_APP" || -L "${EXTRACTED_APP}/Contents" || -L "${EXTRACTED_APP}/Contents/MacOS" ]]; then
  echo "Error: ${APP_NAME} not found inside archive." >&2
  exit 1
fi

EXPECTED_BUNDLE_ID="com.demorig.app"
EXTRACTED_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${EXTRACTED_APP}/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$EXTRACTED_BUNDLE_ID" != "$EXPECTED_BUNDLE_ID" ]]; then
  echo "Error: Archive bundle identifier '${EXTRACTED_BUNDLE_ID}' does not match ${EXPECTED_BUNDLE_ID}; refusing to install." >&2
  exit 1
fi

# When invoked via sudo, run per-user operations (TCC reset, launch) as the invoking console user.
CONSOLE_USER=""
if [[ "${EUID:-$(id -u)}" -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
  CONSOLE_USER="$SUDO_USER"
fi

run_as_user() {
  if [[ -n "$CONSOLE_USER" ]]; then
    sudo -u "$CONSOLE_USER" "$@"
  else
    "$@"
  fi
}

echo "==> Installing to ${TARGET_APP}..."
# SIGTERM is handled gracefully by DemoRig (finalizes recordings, flushes whiteboards,
# restores Dock/Menu Bar), so allow generous time before giving up.
if pgrep -x DemoRig >/dev/null 2>&1; then
  echo "    Asking DemoRig to quit gracefully..."
  pkill -TERM -x DemoRig 2>/dev/null || true
fi
wait_count=0
while pgrep -x DemoRig >/dev/null 2>&1; do
  if [[ "$wait_count" -ge 300 ]]; then
    echo "Error: DemoRig did not exit within 30 seconds. Quit it manually (finish any recording) and re-run." >&2
    exit 1
  fi
  sleep 0.1
  wait_count=$((wait_count + 1))
done

HAD_LEGACY=0
if [[ -e "$LEGACY_APP" || -L "$LEGACY_APP" ]] || pgrep -x ScreenScribble >/dev/null 2>&1; then
  HAD_LEGACY=1
fi
if pgrep -x ScreenScribble >/dev/null 2>&1; then
  echo "    Asking legacy ScreenScribble to quit gracefully..."
  pkill -TERM -x ScreenScribble 2>/dev/null || true
fi
legacy_wait=0
while pgrep -x ScreenScribble >/dev/null 2>&1; do
  if [[ "$legacy_wait" -ge 300 ]]; then
    echo "Error: Legacy ScreenScribble did not exit within 30 seconds. Quit it manually (finish any recording) and re-run." >&2
    exit 1
  fi
  sleep 0.1
  legacy_wait=$((legacy_wait + 1))
done

if [[ ! -d "$INSTALL_DIR" ]]; then
  mkdir -p "$INSTALL_DIR" 2>/dev/null || sudo mkdir -p "$INSTALL_DIR"
fi

USE_SUDO=0
if [[ ! -w "$INSTALL_DIR" ]]; then
  USE_SUDO=1
fi

run_priv() {
  if [[ "$USE_SUDO" -eq 1 ]]; then
    sudo "$@"
  else
    "$@"
  fi
}

BACKUP_APP="${TARGET_APP}.backup.$$"
HAD_EXISTING=0
if [[ -e "$TARGET_APP" || -L "$TARGET_APP" ]]; then
  HAD_EXISTING=1
  run_priv rm -rf "$BACKUP_APP"
  run_priv mv "$TARGET_APP" "$BACKUP_APP"
fi

if ! (run_priv mv "$EXTRACTED_APP" "$TARGET_APP" 2>/dev/null || run_priv /usr/bin/ditto "$EXTRACTED_APP" "$TARGET_APP"); then
  echo "Error: Failed to install ${TARGET_APP}; restoring previous version..." >&2
  run_priv rm -rf "$TARGET_APP" || true
  if [[ "$HAD_EXISTING" -eq 1 && ( -e "$BACKUP_APP" || -L "$BACKUP_APP" ) ]]; then
    run_priv mv "$BACKUP_APP" "$TARGET_APP" || true
  fi
  exit 1
fi

if ! run_priv /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP"; then
  echo "Warning: Could not clear quarantine attributes on ${TARGET_APP}." >&2
fi
run_priv /bin/chmod -R a+rX "$TARGET_APP" || true
run_priv /bin/chmod +x "${TARGET_APP}/Contents/MacOS/"* 2>/dev/null || true

if [[ "$HAD_EXISTING" -eq 1 ]] && /usr/bin/codesign -dv "$TARGET_APP" 2>&1 | /usr/bin/grep '^Signature=adhoc$' >/dev/null; then
  BUNDLE_ID="$EXPECTED_BUNDLE_ID"
  echo "==> Resetting stale ad-hoc macOS permissions (Accessibility, Screen Recording, Camera, Microphone)..."
  for svc in Accessibility ScreenCapture Camera Microphone; do
    run_as_user /usr/bin/tccutil reset "$svc" "$BUNDLE_ID" 2>/dev/null || true
  done
fi

if [[ "$HAD_EXISTING" -eq 1 && ( -e "$BACKUP_APP" || -L "$BACKUP_APP" ) ]]; then
  run_priv rm -rf "$BACKUP_APP"
fi

if [[ "$HAD_LEGACY" -eq 1 ]]; then
  echo "==> Cleaning up legacy ScreenScribble installation and stale permissions..."
  if [[ -e "$LEGACY_APP" || -L "$LEGACY_APP" ]]; then
    run_priv rm -rf "$LEGACY_APP"
  fi
  for svc in Accessibility ScreenCapture Camera Microphone; do
    run_as_user /usr/bin/tccutil reset "$svc" "$LEGACY_BUNDLE_ID" 2>/dev/null || true
  done
fi

echo "==> Installed ${TARGET_APP}."

if [[ "${NO_LAUNCH:-0}" != "1" ]]; then
  echo "==> Launching DemoRig..."
  run_as_user open "$TARGET_APP"
fi

echo "Done! Press Cmd+Shift+A to toggle annotations (Cmd+Shift+K for Keystrokes)."

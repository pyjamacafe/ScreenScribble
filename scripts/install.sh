#!/usr/bin/env bash
set -euo pipefail

REPO="pyjamacafe/ScreenScribble"
APP_NAME="ScreenScribble.app"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
TARGET_APP="${INSTALL_DIR}/${APP_NAME}"
REQUESTED_VERSION="${1:-${VERSION:-}}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: ScreenScribble is a macOS application." >&2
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
  TAG="v${REQUESTED_VERSION#v}"
  API_URL="https://api.github.com/repos/${REPO}/releases/tags/${TAG}"
else
  API_URL="https://api.github.com/repos/${REPO}/releases/latest"
fi

echo "==> Checking GitHub Releases (${REPO})..."
RELEASE_JSON="$(fetch_text "$API_URL")"

ZIP_URL="$(
  printf '%s\n' "$RELEASE_JSON" \
    | grep -Eo "https://github\.com/${REPO}/releases/download/[^\"]+\.zip" \
    | sed -n '1p'
)"

if [[ -z "$ZIP_URL" ]]; then
  echo "Error: Could not find a release .zip asset at ${API_URL}." >&2
  exit 1
fi

CHECKSUM_URL="$(
  printf '%s\n' "$RELEASE_JSON" \
    | grep -Eo "https://github\.com/${REPO}/releases/download/[^\"]+SHA256\.txt" \
    | sed -n '1p' || true
)"

ZIP_NAME="$(basename "$ZIP_URL")"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Downloading ${ZIP_NAME}..."
download_file "$ZIP_URL" "${TMP_DIR}/${ZIP_NAME}"

if [[ -n "$CHECKSUM_URL" ]]; then
  echo "==> Verifying SHA-256 checksum..."
  EXPECTED_SHA="$(
    fetch_text "$CHECKSUM_URL" \
      | awk -v file="$ZIP_NAME" '$2 == file || $2 == "*"file { print $1; exit }'
  )"
  if [[ -n "$EXPECTED_SHA" ]]; then
    ACTUAL_SHA="$(shasum -a 256 "${TMP_DIR}/${ZIP_NAME}" | awk '{ print $1 }')"
    if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
      echo "Error: SHA-256 checksum mismatch for ${ZIP_NAME}." >&2
      echo "  Expected: ${EXPECTED_SHA}" >&2
      echo "  Actual:   ${ACTUAL_SHA}" >&2
      exit 1
    fi
    echo "    SHA-256 verified."
  fi
fi

echo "==> Extracting ${APP_NAME}..."
ditto -x -k "${TMP_DIR}/${ZIP_NAME}" "${TMP_DIR}/extracted"

if [[ ! -d "${TMP_DIR}/extracted/${APP_NAME}" ]]; then
  echo "Error: ${APP_NAME} not found inside archive." >&2
  exit 1
fi

echo "==> Installing to ${TARGET_APP}..."
pkill -x ScreenScribble 2>/dev/null || true

if [[ -w "$INSTALL_DIR" ]]; then
  rm -rf "$TARGET_APP"
  mv "${TMP_DIR}/extracted/${APP_NAME}" "$TARGET_APP"
  xattr -cr "$TARGET_APP"
else
  sudo rm -rf "$TARGET_APP"
  sudo mv "${TMP_DIR}/extracted/${APP_NAME}" "$TARGET_APP"
  sudo xattr -cr "$TARGET_APP"
fi

echo "==> Installed ${TARGET_APP} and cleared quarantine attributes."

if [[ "${NO_LAUNCH:-0}" != "1" ]]; then
  echo "==> Launching ScreenScribble..."
  open "$TARGET_APP"
fi

echo "Done! Press Cmd+Shift+A to toggle annotations (Cmd+Shift+K for Keystrokes)."

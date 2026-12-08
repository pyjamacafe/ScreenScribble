#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <new-version> (e.g. $0 1.1.0)"
  exit 1
fi

NEW_VERSION="${1#v}"
if [[ ! "$NEW_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "Error: Version must follow SemVer (e.g. 1.1.0 or 1.2.0-beta.1), got '$NEW_VERSION'"
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PBXPROJ="$ROOT_DIR/ScreenScribble.xcodeproj/project.pbxproj"

# Compute next integer build number from current CURRENT_PROJECT_VERSION
CURRENT_BUILD=$(grep -m1 "CURRENT_PROJECT_VERSION = " "$PBXPROJ" | /usr/bin/sed -E 's/.*CURRENT_PROJECT_VERSION = ([0-9]+);.*/\1/')
NEXT_BUILD=$((CURRENT_BUILD + 1))

printf "%s\n" "$NEW_VERSION" > "$ROOT_DIR/VERSION"

/usr/bin/sed -i '' -E "s/MARKETING_VERSION = [^;]+;/MARKETING_VERSION = ${NEW_VERSION};/g" "$PBXPROJ"
/usr/bin/sed -i '' -E "s/CURRENT_PROJECT_VERSION = [0-9]+;/CURRENT_PROJECT_VERSION = ${NEXT_BUILD};/g" "$PBXPROJ"

echo "Bumped ScreenScribble to v${NEW_VERSION} (build ${NEXT_BUILD})"
echo "Next steps:"
echo "  git add VERSION ScreenScribble.xcodeproj/project.pbxproj"
echo "  git commit -m \"Bump version to v${NEW_VERSION}\""
echo "  git push origin main"

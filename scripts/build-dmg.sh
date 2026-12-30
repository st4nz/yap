#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

VERSION="${APP_VERSION:-$(awk -F'"' '/^version =/{print $2; exit}' Cargo.toml)}"
ARCH="$(uname -m)"
OUT_DIR="dist"
STAGE="$(mktemp -d)"
DMG="${OUT_DIR}/Yap-${VERSION}-${ARCH}.dmg"

cleanup() {
  rm -rf "$STAGE"
}
trap cleanup EXIT

APP_VERSION="$VERSION" ./scripts/build-app.sh

mkdir -p "$OUT_DIR"
rm -f "$DMG"

ditto Yap.app "$STAGE/Yap.app"
ln -s /Applications "$STAGE/Applications"

hdiutil create \
  -volname "Yap ${VERSION}" \
  -srcfolder "$STAGE" \
  -ov \
  -format UDZO \
  "$DMG"

echo "Built $DMG ($(du -sh "$DMG" | cut -f1))"

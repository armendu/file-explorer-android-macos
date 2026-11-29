#!/bin/bash
#
# make_dmg.sh APP OUTPUT_DIR
#
# Packages a Release "Android Explorer.app" as OUTPUT_DIR/AndroidExplorer-<version>.dmg, with an
# Applications shortcut to drag it onto. Prints the DMG's path.
#
# There's no Developer ID, so the app keeps its ad hoc signature and isn't notarized: macOS asks
# people to allow it once, in Privacy & Security.

set -euo pipefail

APP="${1:?usage: make_dmg.sh APP OUTPUT_DIR}"
OUTPUT_DIR="${2:?usage: make_dmg.sh APP OUTPUT_DIR}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

"$ROOT/Scripts/verify_release_app.sh" "$APP" >&2

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/dmg" "$OUTPUT_DIR"
# ditto keeps the bundle's symlinks, permissions and signature exactly as built.
ditto "$APP" "$WORK/dmg/Android Explorer.app"
ln -s /Applications "$WORK/dmg/Applications"

DMG="$OUTPUT_DIR/AndroidExplorer-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -quiet -volname "Android Explorer $VERSION" -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO "$DMG"
echo "$DMG"

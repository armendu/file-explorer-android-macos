#!/bin/bash
#
# verify_release_app.sh APP
#
# Fails when a Release "Android Explorer.app" isn't fit to ship. make_dmg.sh runs it before
# packaging, so `make dmg` and the release workflow stop here instead of publishing it.

set -euo pipefail

APP="${1:?usage: verify_release_app.sh APP}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INFO="$APP/Contents/Info.plist"
BINARY="$APP/Contents/MacOS/AndroidExplorer"
FAILURES=0

fail() {
    echo "verify_release_app: $1" >&2
    FAILURES=$((FAILURES + 1))
}

[ -f "$INFO" ] || { echo "verify_release_app: no Info.plist in $APP" >&2; exit 1; }
[ -x "$BINARY" ] || { echo "verify_release_app: no executable at Contents/MacOS/AndroidExplorer" >&2; exit 1; }

# The release workflow tags and names the DMG after VERSION, and About shows the bundle's.
EXPECTED_VERSION=$(make -s -C "$ROOT" version)
ACTUAL_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INFO" 2>/dev/null || true)
[ "$ACTUAL_VERSION" = "$EXPECTED_VERSION" ] \
    || fail "version is '$ACTUAL_VERSION', expected VERSION '$EXPECTED_VERSION'"

# Built against an older SDK, macOS 26 and later show the app without Liquid Glass.
SDK_MAJOR=$(vtool -arch arm64 -show-build "$APP/Contents/MacOS/AndroidExplorer" | awk '$1 == "sdk" { split($2, v, "."); print v[1]; exit }')
[ "${SDK_MAJOR:-0}" -ge 26 ] || fail "binary records SDK ${SDK_MAJOR:-none}, expected 26 or later"

# Without it the Dock, Finder and About show a blank app.
[ -s "$APP/Contents/Resources/AppIcon.icns" ] || fail "no AppIcon.icns in Contents/Resources"

# Apple silicon won't run unsigned code at all; ad hoc is enough.
codesign --verify --strict "$APP" 2>/dev/null || fail "code signature doesn't verify"

ARCHS=$(lipo -archs "$BINARY" 2>/dev/null || true)
for arch in arm64 x86_64; do
    case " $ARCHS " in
        *" $arch "*) ;;
        *) fail "the app has no $arch slice (has: ${ARCHS:-none})" ;;
    esac
done

if [ "$FAILURES" -gt 0 ]; then
    echo "verify_release_app: $FAILURES problem(s) in $APP" >&2
    exit 1
fi
echo "verify_release_app: $APP is ready to ship ($ACTUAL_VERSION)"

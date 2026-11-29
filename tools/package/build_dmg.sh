#!/usr/bin/env bash
# Packs dist/LOFT.app into a drag-to-install disk image using only the built-in hdiutil.
# Nothing is uploaded, signed with a paid identity or notarized.
#
# Usage: tools/package/build_dmg.sh [--skip-app-build]
#   --skip-app-build  use the existing dist/LOFT.app instead of building it when missing
#   LOFT_DIST_DIR     output directory   (default: dist)
#   Other variables (LOFT_VERSION, RCLONE_BINARY, SIGN_IDENTITY, ...) are passed to build_app.sh.
#
# Output: dist/LOFT-<CFBundleShortVersionString>.dmg (UDZO), verified with 'hdiutil verify'.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

DIST_DIR="${LOFT_DIST_DIR:-dist}"
APP="$DIST_DIR/LOFT.app"
VOLUME_NAME="LOFT"
SKIP_APP_BUILD=0

fail() {
    printf 'error: %s\n' "$1" >&2
    shift
    for line in "$@"; do printf '       %s\n' "$line" >&2; done
    exit 1
}

step() {
    printf '==> %s\n' "$1"
}

usage() {
    sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

for argument in "$@"; do
    case "$argument" in
        --skip-app-build) SKIP_APP_BUILD=1 ;;
        -h|--help) usage; exit 0 ;;
        *) fail "unknown option: $argument" "Run with --help for usage." ;;
    esac
done

if [[ ! -d "$APP" ]]; then
    [[ "$SKIP_APP_BUILD" == 0 ]] || fail "$APP does not exist and --skip-app-build was given." \
        "Run tools/package/build_app.sh first, or drop --skip-app-build."
    step "Building $APP"
    tools/package/build_app.sh
fi
[[ -d "$APP" ]] || fail "$APP was not produced."

step "Checking $APP"
codesign --verify --deep --strict "$APP" || fail "$APP has an invalid code signature." \
    "Rebuild it with tools/package/build_app.sh."
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
[[ "$VERSION" =~ ^[0-9A-Za-z._-]+$ ]] || fail "unexpected CFBundleShortVersionString '$VERSION'."
DMG="$DIST_DIR/LOFT-$VERSION.dmg"
printf '    LOFT %s\n' "$VERSION"

STAGING_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGING_DIR"' EXIT

step "Staging LOFT.app and an Applications link"
ditto "$APP" "$STAGING_DIR/LOFT.app"
ln -s /Applications "$STAGING_DIR/Applications"

step "Creating $DMG (UDZO)"
rm -f "$DMG"
hdiutil create \
    -quiet \
    -volname "$VOLUME_NAME" \
    -srcfolder "$STAGING_DIR" \
    -fs HFS+ \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    "$DMG"

step "Verifying $DMG"
hdiutil verify -quiet "$DMG" || fail "hdiutil verify failed for $DMG."
printf '    %s  %s\n' "$(shasum -a 256 "$DMG" | awk '{print $1}')" "$DMG"
step "Done: $DMG ($(du -h "$DMG" | awk '{print $1}'))"

#!/usr/bin/env bash
# Packs dist/LOFT.app into the archive LOFT's updater downloads and writes its manifest.
# The updater trusts GitHub HTTPS on an allowlisted host plus the archive's SHA-256; no signing key is involved.
# Nothing is uploaded: publishing the release stays a manual step.
#
# Usage: tools/package/build_update.sh
#   LOFT_DIST_DIR    output directory                       (default: dist)
#   LOFT_REPOSITORY  GitHub owner/name for the release URLs (default: nulLeeKH/loft)
#
# Output: dist/LOFT-<version>.tar.gz and dist/loft-update.json with its SHA-256.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

DIST_DIR="${LOFT_DIST_DIR:-dist}"
APP="$DIST_DIR/LOFT.app"
REPOSITORY="${LOFT_REPOSITORY:-nulLeeKH/loft}"
MINIMUM_MACOS="15.0"

fail() {
    printf 'error: %s\n' "$1" >&2
    shift
    for line in "$@"; do printf '       %s\n' "$line" >&2; done
    exit 1
}

step() {
    printf '==> %s\n' "$1"
}

case "${1:-}" in
    "") ;;
    -h|--help) sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) fail "unknown option: $1" "Run with --help for usage." ;;
esac

[[ "$REPOSITORY" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || fail "LOFT_REPOSITORY '$REPOSITORY' is not owner/name."
[[ -d "$APP" ]] || fail "$APP does not exist." "Run tools/package/build_app.sh first."

step "Checking $APP"
codesign --verify --deep --strict "$APP" || fail "$APP has an invalid code signature." \
    "Rebuild it with tools/package/build_app.sh."
for required in Contents/MacOS/LOFT Contents/Helpers/rclone Contents/Info.plist; do
    [[ -f "$APP/$required" ]] || fail "$APP is missing $required."
done
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "CFBundleShortVersionString '$VERSION' is not major.minor.patch."
printf '    LOFT %s\n' "$VERSION"

ARCHIVE_NAME="LOFT-$VERSION.tar.gz"
ARCHIVE="$DIST_DIR/$ARCHIVE_NAME"
MANIFEST="$DIST_DIR/loft-update.json"

step "Packing $ARCHIVE"
rm -f "$ARCHIVE"
COPYFILE_DISABLE=1 tar --no-mac-metadata -czf "$ARCHIVE" -C "$DIST_DIR" LOFT.app
SHA256="$(shasum -a 256 "$ARCHIVE" | awk '{ print $1 }')"
printf '    sha256 %s\n' "$SHA256"

TAG="v$VERSION"
step "Writing $MANIFEST"
cat > "$MANIFEST" <<JSON
{
  "version": "$VERSION",
  "archiveURL": "https://github.com/$REPOSITORY/releases/download/$TAG/$ARCHIVE_NAME",
  "releaseNotesURL": "https://github.com/$REPOSITORY/releases/tag/$TAG",
  "sha256": "$SHA256",
  "minimumMacOS": "$MINIMUM_MACOS"
}
JSON
printf '    Attach %s and %s to the %s release.\n' "$ARCHIVE_NAME" "$(basename "$MANIFEST")" "$TAG"

#!/usr/bin/env bash
# Assembles a standalone, ad-hoc signed LOFT.app for local use. Nothing is uploaded or notarized.
#
# Usage: tools/package/build_app.sh
#   RCLONE_BINARY  official rclone binary to bundle    (default: see below)
#   SIGN_IDENTITY  codesign identity                   (default: "-", ad hoc)
#   LOFT_DIST_DIR  output directory                    (default: dist)
#   LOFT_VERSION   CFBundleShortVersionString          (default: 0.1.0)
#   LOFT_BUILD     CFBundleVersion                     (default: 1)
#
# rclone is taken from the first of:
#   1. $RCLONE_BINARY
#   2. vendor/rclone/rclone, fetched and verified by tools/package/fetch_rclone.sh when missing
#   3. /usr/local/bin/rclone
# Signing never requests a secure timestamp, so the build makes no network request to Apple.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

VENDORED_RCLONE="vendor/rclone/rclone"
VENDORED_RCLONE_LICENSE="vendor/rclone/COPYING"
SYSTEM_RCLONE="/usr/local/bin/rclone"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
DIST_DIR="${LOFT_DIST_DIR:-dist}"
VERSION="${LOFT_VERSION:-0.1.0}"
BUILD="${LOFT_BUILD:-1}"

APP="$DIST_DIR/LOFT.app"
CONTENTS="$APP/Contents"
ICONS_SOURCE="assets/icons"
MENUBAR_ICONS=(disconnected connecting local-smb offsite-webdav uploading needs-attention)

fail() {
    printf 'error: %s\n' "$1" >&2
    shift
    for line in "$@"; do printf '       %s\n' "$line" >&2; done
    exit 1
}

step() {
    printf '==> %s\n' "$1"
}

resolve_rclone() {
    if [[ -n "${RCLONE_BINARY:-}" ]]; then
        RCLONE_SOURCE="$RCLONE_BINARY"
        return
    fi
    if [[ ! -x "$VENDORED_RCLONE" ]]; then
        printf '    %s is missing, fetching the official release\n' "$VENDORED_RCLONE"
        if ! tools/package/fetch_rclone.sh; then
            printf 'warning: fetch_rclone.sh failed, falling back to %s\n' "$SYSTEM_RCLONE" >&2
        fi
    fi
    if [[ -x "$VENDORED_RCLONE" ]]; then
        RCLONE_SOURCE="$VENDORED_RCLONE"
    else
        RCLONE_SOURCE="$SYSTEM_RCLONE"
    fi
}

check_rclone() {
    [[ -e "$RCLONE_SOURCE" ]] || fail "rclone not found at $RCLONE_SOURCE." \
        "Run tools/package/fetch_rclone.sh to fetch the official release into vendor/rclone," \
        "or point RCLONE_BINARY at an official rclone binary."
    [[ -x "$RCLONE_SOURCE" ]] || fail "$RCLONE_SOURCE is not executable."
    [[ -r "$RCLONE_SOURCE" ]] || fail "$RCLONE_SOURCE is execute-only, so it cannot be copied into the bundle." \
        "Make it readable once:  sudo chmod a+r $RCLONE_SOURCE" \
        "or run tools/package/fetch_rclone.sh, or set RCLONE_BINARY to a readable copy of the official rclone binary."
    local version_output
    version_output="$("$RCLONE_SOURCE" version --config "" 2>/dev/null)" \
        || fail "$RCLONE_SOURCE did not run 'rclone version'."
    "$RCLONE_SOURCE" nfsmount --help --config "" >/dev/null 2>&1 \
        || fail "$RCLONE_SOURCE has no 'nfsmount' command, so it cannot mount without a third-party driver." \
            "Use rclone v1.65 or later from https://rclone.org/downloads/."
    printf '    %s\n' "$(head -n 1 <<<"$version_output")"
}

check_assets() {
    local name scale
    [[ -f "$ICONS_SOURCE/loft-logo-1024.png" ]] || fail "missing $ICONS_SOURCE/loft-logo-1024.png"
    [[ -f THIRD_PARTY_NOTICES.md ]] || fail "missing THIRD_PARTY_NOTICES.md"
    for name in "${MENUBAR_ICONS[@]}"; do
        for scale in "" "@2x" "@3x"; do
            [[ -f "$ICONS_SOURCE/menubar-$name$scale.png" ]] || fail "missing $ICONS_SOURCE/menubar-$name$scale.png"
        done
    done
}

build_binary() {
    swift build -c release --product LOFT
    BIN_DIR="$(swift build -c release --show-bin-path)"
    [[ -x "$BIN_DIR/LOFT" ]] || fail "release binary not found in $BIN_DIR"
}

make_icns() {
    local iconset size
    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf "$WORK_DIR"' EXIT
    iconset="$WORK_DIR/LOFT.iconset"
    mkdir "$iconset"
    for size in 16 32 128 256 512; do
        sips -z "$size" "$size" "$ICONS_SOURCE/loft-logo-1024.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
        sips -z "$((size * 2))" "$((size * 2))" "$ICONS_SOURCE/loft-logo-1024.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil --convert icns --output "$CONTENTS/Resources/icons/LOFT.icns" "$iconset"
}

write_info_plist() {
    cat >"$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>ko</string>
    <key>CFBundleDisplayName</key>
    <string>LOFT</string>
    <key>CFBundleExecutable</key>
    <string>LOFT</string>
    <key>CFBundleIconFile</key>
    <string>icons/LOFT.icns</string>
    <key>CFBundleIdentifier</key>
    <string>com.burgess1977.loft</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>LOFT</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>© BURGESS1977™</string>
</dict>
</plist>
PLIST
    plutil -lint "$CONTENTS/Info.plist" >/dev/null
}

assemble_bundle() {
    local name scale
    rm -rf "$APP"
    mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources/icons"

    cp "$BIN_DIR/LOFT" "$CONTENTS/MacOS/LOFT"
    cp "$RCLONE_SOURCE" "$CONTENTS/Helpers/rclone"
    chmod 755 "$CONTENTS/MacOS/LOFT" "$CONTENTS/Helpers/rclone"

    for name in "${MENUBAR_ICONS[@]}"; do
        for scale in "" "@2x" "@3x"; do
            cp "$ICONS_SOURCE/menubar-$name$scale.png" "$CONTENTS/Resources/icons/"
        done
    done
    make_icns
    cp THIRD_PARTY_NOTICES.md "$CONTENTS/Resources/THIRD_PARTY_NOTICES.md"
    if [[ "$RCLONE_SOURCE" == "$VENDORED_RCLONE" && -f "$VENDORED_RCLONE_LICENSE" ]]; then
        cp "$VENDORED_RCLONE_LICENSE" "$CONTENTS/Resources/rclone-COPYING.txt"
    fi
    write_info_plist
    printf 'APPL????' >"$CONTENTS/PkgInfo"
}

sign_bundle() {
    xattr -cr "$APP"
    codesign --force --timestamp=none --sign "$SIGN_IDENTITY" "$CONTENTS/Helpers/rclone"
    codesign --force --deep --timestamp=none --sign "$SIGN_IDENTITY" "$APP"
}

verify_bundle() {
    local expected
    for expected in \
        "$CONTENTS/Info.plist" \
        "$CONTENTS/MacOS/LOFT" \
        "$CONTENTS/Helpers/rclone" \
        "$CONTENTS/Resources/icons/LOFT.icns" \
        "$CONTENTS/Resources/THIRD_PARTY_NOTICES.md"; do
        [[ -e "$expected" ]] || fail "bundle is missing $expected"
    done
    [[ "$(find "$CONTENTS/Resources/icons" -name 'menubar-*.png' | wc -l | tr -d ' ')" == 18 ]] \
        || fail "bundle does not contain all 18 menubar icons"

    codesign --verify --deep --strict "$APP"
    "$CONTENTS/Helpers/rclone" version --config "" >/dev/null || fail "bundled rclone does not run"

    # The helper verb without a profile ID prints usage and exits 64 without opening a window or the keychain.
    local status=0
    "$CONTENTS/MacOS/LOFT" config-secret >/dev/null 2>&1 || status=$?
    [[ "$status" == 64 ]] || fail "LOFT helper mode returned $status instead of 64"
}

step "Locating rclone"
resolve_rclone
step "Checking rclone at $RCLONE_SOURCE"
check_rclone
step "Checking assets"
check_assets
step "Building LOFT (release)"
build_binary
step "Assembling $APP"
assemble_bundle
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    step "Signing ad hoc (local use only)"
else
    step "Signing with identity: $SIGN_IDENTITY"
fi
sign_bundle
step "Verifying bundle"
verify_bundle
step "Done: $APP"

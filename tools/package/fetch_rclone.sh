#!/usr/bin/env bash
# Fetches the official rclone macOS arm64 release into vendor/rclone/ and verifies it.
# Only downloads from github.com/rclone/rclone. Nothing is uploaded.
#
# Usage: tools/package/fetch_rclone.sh
#   RCLONE_VERSION  official release tag to fetch   (default: v1.76.0, the latest stable release)
#
# Output:
#   vendor/rclone/rclone        official binary, mode 0755
#   vendor/rclone/COPYING       official MIT license text from the same tag
#   vendor/rclone/VERSION       stamp: tag and SHA-256 of the two files above
#
# Verification:
#   - the zip must match its line in the official SHA256SUMS of the same release;
#   - for the default version the zip and COPYING must also match the hashes pinned below,
#     so a changed upstream file fails instead of slipping in;
#   - the binary must report the requested version and offer 'nfsmount', the only mount LOFT uses.
# If vendor/rclone already matches its stamp, nothing is downloaded.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

DEFAULT_VERSION="v1.76.0"
PINNED_ZIP_SHA256="e72dc90b70f4947a7b72b61bde4a4fbba5777b2874fb448951ffdde67ebd0ab7"
PINNED_COPYING_SHA256="8cd2e9e750b90a04b7d82dbbca3930c696ae0309d7c10464f90a44f45754cd04"

VERSION="${RCLONE_VERSION:-$DEFAULT_VERSION}"
[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'error: RCLONE_VERSION must look like v1.76.0\n' >&2; exit 1; }

PLATFORM="osx-arm64"
ZIP_NAME="rclone-$VERSION-$PLATFORM.zip"
RELEASE_URL="https://github.com/rclone/rclone/releases/download/$VERSION"
COPYING_URL="https://raw.githubusercontent.com/rclone/rclone/$VERSION/COPYING"

VENDOR_DIR="vendor/rclone"
BINARY="$VENDOR_DIR/rclone"
COPYING="$VENDOR_DIR/COPYING"
STAMP="$VENDOR_DIR/VERSION"

fail() {
    printf 'error: %s\n' "$1" >&2
    shift
    for line in "$@"; do printf '       %s\n' "$line" >&2; done
    exit 1
}

step() {
    printf '==> %s\n' "$1"
}

sha256() {
    shasum -a 256 "$1" | awk '{print $1}'
}

# Checks that a binary runs, reports $VERSION and offers 'nfsmount' (built-in macOS NFS, no driver).
check_binary() {
    local binary="$1" output first_line
    output="$("$binary" version --config "" 2>/dev/null)" || fail "$binary did not run 'rclone version'."
    first_line="$(head -n 1 <<<"$output")"
    [[ "$first_line" == "rclone $VERSION" ]] || fail "$binary reports '$first_line', expected 'rclone $VERSION'."
    "$binary" nfsmount --help --config "" >/dev/null 2>&1 || fail "$binary has no 'nfsmount' command."
}

# True when vendor/rclone already holds a verified copy of $VERSION.
already_vendored() {
    [[ -f "$STAMP" && -x "$BINARY" && -r "$BINARY" && -f "$COPYING" ]] || return 1
    local expected
    expected="$(printf 'version %s\nrclone %s\nCOPYING %s\n' "$VERSION" "$(sha256 "$BINARY")" "$(sha256 "$COPYING")")"
    [[ "$(cat "$STAMP")" == "$expected" ]] || return 1
    check_binary "$BINARY"
}

if already_vendored; then
    step "rclone $VERSION already in $VENDOR_DIR (verified, no download)"
    exit 0
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

step "Downloading $ZIP_NAME and SHA256SUMS"
curl -fsSL --proto '=https' --tlsv1.2 --retry 2 -o "$WORK_DIR/SHA256SUMS" "$RELEASE_URL/SHA256SUMS"
curl -fsSL --proto '=https' --tlsv1.2 --retry 2 -o "$WORK_DIR/$ZIP_NAME" "$RELEASE_URL/$ZIP_NAME"

step "Verifying SHA-256"
expected_zip="$(awk -v name="$ZIP_NAME" '$2 == name {print $1}' "$WORK_DIR/SHA256SUMS")"
[[ "$expected_zip" =~ ^[0-9a-f]{64}$ ]] || fail "SHA256SUMS has no entry for $ZIP_NAME."
actual_zip="$(sha256 "$WORK_DIR/$ZIP_NAME")"
[[ "$actual_zip" == "$expected_zip" ]] || fail "$ZIP_NAME does not match SHA256SUMS." "expected $expected_zip" "actual   $actual_zip"
if [[ "$VERSION" == "$DEFAULT_VERSION" ]]; then
    [[ "$actual_zip" == "$PINNED_ZIP_SHA256" ]] || fail "$ZIP_NAME does not match the hash pinned in this script."
fi
printf '    %s  %s\n' "$actual_zip" "$ZIP_NAME"

step "Downloading COPYING for $VERSION"
curl -fsSL --proto '=https' --tlsv1.2 --retry 2 -o "$WORK_DIR/COPYING" "$COPYING_URL"
grep -q 'Permission is hereby granted, free of charge' "$WORK_DIR/COPYING" || fail "COPYING is not the expected MIT license text."
if [[ "$VERSION" == "$DEFAULT_VERSION" ]]; then
    [[ "$(sha256 "$WORK_DIR/COPYING")" == "$PINNED_COPYING_SHA256" ]] || fail "COPYING does not match the hash pinned in this script."
fi

step "Extracting"
member="rclone-$VERSION-$PLATFORM/rclone"
unzip -q -o "$WORK_DIR/$ZIP_NAME" "$member" -d "$WORK_DIR/unzipped"
[[ -f "$WORK_DIR/unzipped/$member" ]] || fail "$ZIP_NAME does not contain $member."
chmod 0755 "$WORK_DIR/unzipped/$member"
xattr -c "$WORK_DIR/unzipped/$member" 2>/dev/null || true
check_binary "$WORK_DIR/unzipped/$member"

step "Installing into $VENDOR_DIR"
mkdir -p "$VENDOR_DIR"
rm -f "$BINARY" "$COPYING" "$STAMP"
cp "$WORK_DIR/unzipped/$member" "$BINARY"
cp "$WORK_DIR/COPYING" "$COPYING"
chmod 0755 "$BINARY"
chmod 0644 "$COPYING"
printf 'version %s\nrclone %s\nCOPYING %s\n' "$VERSION" "$(sha256 "$BINARY")" "$(sha256 "$COPYING")" >"$STAMP"

already_vendored || fail "freshly installed $VENDOR_DIR did not pass verification."
step "Done: $("$BINARY" version --config "" | head -n 1) in $BINARY"

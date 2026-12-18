#!/usr/bin/env bash
# Bake the pinned zashboard release into the image as momo's read-only dashboard.
#
# momo (like OpenClash) serves its dashboard through the core's Clash API
# (`experimental.clash_api.external_ui`). By default momo's mixin sets
# external_ui="ui" and sing-box downloads a zashboard zip at first start into
# /etc/momo/run/ui — i.e. into the writable UBIFS overlay (~5 MiB apparent).
# This script extracts a pinned zashboard into files/usr/share/momo/ui instead;
# files/etc/uci-defaults/99-router-defaults points
# momo.mixin.external_control_ui_path at /rom/usr/share/momo/ui, so the reads
# come from the read-only squashfs and "Update Dashboard" (which writes the
# configured external_ui path) fails read-only instead of copying a second copy
# into the overlay.
#
# Usage:
#   ZASHBOARD_VERSION=v3.30.0 ZASHBOARD_SHA256=<sha256 of dist-cdn-fonts.zip> \
#       scripts/bake-momo-dashboard.sh [openwrt-tree]
#   scripts/bake-momo-dashboard.sh [openwrt-tree] [version] [sha256]
#
# The workflow pins ZASHBOARD_VERSION/ZASHBOARD_SHA256 in its env block.
set -euo pipefail

ROOT="${1:-.}"
VERSION="${2:-${ZASHBOARD_VERSION:-}}"
SHA256="${3:-${ZASHBOARD_SHA256:-}}"

[ -n "$VERSION" ] || { echo "bake-momo-dashboard: ZASHBOARD_VERSION is not set" >&2; exit 1; }
[ -n "$SHA256" ] || { echo "bake-momo-dashboard: ZASHBOARD_SHA256 is not set" >&2; exit 1; }
case "$VERSION" in
	v[0-9]*) ;;
	*) echo "bake-momo-dashboard: ZASHBOARD_VERSION must be a release tag like v3.30.0, got '$VERSION'" >&2; exit 1 ;;
esac
case "$SHA256" in
	*[!0-9a-fA-F]*) echo "bake-momo-dashboard: ZASHBOARD_SHA256 must be a 64-character hex sha256" >&2; exit 1 ;;
esac
if [ "${#SHA256}" -ne 64 ]; then
	echo "bake-momo-dashboard: ZASHBOARD_SHA256 must be a 64-character hex sha256" >&2
	exit 1
fi

URL="https://github.com/Zephyruso/zashboard/releases/download/${VERSION}/dist-cdn-fonts.zip"
DEST="$ROOT/files/usr/share/momo/ui"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "bake-momo-dashboard: downloading ${URL}"
curl --retry 5 --retry-delay 5 -fsSL -o "$TMP/zash.zip" "$URL"
echo "${SHA256}  $TMP/zash.zip" | sha256sum -c -

unzip -q "$TMP/zash.zip" -d "$TMP/unpack"

if [ -f "$TMP/unpack/dist/index.html" ]; then
	SRC="$TMP/unpack/dist"
elif [ -f "$TMP/unpack/index.html" ]; then
	SRC="$TMP/unpack"
else
	echo "bake-momo-dashboard: zip has no index.html (neither dist/index.html nor index.html)" >&2
	exit 1
fi

if find "$TMP/unpack" -type l | grep -q .; then
	echo "bake-momo-dashboard: refusing archive containing symlinks" >&2
	exit 1
fi

rm -rf "$DEST"
mkdir -p "$DEST"
cp -a "$SRC/." "$DEST/"

# Normalize modes (archive files should not be executable) and sanity-check.
find "$DEST" -type d -exec chmod 755 {} +
find "$DEST" -type f -exec chmod 644 {} +
[ -s "$DEST/index.html" ] || { echo "bake-momo-dashboard: missing index.html in $DEST" >&2; exit 1; }
js_count="$(find "$DEST/assets" -maxdepth 1 -type f -name '*.js' 2>/dev/null | wc -l | tr -d ' ')"
[ "$js_count" -gt 0 ] || { echo "bake-momo-dashboard: no assets/*.js in $DEST" >&2; exit 1; }

echo "bake-momo-dashboard: zashboard ${VERSION} -> $DEST ($(find "$DEST" -type f | wc -l | tr -d ' ') files, $(du -sh "$DEST" | awk '{print $1}'))"
echo "bake-momo-dashboard: sha256 ${SHA256} verified"

#!/usr/bin/env bash
# Bake the pinned Yacd-meta build into the image as momo's read-only dashboard.
#
# momo (like OpenClash) serves its dashboard through the core's Clash API
# (`experimental.clash_api.external_ui`). This image points
# momo.mixin.external_control_ui_path at /rom/usr/share/momo/ui (patched by
# scripts/patch-momo-dashboard.sh and re-applied on upgrades by
# files/etc/uci-defaults/zzz-dashboard-defaults), so reads come from the
# read-only squashfs and "Update Dashboard" fails read-only instead of copying a
# second copy into /etc/momo/run/ui in the overlay.
#
# Yacd-meta publishes the built UI only on its gh-pages branch (release tags are
# source-only), so pin an immutable gh-pages commit archive + SHA256. The current
# pin lives in the workflow env block (YACD_META_COMMIT/YACD_META_SHA256). Bump
# both pins to update the UI.
#
# Usage:
#   YACD_META_COMMIT=<full 40-char sha> YACD_META_SHA256=<sha256 of commit zip> \
#       scripts/bake-momo-dashboard.sh [openwrt-tree]
#   scripts/bake-momo-dashboard.sh [openwrt-tree] [commit] [sha256]
set -euo pipefail

ROOT="${1:-.}"
COMMIT="${2:-${YACD_META_COMMIT:-}}"
SHA256="${3:-${YACD_META_SHA256:-}}"

[ -n "$COMMIT" ] || { echo "bake-momo-dashboard: YACD_META_COMMIT is not set" >&2; exit 1; }
[ -n "$SHA256" ] || { echo "bake-momo-dashboard: YACD_META_SHA256 is not set" >&2; exit 1; }
case "$COMMIT" in
	*[!0-9a-fA-F]*) echo "bake-momo-dashboard: YACD_META_COMMIT must be a 40-character hex commit" >&2; exit 1 ;;
esac
if [ "${#COMMIT}" -ne 40 ]; then
	echo "bake-momo-dashboard: YACD_META_COMMIT must be a 40-character hex commit" >&2
	exit 1
fi
case "$SHA256" in
	*[!0-9a-fA-F]*) echo "bake-momo-dashboard: YACD_META_SHA256 must be a 64-character hex sha256" >&2; exit 1 ;;
esac
if [ "${#SHA256}" -ne 64 ]; then
	echo "bake-momo-dashboard: YACD_META_SHA256 must be a 64-character hex sha256" >&2
	exit 1
fi

URL="https://github.com/MetaCubeX/Yacd-meta/archive/${COMMIT}.zip"
DEST="$ROOT/files/usr/share/momo/ui"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "bake-momo-dashboard: downloading ${URL}"
curl --retry 5 --retry-delay 5 -fsSL -o "$TMP/yacd-meta.zip" "$URL"
echo "${SHA256}  $TMP/yacd-meta.zip" | sha256sum -c -

unzip -q "$TMP/yacd-meta.zip" -d "$TMP/unpack"

if find "$TMP/unpack" -type l | grep -q .; then
	echo "bake-momo-dashboard: refusing archive containing symlinks" >&2
	exit 1
fi

top_dirs="$(find "$TMP/unpack" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
top_entries="$(find "$TMP/unpack" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
if [ "$top_dirs" -ne 1 ] || [ "$top_entries" -ne 1 ]; then
	echo "bake-momo-dashboard: expected exactly one top-level directory in archive (dirs=$top_dirs entries=$top_entries)" >&2
	exit 1
fi
SRC="$(find "$TMP/unpack" -mindepth 1 -maxdepth 1 -type d)"
case "$(basename "$SRC")" in
	Yacd-meta-*) ;;
	*) echo "bake-momo-dashboard: unexpected archive root $(basename "$SRC")" >&2; exit 1 ;;
esac

[ -s "$SRC/index.html" ] || { echo "bake-momo-dashboard: missing index.html" >&2; exit 1; }
[ -d "$SRC/assets" ] || { echo "bake-momo-dashboard: missing assets/" >&2; exit 1; }
grep -Fq '<title>yacd</title>' "$SRC/index.html" || {
	echo "bake-momo-dashboard: index.html is not Yacd-meta" >&2
	exit 1
}
grep -Fq 'Yet Another Clash Dashboard' "$SRC/index.html" || {
	echo "bake-momo-dashboard: index.html missing Yacd-meta description" >&2
	exit 1
}
if grep -Eq '(src|href)="/' "$SRC/index.html"; then
	echo "bake-momo-dashboard: index.html uses root-absolute asset URLs (breaks /ui/)" >&2
	exit 1
fi

js_count="$(find "$SRC/assets" -maxdepth 1 -type f -name '*.js' | wc -l | tr -d ' ')"
css_count="$(find "$SRC/assets" -maxdepth 1 -type f -name '*.css' | wc -l | tr -d ' ')"
[ "$js_count" -gt 0 ] || { echo "bake-momo-dashboard: no assets/*.js in archive" >&2; exit 1; }
[ "$css_count" -gt 0 ] || { echo "bake-momo-dashboard: no assets/*.css in archive" >&2; exit 1; }

rm -rf "$DEST"
mkdir -p "$DEST"
cp -a "$SRC/." "$DEST/"

# Normalize modes (archive files should not be executable) and sanity-check.
find "$DEST" -type d -exec chmod 755 {} +
find "$DEST" -type f -exec chmod 644 {} +
[ -s "$DEST/index.html" ] || { echo "bake-momo-dashboard: missing index.html in $DEST" >&2; exit 1; }

echo "bake-momo-dashboard: Yacd-meta ${COMMIT:0:12} -> $DEST ($(find "$DEST" -type f | wc -l | tr -d ' ') files, $(du -sh "$DEST" | awk '{print $1}'), ${js_count} JS/${css_count} CSS assets)"
echo "bake-momo-dashboard: sha256 ${SHA256} verified"

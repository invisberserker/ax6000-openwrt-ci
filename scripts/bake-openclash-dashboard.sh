#!/usr/bin/env bash
# Bake the pinned MetaCubeXD release into the image as OpenClash's read-only dashboard.
#
# OpenClash's feed source tree bundles old UI snapshots (metacubexd + zashboard)
# under root/usr/share/openclash/ui. scripts/patch-openclash-dashboard.sh removes
# those bundled copies and points mihomo's external-ui at
# /rom/usr/share/openclash/ui. This script extracts a pinned MetaCubeXD release
# into files/usr/share/openclash/ui/metacubexd, so OpenClash serves one current,
# checksum-verified build from the read-only squashfs. zashboard is not baked.
#
# MetaCubeXD's release asset `compressed-dist.tgz` is an immutable, SHA256-pinnable
# tarball; the current pin lives in the workflow env block
# (METACUBEXD_VERSION/METACUBEXD_SHA256). Bump both pins to update the UI.
#
# Usage:
#   METACUBEXD_VERSION=v1.280.2 METACUBEXD_SHA256=<sha256 of compressed-dist.tgz> \
#       scripts/bake-openclash-dashboard.sh [openwrt-tree]
#   scripts/bake-openclash-dashboard.sh [openwrt-tree] [version] [sha256]
set -euo pipefail

ROOT="${1:-.}"
VERSION="${2:-${METACUBEXD_VERSION:-}}"
SHA256="${3:-${METACUBEXD_SHA256:-}}"

[ -n "$VERSION" ] || { echo "bake-openclash-dashboard: METACUBEXD_VERSION is not set" >&2; exit 1; }
[ -n "$SHA256" ] || { echo "bake-openclash-dashboard: METACUBEXD_SHA256 is not set" >&2; exit 1; }
case "$VERSION" in
	v[0-9]*) ;;
	*) echo "bake-openclash-dashboard: METACUBEXD_VERSION must be a release tag like v1.280.2, got '$VERSION'" >&2; exit 1 ;;
esac
case "$SHA256" in
	*[!0-9a-fA-F]*) echo "bake-openclash-dashboard: METACUBEXD_SHA256 must be a 64-character hex sha256" >&2; exit 1 ;;
esac
if [ "${#SHA256}" -ne 64 ]; then
	echo "bake-openclash-dashboard: METACUBEXD_SHA256 must be a 64-character hex sha256" >&2
	exit 1
fi

URL="https://github.com/MetaCubeX/metacubexd/releases/download/${VERSION}/compressed-dist.tgz"
DEST="$ROOT/files/usr/share/openclash/ui/metacubexd"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "bake-openclash-dashboard: downloading ${URL}"
curl --retry 5 --retry-delay 5 -fsSL -o "$TMP/metacubexd.tgz" "$URL"
echo "${SHA256}  $TMP/metacubexd.tgz" | sha256sum -c -

# Refuse path traversal and non-regular entries (symlinks, hardlinks, devices)
# before extracting the upstream tarball.
if tar -tzf "$TMP/metacubexd.tgz" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
	echo "bake-openclash-dashboard: archive contains unsafe paths" >&2
	exit 1
fi
if tar -tvzf "$TMP/metacubexd.tgz" | awk '$1 !~ /^[-d]/ { bad = 1; print } END { exit bad ? 1 : 0 }'; then
	:
else
	echo "bake-openclash-dashboard: refusing archive containing non-regular entries" >&2
	exit 1
fi

mkdir -p "$TMP/unpack"
tar -xzf "$TMP/metacubexd.tgz" -C "$TMP/unpack" --no-same-owner

[ -s "$TMP/unpack/index.html" ] || { echo "bake-openclash-dashboard: missing index.html" >&2; exit 1; }
[ -f "$TMP/unpack/config.js" ] || { echo "bake-openclash-dashboard: missing config.js" >&2; exit 1; }
[ -d "$TMP/unpack/_nuxt" ] || { echo "bake-openclash-dashboard: missing _nuxt/ assets" >&2; exit 1; }
grep -Fq '<title>MetaCubeXD</title>' "$TMP/unpack/index.html" || {
	echo "bake-openclash-dashboard: index.html is not MetaCubeXD" >&2
	exit 1
}
grep -Fq "appVersion:\"${VERSION#v}\"" "$TMP/unpack/index.html" || {
	echo "bake-openclash-dashboard: index.html does not report appVersion ${VERSION#v}" >&2
	exit 1
}
if grep -Eq '(src|href)="/' "$TMP/unpack/index.html"; then
	echo "bake-openclash-dashboard: index.html uses root-absolute asset URLs (breaks /ui/metacubexd/)" >&2
	exit 1
fi

js_count="$(find "$TMP/unpack/_nuxt" -maxdepth 1 -type f -name '*.js' | wc -l | tr -d ' ')"
css_count="$(find "$TMP/unpack/_nuxt" -maxdepth 1 -type f -name '*.css' | wc -l | tr -d ' ')"
[ "$js_count" -gt 0 ] || { echo "bake-openclash-dashboard: no _nuxt/*.js in archive" >&2; exit 1; }
[ "$css_count" -gt 0 ] || { echo "bake-openclash-dashboard: no _nuxt/*.css in archive" >&2; exit 1; }

rm -rf "$DEST"
mkdir -p "$DEST"
cp -a "$TMP/unpack/." "$DEST/"

# Normalize modes (archive files should not be executable) and sanity-check.
find "$DEST" -type d -exec chmod 755 {} +
find "$DEST" -type f -exec chmod 644 {} +
[ -s "$DEST/index.html" ] || { echo "bake-openclash-dashboard: missing index.html in $DEST" >&2; exit 1; }

echo "bake-openclash-dashboard: MetaCubeXD ${VERSION} -> $DEST ($(find "$DEST" -type f | wc -l | tr -d ' ') files, $(du -sh "$DEST" | awk '{print $1}'), ${js_count} JS/${css_count} CSS assets)"
echo "bake-openclash-dashboard: sha256 ${SHA256} verified"

#!/usr/bin/env bash
# Bake the latest MetaCubeXD release into the image as OpenClash's read-only dashboard.
#
# The dashboard versions are not pinned by hand: at build time this script
# resolves the latest upstream GitHub release (unless an explicit version is
# passed for a local replay), downloads its immutable release tarball, records
# the resolved version and SHA256 in metacubexd.pin for sources.lock, and bakes
# it into files/usr/share/openclash/ui/metacubexd. OpenClash's feed source tree
# bundles year-old UI snapshots; scripts/patch-openclash-dashboard.sh removes
# them and points mihomo's external-ui at /rom/usr/share/openclash/ui.
# zashboard is not baked.
#
# Usage:
#   scripts/bake-openclash-dashboard.sh [openwrt-tree] [version]
#   METACUBEXD_VERSION=<tag> scripts/bake-openclash-dashboard.sh [openwrt-tree]
#
# With no version, the latest GitHub release tag is resolved at build time.
set -euo pipefail

ROOT="${1:-.}"
VERSION="${2:-${METACUBEXD_VERSION:-}}"

resolve_latest_tag() {
	local repo="$1" tag
	tag="$(curl --retry 5 --retry-delay 5 -fsSL -o /dev/null -w '%{url_effective}' \
		"https://github.com/${repo}/releases/latest" 2>/dev/null | sed -n 's#.*/releases/tag/##p')"
	[ -n "$tag" ] || {
		echo "bake-openclash-dashboard: cannot resolve the latest release of ${repo}" >&2
		return 1
	}
	printf '%s\n' "$tag"
}

if [ -z "$VERSION" ]; then
	VERSION="$(resolve_latest_tag MetaCubeX/metacubexd)"
	if [ -z "$VERSION" ]; then
		echo "bake-openclash-dashboard: failed to resolve latest MetaCubeXD release" >&2
		exit 1
	fi
	echo "bake-openclash-dashboard: latest MetaCubeXD release is ${VERSION}"
fi

case "$VERSION" in
	v[0-9]*) ;;
	*) echo "bake-openclash-dashboard: MetaCubeXD version must be a release tag like vX.Y.Z, got '$VERSION'" >&2; exit 1 ;;
esac
if ! printf '%s' "$VERSION" | grep -Eq '^v[0-9][0-9A-Za-z._-]*$'; then
	echo "bake-openclash-dashboard: unsafe MetaCubeXD version '$VERSION'" >&2
	exit 1
fi

URL="https://github.com/MetaCubeX/metacubexd/releases/download/${VERSION}/compressed-dist.tgz"
DEST="$ROOT/files/usr/share/openclash/ui/metacubexd"
PIN_FILE="$ROOT/metacubexd.pin"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "bake-openclash-dashboard: downloading ${URL}"
curl --retry 5 --retry-delay 5 -fsSL -o "$TMP/metacubexd.tgz" "$URL"
SHA256="$(sha256sum "$TMP/metacubexd.tgz" | awk '{print $1}')"

# Refuse path traversal and non-regular entries (symlinks, hardlinks, devices)
# before extracting the upstream tarball.
tar -tzf "$TMP/metacubexd.tgz" > "$TMP/entries.list"
if grep -Eq '(^/|(^|/)\.\.(/|$))' "$TMP/entries.list"; then
	echo "bake-openclash-dashboard: archive contains unsafe paths" >&2
	exit 1
fi
tar -tvzf "$TMP/metacubexd.tgz" > "$TMP/entries.verbose"
if awk '$1 !~ /^[-d]/ { bad = 1; print } END { exit bad ? 1 : 0 }' "$TMP/entries.verbose"; then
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

cat > "$PIN_FILE" <<EOF
version=${VERSION}
sha256=${SHA256}
url=${URL}
EOF

echo "bake-openclash-dashboard: MetaCubeXD ${VERSION} -> $DEST ($(find "$DEST" -type f | wc -l | tr -d ' ') files, $(du -sh "$DEST" | awk '{print $1}'), ${js_count} JS/${css_count} CSS assets)"
echo "bake-openclash-dashboard: downloaded sha256 ${SHA256} (recorded in ${PIN_FILE})"

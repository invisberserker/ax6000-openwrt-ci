#!/usr/bin/env bash
# Build the latest Yacd-meta release from source and bake it as momo's read-only dashboard.
#
# Yacd-meta publishes no frontend release assets: its push workflow builds
# master with Bun and deploys `public/` to the `gh-pages` branch as a single
# force-pushed orphan commit on every push. `gh-pages` is therefore a build of
# master (possibly ahead of the latest release) and its commit can disappear on
# the next force-push, so it is not pinned here.
#
# At build time this script resolves the latest upstream GitHub release tag,
# resolves the tag's commit, downloads that commit's immutable source archive,
# reads package.json for the version and required Bun version, builds with
# `bun install --frozen-lockfile && bun --bun run build` (upstream's commands,
# forcing the Bun runtime so Vite output does not depend on whether Node is on
# PATH), and bakes `public/` into files/usr/share/momo/ui.
# It writes the resolved version, commit, source SHA256, Bun version and built
# tree hash to yacd-meta.pin for sources.lock. No dashboard pin needs to be
# maintained by hand.
#
# momo (like OpenClash) serves its dashboard through sing-box's Clash API
# (`experimental.clash_api.external_ui`). The patched defaults
# (scripts/patch-momo-dashboard.sh) and files/etc/uci-defaults/zzz-dashboard-defaults
# point momo at /rom/usr/share/momo/ui, so reads come from the read-only
# squashfs and "Update Dashboard" fails read-only instead of copying a second
# copy into /etc/momo/run/ui in the overlay.
#
# Usage:
#   scripts/bake-momo-dashboard.sh [openwrt-tree] [version] [commit]
#   YACD_META_VERSION=<tag> YACD_META_COMMIT=<commit> scripts/bake-momo-dashboard.sh [openwrt-tree]
#
# With no version/commit, the latest release tag and its commit are resolved
# at build time. The matching Bun binary is downloaded automatically if the
# installed Bun version differs.
set -euo pipefail

ROOT="${1:-.}"
VERSION="${2:-${YACD_META_VERSION:-}}"
COMMIT="${3:-${YACD_META_COMMIT:-}}"

resolve_latest_tag() {
	local repo="$1" tag
	tag="$(curl --retry 5 --retry-delay 5 -fsSL -o /dev/null -w '%{url_effective}' \
		"https://github.com/${repo}/releases/latest" 2>/dev/null | sed -n 's#.*/releases/tag/##p')"
	[ -n "$tag" ] || {
		echo "bake-momo-dashboard: cannot resolve the latest release of ${repo}" >&2
		return 1
	}
	printf '%s\n' "$tag"
}

resolve_tag_commit() {
	local repo="$1" tag="$2" peeled plain
	peeled="$(git ls-remote --tags "https://github.com/${repo}.git" "refs/tags/${tag}^{}" 2>/dev/null | awk '{ print $1; exit }' || true)"
	if [ -n "$peeled" ]; then
		printf '%s\n' "$peeled"
		return 0
	fi
	plain="$(git ls-remote --tags "https://github.com/${repo}.git" "refs/tags/${tag}" 2>/dev/null | awk '{ print $1; exit }' || true)"
	[ -n "$plain" ] || {
		echo "bake-momo-dashboard: cannot resolve commit for Yacd-meta tag ${tag}" >&2
		return 1
	}
	printf '%s\n' "$plain"
}

if [ -z "$VERSION" ]; then
	VERSION="$(resolve_latest_tag MetaCubeX/Yacd-meta)"
	if [ -z "$VERSION" ]; then
		echo "bake-momo-dashboard: failed to resolve latest Yacd-meta release" >&2
		exit 1
	fi
	echo "bake-momo-dashboard: latest Yacd-meta release is ${VERSION}"
fi

case "$VERSION" in
	v[0-9]*) ;;
	*) echo "bake-momo-dashboard: Yacd-meta version must be a release tag like vX.Y.Z, got '$VERSION'" >&2; exit 1 ;;
esac
if ! printf '%s' "$VERSION" | grep -Eq '^v[0-9][0-9A-Za-z._-]*$'; then
	echo "bake-momo-dashboard: unsafe Yacd-meta version '$VERSION'" >&2
	exit 1
fi

if [ -z "$COMMIT" ]; then
	COMMIT="$(resolve_tag_commit MetaCubeX/Yacd-meta "$VERSION")"
	echo "bake-momo-dashboard: ${VERSION} resolves to commit ${COMMIT}"
fi
case "$COMMIT" in
	*[!0-9a-fA-F]*) echo "bake-momo-dashboard: Yacd-meta commit must be a 40-character hex commit" >&2; exit 1 ;;
esac
if [ "${#COMMIT}" -ne 40 ]; then
	echo "bake-momo-dashboard: Yacd-meta commit must be a 40-character hex commit" >&2
	exit 1
fi

URL="https://github.com/MetaCubeX/Yacd-meta/archive/${COMMIT}.zip"
DEST="$ROOT/files/usr/share/momo/ui"
PIN_FILE="$ROOT/yacd-meta.pin"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "bake-momo-dashboard: downloading Yacd-meta ${VERSION} source (${COMMIT:0:12})"
curl --retry 5 --retry-delay 5 -fsSL -o "$TMP/yacd-meta-src.zip" "$URL"
SHA256="$(sha256sum "$TMP/yacd-meta-src.zip" | awk '{print $1}')"

unzip -q "$TMP/yacd-meta-src.zip" -d "$TMP/unpack"

if [ -n "$(find "$TMP/unpack" -type l -print -quit)" ]; then
	echo "bake-momo-dashboard: refusing source archive containing symlinks" >&2
	exit 1
fi

top_dirs="$(find "$TMP/unpack" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
top_entries="$(find "$TMP/unpack" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
if [ "$top_dirs" -ne 1 ] || [ "$top_entries" -ne 1 ]; then
	echo "bake-momo-dashboard: expected exactly one top-level directory in archive (dirs=$top_dirs entries=$top_entries)" >&2
	exit 1
fi
SRC="$(find "$TMP/unpack" -mindepth 1 -maxdepth 1 -type d)"
if [ "$(basename "$SRC")" != "Yacd-meta-${COMMIT}" ]; then
	echo "bake-momo-dashboard: archive root $(basename "$SRC") does not match commit ${COMMIT}" >&2
	exit 1
fi

[ -s "$SRC/index.html" ] || { echo "bake-momo-dashboard: source missing index.html" >&2; exit 1; }
[ -f "$SRC/package.json" ] || { echo "bake-momo-dashboard: source missing package.json" >&2; exit 1; }
[ -f "$SRC/bun.lock" ] || { echo "bake-momo-dashboard: source missing bun.lock" >&2; exit 1; }

read -r pkg_version bun_required < <(python3 - "$SRC/package.json" <<'PY'
import json
import re
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
pm = data.get("packageManager", "")
match = re.search(r"bun@([0-9][^\s]*)", pm)
print(data.get("version", ""), match.group(1) if match else "")
PY
)
[ -n "$pkg_version" ] || { echo "bake-momo-dashboard: cannot read package.json version" >&2; exit 1; }
if [ "$pkg_version" != "${VERSION#v}" ]; then
	echo "bake-momo-dashboard: package.json version '$pkg_version' != release ${VERSION#v}" >&2
	exit 1
fi
[ -n "$bun_required" ] || { echo "bake-momo-dashboard: package.json has no bun packageManager pin" >&2; exit 1; }

# Use an installed Bun when it matches the source; otherwise fetch the exact
# release binary so the firmware build needs no manual Bun pin or setup step.
BUN_BIN=""
if command -v bun >/dev/null 2>&1; then
	installed_bun="$(bun --version 2>/dev/null || true)"
	if [ "$installed_bun" = "$bun_required" ]; then
		BUN_BIN="$(command -v bun)"
		echo "bake-momo-dashboard: using installed bun ${bun_required}"
	fi
fi
if [ -z "$BUN_BIN" ]; then
	case "$(uname -m)" in
		x86_64|amd64) bun_arch="x64" ;;
		aarch64|arm64) bun_arch="aarch64" ;;
		*) echo "bake-momo-dashboard: unsupported architecture $(uname -m) for automatic bun download" >&2; exit 1 ;;
	esac
	bun_url="https://github.com/oven-sh/bun/releases/download/bun-v${bun_required}/bun-linux-${bun_arch}.zip"
	echo "bake-momo-dashboard: downloading bun ${bun_required} (${bun_arch})"
	curl --retry 5 --retry-delay 5 -fsSL -o "$TMP/bun.zip" "$bun_url"
	unzip -q "$TMP/bun.zip" -d "$TMP/bun"
	BUN_BIN="$(find "$TMP/bun" -type f -name bun -print -quit)"
	[ -n "$BUN_BIN" ] || { echo "bake-momo-dashboard: bun archive has no bun binary" >&2; exit 1; }
	chmod +x "$BUN_BIN"
	if [ "$("$BUN_BIN" --version)" != "$bun_required" ]; then
		echo "bake-momo-dashboard: downloaded bun does not report ${bun_required}" >&2
		exit 1
	fi
fi

echo "bake-momo-dashboard: building with bun ${bun_required} (frozen lockfile)"
if ! (cd "$SRC" && "$BUN_BIN" install --frozen-lockfile >"$TMP/install.log" 2>&1 && "$BUN_BIN" --bun run build >"$TMP/build.log" 2>&1); then
	echo "bake-momo-dashboard: bun build failed" >&2
	tail -n 40 "$TMP/install.log" "$TMP/build.log" >&2
	exit 1
fi
PUBLIC="$SRC/public"

[ -s "$PUBLIC/index.html" ] || { echo "bake-momo-dashboard: build produced no public/index.html" >&2; exit 1; }
[ -d "$PUBLIC/assets" ] || { echo "bake-momo-dashboard: build produced no public/assets/" >&2; exit 1; }
grep -Fq '<title>yacd</title>' "$PUBLIC/index.html" || {
	echo "bake-momo-dashboard: built index.html is not Yacd-meta" >&2
	exit 1
}
grep -Fq 'Yet Another Clash Dashboard' "$PUBLIC/index.html" || {
	echo "bake-momo-dashboard: built index.html missing Yacd-meta description" >&2
	exit 1
}
if grep -Eq '(src|href)="/' "$PUBLIC/index.html"; then
	echo "bake-momo-dashboard: built index.html uses root-absolute asset URLs (breaks /ui/)" >&2
	exit 1
fi
if ! grep -Fq "version:\`${pkg_version}\`" "$PUBLIC"/assets/*.js; then
	echo "bake-momo-dashboard: built JS does not report version ${pkg_version}" >&2
	exit 1
fi

js_count="$(find "$PUBLIC/assets" -maxdepth 1 -type f -name '*.js' | wc -l | tr -d ' ')"
css_count="$(find "$PUBLIC/assets" -maxdepth 1 -type f -name '*.css' | wc -l | tr -d ' ')"
fonts="$(find "$PUBLIC" -type f \( -name '*.woff' -o -name '*.woff2' -o -name '*.ttf' \) | wc -l | tr -d ' ')"
[ "$js_count" -gt 0 ] || { echo "bake-momo-dashboard: no assets/*.js in build" >&2; exit 1; }
[ "$css_count" -gt 0 ] || { echo "bake-momo-dashboard: no assets/*.css in build" >&2; exit 1; }
[ "$fonts" -gt 0 ] || { echo "bake-momo-dashboard: no local fonts in build (expected self-contained UI)" >&2; exit 1; }

rm -rf "$DEST"
mkdir -p "$DEST"
cp -a "$PUBLIC/." "$DEST/"

# Normalize modes (build files should not be executable) and sanity-check.
find "$DEST" -type d -exec chmod 755 {} +
find "$DEST" -type f -exec chmod 644 {} +
[ -s "$DEST/index.html" ] || { echo "bake-momo-dashboard: missing index.html in $DEST" >&2; exit 1; }

# Deterministic content hash of the baked tree for sources.lock / audit.
bundle_hash="$(python3 - "$DEST" <<'PY'
import hashlib
import os
import sys

root = sys.argv[1]
digest = hashlib.sha256()
for dirpath, dirnames, filenames in os.walk(root):
    dirnames.sort()
    filenames.sort()
    for name in filenames:
        path = os.path.join(dirpath, name)
        rel = os.path.relpath(path, root).replace(os.sep, "/")
        digest.update(rel.encode("utf-8"))
        digest.update(b"\0")
        with open(path, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                digest.update(chunk)
        digest.update(b"\0")
print(digest.hexdigest())
PY
)"

cat > "$PIN_FILE" <<EOF
version=${VERSION}
commit=${COMMIT}
source_sha256=${SHA256}
bun_version=${bun_required}
bundle_sha256=${bundle_hash}
url=${URL}
EOF

echo "bake-momo-dashboard: Yacd-meta ${VERSION} (${COMMIT:0:12}) -> $DEST ($(find "$DEST" -type f | wc -l | tr -d ' ') files, $(du -sh "$DEST" | awk '{print $1}'), ${js_count} JS/${css_count} CSS, ${fonts} fonts)"
echo "bake-momo-dashboard: source sha256 ${SHA256}, bundle sha256 ${bundle_hash} (recorded in ${PIN_FILE})"

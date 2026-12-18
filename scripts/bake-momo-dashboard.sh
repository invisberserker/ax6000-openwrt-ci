#!/usr/bin/env bash
# Build the pinned Yacd-meta release from source and bake it as momo's read-only dashboard.
#
# Yacd-meta has no prebuilt release assets: upstream's push workflow builds
# master with Bun and deploys `public/` to the `gh-pages` branch as a single
# force-pushed orphan commit on every push. A gh-pages commit is therefore a
# build of master (possibly ahead of the latest release) and can disappear on
# the next force-push, so it cannot reliably track a release.
#
# Instead this script pins an immutable release source archive + git commit:
#   YACD_META_VERSION  release tag (e.g. v0.9.0)
#   YACD_META_COMMIT   commit the tag points to (40 hex chars)
#   YACD_META_SHA256   SHA256 of https://github.com/MetaCubeX/Yacd-meta/archive/<commit>.zip
# It extracts that archive, checks package.json's version and Bun version,
# builds with `bun install --frozen-lockfile && bun run build` (the same commands
# as upstream's deploy workflow), and bakes `public/` into
# files/usr/share/momo/ui. The workflow installs YACD_META_BUN_VERSION via
# oven-sh/setup-bun and records the built tree hash in sources.lock.
#
# momo (like OpenClash) serves its dashboard through sing-box's Clash API
# (`experimental.clash_api.external_ui`). The patched defaults
# (scripts/patch-momo-dashboard.sh) and files/etc/uci-defaults/zzz-dashboard-defaults
# point momo at /rom/usr/share/momo/ui, so reads come from the read-only
# squashfs and "Update Dashboard" fails read-only instead of copying a second
# copy into /etc/momo/run/ui in the overlay.
#
# Usage:
#   YACD_META_VERSION=v0.9.0 \
#   YACD_META_COMMIT=<full 40-char tag commit> \
#   YACD_META_SHA256=<sha256 of commit zip> \
#       scripts/bake-momo-dashboard.sh [openwrt-tree]
#   scripts/bake-momo-dashboard.sh [openwrt-tree] [version] [commit] [sha256]
set -euo pipefail

ROOT="${1:-.}"
VERSION="${2:-${YACD_META_VERSION:-}}"
COMMIT="${3:-${YACD_META_COMMIT:-}}"
SHA256="${4:-${YACD_META_SHA256:-}}"

[ -n "$VERSION" ] || { echo "bake-momo-dashboard: YACD_META_VERSION is not set" >&2; exit 1; }
[ -n "$COMMIT" ] || { echo "bake-momo-dashboard: YACD_META_COMMIT is not set" >&2; exit 1; }
[ -n "$SHA256" ] || { echo "bake-momo-dashboard: YACD_META_SHA256 is not set" >&2; exit 1; }
case "$VERSION" in
	v[0-9]*) ;;
	*) echo "bake-momo-dashboard: YACD_META_VERSION must be a release tag like v0.9.0, got '$VERSION'" >&2; exit 1 ;;
esac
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

command -v bun >/dev/null 2>&1 || {
	echo "bake-momo-dashboard: bun is required to build Yacd-meta (workflow uses YACD_META_BUN_VERSION via setup-bun)" >&2
	exit 1
}

URL="https://github.com/MetaCubeX/Yacd-meta/archive/${COMMIT}.zip"
DEST="$ROOT/files/usr/share/momo/ui"
BUNDLE_HASH_FILE="$ROOT/yacd-meta.bundle.sha256"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "bake-momo-dashboard: downloading Yacd-meta ${VERSION} source (${COMMIT:0:12})"
curl --retry 5 --retry-delay 5 -fsSL -o "$TMP/yacd-meta-src.zip" "$URL"
echo "${SHA256}  $TMP/yacd-meta-src.zip" | sha256sum -c -

unzip -q "$TMP/yacd-meta-src.zip" -d "$TMP/unpack"

if find "$TMP/unpack" -type l | grep -q .; then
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
	echo "bake-momo-dashboard: package.json version '$pkg_version' != pin ${VERSION#v}" >&2
	exit 1
fi
[ -n "$bun_required" ] || { echo "bake-momo-dashboard: package.json has no bun packageManager pin" >&2; exit 1; }
bun_installed="$(bun --version)"
if [ "$bun_installed" != "$bun_required" ]; then
	echo "bake-momo-dashboard: bun $bun_installed installed but Yacd-meta ${VERSION} pins bun@${bun_required}; update YACD_META_BUN_VERSION / setup-bun" >&2
	exit 1
fi

echo "bake-momo-dashboard: building with bun ${bun_installed} (frozen lockfile)"
if ! (cd "$SRC" && bun install --frozen-lockfile >"$TMP/install.log" 2>&1 && bun run build >"$TMP/build.log" 2>&1); then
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
printf '%s\n' "$bundle_hash" > "$BUNDLE_HASH_FILE"

echo "bake-momo-dashboard: Yacd-meta ${VERSION} (${COMMIT:0:12}) -> $DEST ($(find "$DEST" -type f | wc -l | tr -d ' ') files, $(du -sh "$DEST" | awk '{print $1}'), ${js_count} JS/${css_count} CSS, ${fonts} fonts)"
echo "bake-momo-dashboard: source sha256 ${SHA256} verified; bundle sha256 ${bundle_hash}"

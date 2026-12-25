#!/usr/bin/env bash
# Remove the luci feed's duplicate luci-app-openclash copy after `feeds update -a`.
#
# OpenClash is built from the explicit upstream feed (feeds/openclash). The
# coolsnowwolf/luci feed still carries its own luci-app-openclash copy, which
# would collide during `feeds install -a` (and leave duplicate package sources
# under feeds/). Run this after `./scripts/feeds update -a` and before
# `./scripts/feeds update -i` / `./scripts/feeds install -a`.
#
# `feeds update -i` (reindex) is required after the removal: without it the
# luci feed index still lists luci-app-openclash and `feeds install -a` links a
# dangling package/feeds/luci/luci-app-openclash symlink (or installs the wrong
# copy) instead of the explicit upstream package.
#
# Idempotent and fail-fast: does not remove the luci copy unless the explicit
# feeds/openclash/luci-app-openclash/Makefile exists, asserts the duplicate is
# gone, and asserts exactly one OpenClash package Makefile remains under feeds.
#
# Usage: scripts/prepare-feeds.sh [path-to-openwrt-tree]
set -euo pipefail

root="${1:-.}"
feeds="$root/feeds"
[ -d "$feeds" ] || {
	echo "prepare-feeds: $feeds not found (run after ./scripts/feeds update -a)" >&2
	exit 1
}
feeds="$(CDPATH='' cd -- "$feeds" && pwd)"

explicit="$feeds/openclash/luci-app-openclash"
duplicate="$feeds/luci/applications/luci-app-openclash"

# 1. Fail before touching anything if the explicit upstream feed did not land.
if [ ! -f "$explicit/Makefile" ]; then
	echo "prepare-feeds: explicit OpenClash feed package missing: $explicit/Makefile" >&2
	echo "prepare-feeds: check that configs/feeds.conf lists src-git openclash ... and that feeds update -a succeeded" >&2
	exit 1
fi

# 2. Remove the luci feed's duplicate copy (recreated by every `feeds update -a`).
case "$duplicate" in
	"$feeds"/luci/applications/luci-app-openclash) ;;
	*)
		echo "prepare-feeds: refusing unexpected duplicate path: $duplicate" >&2
		exit 1
		;;
esac
if [ -e "$duplicate" ] || [ -L "$duplicate" ]; then
	rm -rf -- "$duplicate"
	echo "prepare-feeds: removed duplicate luci feed copy: $duplicate"
else
	echo "prepare-feeds: duplicate luci feed copy already absent: $duplicate"
fi

# 3. Re-assert both invariants after cleanup.
if [ -e "$duplicate" ] || [ -L "$duplicate" ]; then
	echo "prepare-feeds: duplicate luci feed copy still present: $duplicate" >&2
	exit 1
fi
if [ ! -f "$explicit/Makefile" ]; then
	echo "prepare-feeds: explicit OpenClash feed package missing after cleanup: $explicit/Makefile" >&2
	exit 1
fi

mapfile -t makefiles < <(
	find "$feeds" -path '*/luci-app-openclash/Makefile' -type f \
		-not -path '*/.git/*' 2>/dev/null | sort
)
if [ "${#makefiles[@]}" -ne 1 ] || [ "${makefiles[0]}" != "$explicit/Makefile" ]; then
	echo "prepare-feeds: expected exactly one luci-app-openclash Makefile at $explicit/Makefile, found ${#makefiles[@]}:" >&2
	printf '  %s\n' "${makefiles[@]}" >&2
	exit 1
fi

echo "prepare-feeds: OK (explicit openclash feed package present; luci duplicate absent)"

#!/usr/bin/env bash
# Remove OpenClash's unconditional chown of the core.
#
# The core is baked into the squashfs, and /etc/openclash/clash is a symlink to
# it. chown() follows the symlink and overlayfs copies the whole 60.2 MiB file
# into the writable overlay before applying the metadata change, even when the
# owner is already root:root. UBIFS compresses that to roughly 22-31 MiB, which
# is most of the ~36.6 MiB overlay.
#
# Replace the chown with a no-op instead of guarding it with stat: busybox stat
# is not guaranteed to be enabled in an OpenWrt image and its -L flag is not
# universal. The baked core is root-owned at build time, and a core installed
# through the web UI/core updater is created by the root-owned daemon as well,
# so the chown is unnecessary here.
set -euo pipefail

root="${1:-.}"
feeds="$root/feeds"
[ -d "$feeds" ] || { echo "patch-openclash-init: $feeds not found" >&2; exit 1; }

mapfile -t inits < <(grep -rl 'CLASH="/etc/openclash/clash"' "$feeds" --include=openclash 2>/dev/null || true)
[ "${#inits[@]}" -gt 0 ] || {
	echo "patch-openclash-init: OpenClash init script not found under $feeds" >&2
	exit 1
}

patched=0
for init in "${inits[@]}"; do
	if grep -q 'core is root-owned in squashfs' "$init"; then
		echo "patch-openclash-init: already patched: $init"
		patched=1
		continue
	fi
	count="$(grep -c '^   chown root:root "\$CLASH"$' "$init" || true)"
	if [ "$count" -ne 1 ]; then
		echo "patch-openclash-init: expected exactly one unguarded core chown in $init, found $count" >&2
		exit 1
	fi
	sed -i 's|^   chown root:root "\$CLASH"$|   : # core is root-owned in squashfs; chown would copy it into the overlay|' "$init"
	if grep -q '^   chown root:root "\$CLASH"$' "$init" || ! grep -q 'core is root-owned in squashfs' "$init"; then
		echo "patch-openclash-init: patch verification failed: $init" >&2
		exit 1
	fi
	echo "patch-openclash-init: patched $init"
	patched=1
done
[ "$patched" -eq 1 ]

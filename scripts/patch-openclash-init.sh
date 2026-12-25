#!/usr/bin/env bash
# Remove OpenClash's unguarded chown of the managed core.
#
# The core is baked into the squashfs read-only. At startup OpenClash's init
# runs `chown root:root` on the managed core path (`$meta_core_path`; older feed
# revisions did it through the `$CLASH` symlink). On squashfs chown triggers
# overlayfs copy-up of the whole 60.2 MiB file before applying the metadata
# change, even when the owner is already root:root. UBIFS compresses that to
# roughly 22-31 MiB, which is most of the ~36.6 MiB overlay.
#
# Replace the unguarded chown with a no-op instead of guarding it with stat:
# busybox stat is not guaranteed to be enabled in an OpenWrt image and its -L
# flag is not universal. The baked core is root-owned at build time, and a core
# installed through the web UI/core updater is created by the root-owned daemon
# as well, so the chown is unnecessary here. The guarded `! -x` chmod/chown
# block is left intact: the baked core is 0755, so it never takes that path,
# while it remains useful for a runtime-installed non-executable core.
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
	# Match the top-level (exactly 3-space indented) managed-core chown: the
	# legacy `chown root:root "$CLASH"` form or the newer
	# `[ -f "$meta_core_path" ] && ... && chown root:root "$meta_core_path"`
	# chain. Indented (6-space) chown inside the `! -x` block is deliberately
	# not matched; see the comment above.
	unguarded='^   (chown|[^ ].* )?chown root:root "\$(CLASH|meta_core_path)"[[:space:]]*$'
	count="$(grep -cE "$unguarded" "$init" || true)"
	if [ "$count" -ne 1 ]; then
		echo "patch-openclash-init: expected exactly one unguarded core chown (root:root on \$CLASH or \$meta_core_path) in $init, found $count; upstream init changed, review scripts/patch-openclash-init.sh" >&2
		exit 1
	fi
	sed -i -E "s~$unguarded~   : # core is root-owned in squashfs; chown would copy it into the overlay~" "$init"
	if grep -qE "$unguarded" "$init" || ! grep -q 'core is root-owned in squashfs' "$init"; then
		echo "patch-openclash-init: patch verification failed: $init" >&2
		exit 1
	fi
	echo "patch-openclash-init: patched $init"
	patched=1
done
[ "$patched" -eq 1 ]

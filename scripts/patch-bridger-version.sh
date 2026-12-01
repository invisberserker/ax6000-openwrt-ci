#!/usr/bin/env bash
# Point lede's bridger package at a newer upstream commit.
#
# lede still pins bridger from 2023-05-12. The AX6000's LAN ports are MT7531
# DSA user ports, and that old bridger loops over the ingress device chain
# starting at the innermost device. On a DSA switch the switch is asked first;
# it can answer "success" without installing a rule, after which the flow
# stays on the CPU for its whole lifetime. Upstream commits 2a2d126
# ("offload on the outermost device of the chain first") and 7a0d64f
# ("report netlink errors back to the caller") fix that path.
set -euo pipefail

root="${1:-.}"
mk="$root/package/network/services/bridger/Makefile"
[ -f "$mk" ] || { echo "patch-bridger-version: $mk not found" >&2; exit 1; }

want_date="2026-09-18"
want_ver="2a2d1261d12e3054b9e3f9e134f51048bb1ba1ad"

if grep -q "^PKG_SOURCE_VERSION:=${want_ver}$" "$mk"; then
	echo "patch-bridger-version: already at $want_ver"
	exit 0
fi
grep -q '^PKG_SOURCE_VERSION:=' "$mk" || {
	echo "patch-bridger-version: PKG_SOURCE_VERSION not found in $mk" >&2
	exit 1
}
sed -i \
	-e "s|^PKG_SOURCE_DATE:=.*|PKG_SOURCE_DATE:=${want_date}|" \
	-e "s|^PKG_SOURCE_VERSION:=.*|PKG_SOURCE_VERSION:=${want_ver}|" \
	"$mk"
# drop the stale mirror hash; the git checkout is fetched directly
sed -i '/^PKG_MIRROR_HASH:=/d' "$mk"
grep -q "^PKG_SOURCE_VERSION:=${want_ver}$" "$mk" || {
	echo "patch-bridger-version: patch verification failed: $mk" >&2
	exit 1
}
echo "patch-bridger-version: pinned bridger to $want_ver ($want_date)"

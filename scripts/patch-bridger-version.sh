#!/usr/bin/env bash
# Point lede's bridger package at upstream master (experiment branch only).
#
# lede still pins bridger from 2023-05-12. The AX6000's LAN ports are MT7531
# DSA user ports, and that old bridger can accept a fake "success" from the
# switch without installing an offload rule. Upstream master includes the DSA
# offload fixes (2a2d126 "offload on the outermost device of the chain first",
# 7a0d64f "report netlink errors back to the caller") plus the newer MAT/client
# bridge work. This is deliberately not merged to master until it builds and
# behaves.
set -euo pipefail

root="${1:-.}"
mk="$root/package/network/services/bridger/Makefile"
[ -f "$mk" ] || { echo "patch-bridger-version: $mk not found" >&2; exit 1; }

want_date="2026-11-22"
want_ver="8c0806b72d3fc69a1c3a020ee98e9ecdbeca07c6"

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
# Keep this dependency list in sync with upstream CMakeLists when bumping:
#   build:   libbpf libubox libubus libudebug libnl-tiny $(BPF_DEPENDS)
#   runtime: kmod-sched-core (sch_ingress/act_mirred), kmod-sched-flower,
#            kmod-sched-bpf, kmod-sched-act-vlan, WED + mt7986-wo-firmware
# libudebug is new since upstream 544551f (2025-08-10); lede's package metadata
# predates it, and OpenWrt does not inspect upstream CMake files.
if ! grep -q '+libudebug' "$mk"; then
	sed -i 's|^\([[:space:]]*DEPENDS:=.*\)$|\1 +libudebug|' "$mk"
fi
grep -q '+libudebug' "$mk" || {
	echo "patch-bridger-version: could not add libudebug dependency: $mk" >&2
	exit 1
}
grep -q "^PKG_SOURCE_VERSION:=${want_ver}$" "$mk" || {
	echo "patch-bridger-version: patch verification failed: $mk" >&2
	exit 1
}
echo "patch-bridger-version: pinned bridger to $want_ver ($want_date)"

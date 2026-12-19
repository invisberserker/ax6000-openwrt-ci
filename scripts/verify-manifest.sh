#!/usr/bin/env bash
# Verify the built image, manifest, size, UBI headroom, baked mihomo core,
# OpenClash contracts and sysupgrade metadata.
# Usage: scripts/verify-manifest.sh [target-dir]
set -euo pipefail

DIR="${1:-bin/targets/mediatek/filogic}"
MAX_IMAGE_BYTES="${MAX_IMAGE_BYTES:-85000000}" # ~81.1 MiB ceiling (leaves >= ~25 MiB raw UBI overlay on 110 MiB UBI)
UBI_USABLE_BYTES="${UBI_USABLE_BYTES:-111149056}" # 106 MiB typical usable UBI volume space on 110 MiB custom U-Boot layout

[ -d "$DIR" ] || { echo "verify-manifest: missing $DIR" >&2; exit 1; }

MANIFEST="$(find "$DIR" -maxdepth 1 -name '*.manifest' -type f | head -n1 || true)"
[ -n "$MANIFEST" ] || { echo "verify-manifest: no *.manifest in $DIR" >&2; exit 1; }

fail=0
has_pkg() {
	local pkg="$1"
	awk -v p="$pkg" '$1 == p { found = 1 } END { exit found ? 0 : 1 }' "$MANIFEST" || {
		echo "verify-manifest: missing package $pkg" >&2
		fail=1
	}
}
no_pkg() {
	local pkg="$1"
	if awk -v p="$pkg" '$1 == p { found = 1 } END { exit found ? 0 : 1 }' "$MANIFEST"; then
		echo "verify-manifest: forbidden package $pkg" >&2
		fail=1
	fi
}

# Must be present
for p in \
	luci-app-openclash \
	luci-app-ssr-plus \
	xray-core \
	luci-compat \
	rpcd \
	libubus-lua \
	libuci-lua \
	luci-lib-jsonc \
	luci-lib-nixio \
	lua-neturl \
	coreutils \
	ipt2socks \
	dns2tcp \
	microsocks \
	nping \
	resolveip \
	lyaml \
	idn2 \
	coreutils-timeout \
	apk-openssl \
	luci-app-package-manager \
	luci-proto-ppp \
	luci-app-firewall \
	luci-app-upnp \
	miniupnpd-nftables \
	luci-app-ddns \
	ddns-scripts \
	luci-app-arpbind \
	luci-app-wol \
	etherwake \
	luci-app-nlbwmon \
	luci-lib-chartjs \
	luci-app-autoreboot \
	htop \
	dnsmasq-full \
	ipset \
	kmod-tun \
	kmod-inet-diag \
	kmod-nft-tproxy \
	kmod-nft-fullcone \
	kmod-nft-nat \
	kmod-nft-socket \
	kmod-nft-offload \
	kmod-nf-flow \
	mt7986-wo-firmware \
	kmod-sched-core \
	kmod-sched-bpf \
	kmod-tcp-bbr \
	kmod-sched \
	kmod-xdp-sockets-diag \
	iw \
	iwinfo \
	wireless-regdb \
	wpad-basic-mbedtls \
	ppp \
	ppp-mod-pppoe \
	zram-swap \
	htpdate \
	ruby \
	ruby-yaml \
	bash \
	curl \
	ca-bundle \
	ip-full \
	unzip
do
	has_pkg "$p"
done

# Must not be present
for p in \
	dnsmasq \
	opkg \
	apk-mbedtls \
	ddns-scripts_aliyun \
	ddns-scripts_dnspod \
	luci-app-vsftpd \
	vsftpd-alt \
	luci-app-vlmcsd \
	vlmcsd \
	luci-app-filetransfer \
	luci-app-accesscontrol \
	luci-app-turboacc \
	coremark \
	kmod-veth \
	shadowsocks-rust-sslocal \
	shadowsocks-rust-ssserver \
	shadowsocks-libev-ss-local \
	shadowsocks-libev-ss-server \
	shadowsocks-libev-ss-redir \
	shadowsocksr-libev-ssr-local \
	shadowsocksr-libev-ssr-redir \
	shadowsocksr-libev-ssr-server \
	simple-obfs-client \
	v2ray-core \
	v2ray-plugin \
	hysteria \
	tuic-client \
	naiveproxy \
	kcptun-client \
	shadow-tls \
	trojan \
	chinadns-ng \
	mosdns \
	dnsproxy \
	redsocks2 \
	dns2socks-rust \
	3proxy \
	mihomo \
	momo \
	luci-app-momo \
	sing-box \
	v2ray-geoip \
	v2ray-geosite
do
	no_pkg "$p"
done

# English-only LuCI: no translation packages in the image either.
if awk '$1 ~ /^luci-i18n-/' "$MANIFEST" | grep -q .; then
	echo "verify-manifest: forbidden LuCI translation package present" >&2
	fail=1
fi

IMAGE="$(find "$DIR" -maxdepth 1 -name '*sysupgrade*.bin' -type f | head -n1 || true)"
[ -n "$IMAGE" ] || { echo "verify-manifest: no sysupgrade image in $DIR" >&2; exit 1; }

SIZE="$(stat -c%s "$IMAGE")"
printf 'verify-manifest: image %s = %s bytes (%.2f MiB), limit %s bytes (%.2f MiB)\n' \
	"$(basename "$IMAGE")" "$SIZE" "$(awk -v b="$SIZE" 'BEGIN { printf "%.2f", b/1048576 }')" \
	"$MAX_IMAGE_BYTES" "$(awk -v b="$MAX_IMAGE_BYTES" 'BEGIN { printf "%.2f", b/1048576 }')"
if [ "$SIZE" -gt "$MAX_IMAGE_BYTES" ]; then
	echo "verify-manifest: image exceeds size ceiling" >&2
	fail=1
fi

# sysupgrade-tar layout: a CONTROL file and root/kernel entries, plus byte sums
# for the UBI headroom calculation.
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
TAR_VERBOSE="$TMP_DIR/tar.list"
tar -tvf "$IMAGE" > "$TAR_VERBOSE" 2>/dev/null || true

if ! awk '{ print $NF }' "$TAR_VERBOSE" | grep -qE '/CONTROL$'; then
	echo "verify-manifest: image has no CONTROL file" >&2
	fail=1
else
	CONTROL="$(awk '{ print $NF }' "$TAR_VERBOSE" | grep -E '/CONTROL$' | head -n1)"
	BOARD="$(tar -xOf "$IMAGE" "$CONTROL" 2>/dev/null | sed -n 's/^BOARD=//p' | head -n1 || true)"
	if [ "$BOARD" != "xiaomi_redmi-router-ax6000" ]; then
		echo "verify-manifest: unexpected BOARD='$BOARD' (want xiaomi_redmi-router-ax6000)" >&2
		fail=1
	else
		echo "verify-manifest: BOARD=$BOARD"
	fi
fi

KERNEL_BYTES="$(awk '$NF ~ /\/kernel$/ { sum += $3 } END { print sum + 0 }' "$TAR_VERBOSE")"
ROOT_ENTRY="$(awk '$NF ~ /\/root$/ { print $NF; exit }' "$TAR_VERBOSE")"
ROOT_BYTES="$(awk '$NF ~ /\/root$/ { sum += $3 } END { print sum + 0 }' "$TAR_VERBOSE")"

if [ "$KERNEL_BYTES" -eq 0 ]; then
	echo "verify-manifest: image has no kernel entry" >&2
	fail=1
fi
if [ -z "$ROOT_ENTRY" ] || [ "$ROOT_BYTES" -eq 0 ]; then
	echo "verify-manifest: image has no root entry" >&2
	fail=1
fi

if [ "$KERNEL_BYTES" -gt 0 ] && [ "$ROOT_BYTES" -gt 0 ]; then
	TOTAL_VOL_BYTES=$((KERNEL_BYTES + ROOT_BYTES))
	if [ "$TOTAL_VOL_BYTES" -gt "$MAX_IMAGE_BYTES" ]; then
		echo "verify-manifest: kernel+root ($TOTAL_VOL_BYTES bytes) exceeds ceiling ($MAX_IMAGE_BYTES)" >&2
		fail=1
	fi
	RAW_OVERLAY_BYTES=$((UBI_USABLE_BYTES - TOTAL_VOL_BYTES))
	if [ "$RAW_OVERLAY_BYTES" -lt 0 ]; then
		RAW_OVERLAY_BYTES=0
	fi
	USABLE_UBIFS_BYTES="$(awk -v b="$RAW_OVERLAY_BYTES" 'BEGIN { printf "%.0f", b * 0.88 }')"
	printf 'verify-manifest: UBI layout: kernel=%.2f MiB, rootfs=%.2f MiB, kernel+rootfs=%.2f MiB\n' \
		"$(awk -v b="$KERNEL_BYTES" 'BEGIN { printf "%.2f", b/1048576 }')" \
		"$(awk -v b="$ROOT_BYTES" 'BEGIN { printf "%.2f", b/1048576 }')" \
		"$(awk -v b="$TOTAL_VOL_BYTES" 'BEGIN { printf "%.2f", b/1048576 }')"
	printf 'verify-manifest: UBI headroom (~106 MiB usable): ~%.2f MiB raw rootfs_data (~%.2f MiB usable UBIFS overlay)\n' \
		"$(awk -v b="$RAW_OVERLAY_BYTES" 'BEGIN { printf "%.2f", b/1048576 }')" \
		"$(awk -v b="$USABLE_UBIFS_BYTES" 'BEGIN { printf "%.2f", b/1048576 }')"
fi

# Verify the baked mihomo core and the OpenClash contracts in the squashfs.
if [ -n "$ROOT_ENTRY" ] && command -v unsquashfs >/dev/null 2>&1; then
	ROOT_IMG="$TMP_DIR/root.squashfs"
	SQFS_LIST="$TMP_DIR/squashfs.list"
	tar -xOf "$IMAGE" "$ROOT_ENTRY" > "$ROOT_IMG"
	unsquashfs -ll "$ROOT_IMG" > "$SQFS_LIST"
	core="etc/openclash/core/clash_meta"
	line="$(awk -v p="$core" '$NF == "squashfs-root/" p || $NF == p { print; exit }' "$SQFS_LIST")"
	if [ -z "$line" ]; then
		echo "verify-manifest: missing baked core /$core in squashfs" >&2
		fail=1
	else
		perms="$(echo "$line" | awk '{ print $1 }')"
		owner="$(echo "$line" | awk '{ print $2 }')"
		cbytes="$(echo "$line" | awk '{ print $3 }')"
		if [ "$perms" != "-rwxr-xr-x" ] || [ "$owner" != "root/root" ]; then
			echo "verify-manifest: bad mode/owner for /$core: $perms $owner (want -rwxr-xr-x root/root)" >&2
			fail=1
		else
			printf 'verify-manifest: baked /%s = %s bytes (%.2f MiB), %s %s\n' \
				"$core" "$cbytes" "$(awk -v b="$cbytes" 'BEGIN { printf "%.2f", b/1048576 }')" "$perms" "$owner"
		fi
	fi

	# OpenClash's init must carry the no-op chown patch; otherwise the first
	# proxy start copies the 54.7 MiB core into the overlay.
	if ! unsquashfs -cat "$ROOT_IMG" etc/init.d/openclash 2>/dev/null | grep -F 'core is root-owned in squashfs' >/dev/null; then
		echo "verify-manifest: OpenClash init is not patched (core chown no-op missing)" >&2
		fail=1
	fi
	if unsquashfs -cat "$ROOT_IMG" etc/init.d/openclash 2>/dev/null | grep -Fx "   chown root:root \"\$CLASH\"" >/dev/null; then
		echo "verify-manifest: OpenClash init still has the unconditional core chown" >&2
		fail=1
	fi

	# The fallback keeps OpenClash's upstream-bundled dashboard; its configured
	# default must exist in the squashfs (guards an upstream default/bundle drift).
	dash_name="$(unsquashfs -cat "$ROOT_IMG" etc/config/openclash 2>/dev/null | sed -n "s/^[[:space:]]*option[[:space:]]*default_dashboard[[:space:]]*'\([^']*\)'.*/\1/p" | head -n 1)"
	if [ -z "$dash_name" ]; then
		echo "verify-manifest: OpenClash default_dashboard missing from /etc/config/openclash" >&2
		fail=1
	elif ! awk -v p="squashfs-root/usr/share/openclash/ui/${dash_name}/index.html" '$NF == p { found = 1 } END { exit found ? 0 : 1 }' "$SQFS_LIST"; then
		echo "verify-manifest: OpenClash default dashboard /usr/share/openclash/ui/${dash_name}/index.html is not baked" >&2
		fail=1
	else
		echo "verify-manifest: OpenClash default dashboard = ${dash_name}"
	fi

	if ! unsquashfs -cat "$ROOT_IMG" etc/uci-defaults/99-router-defaults 2>/dev/null | grep -F "openclash.config.small_flash_memory='0'" >/dev/null; then
		echo "verify-manifest: 99-router-defaults lost the OpenClash small_flash_memory=0 guard" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/uci-defaults/99-zz-immutable-apk 2>/dev/null | grep -F '/etc/apk/repositories.d/distfeeds.list' >/dev/null; then
		echo "verify-manifest: 99-zz-immutable-apk feed-clear script missing from squashfs" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/uci-defaults/zzz-openclash-keep 2>/dev/null | grep -F '/etc/openclash/config/' >/dev/null; then
		echo "verify-manifest: zzz-openclash-keep data keep-list missing from squashfs" >&2
		fail=1
	fi
fi

# Convenience checksum file for the artifact/release.
(
	cd "$DIR"
	sha256sum ./*sysupgrade*.bin ./*.manifest > SHA256SUMS
)
echo "verify-manifest: wrote $DIR/SHA256SUMS"

if [ "$fail" -ne 0 ]; then
	echo "verify-manifest: FAILED" >&2
	exit 1
fi

echo "verify-manifest: OK"

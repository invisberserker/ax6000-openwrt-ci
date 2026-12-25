#!/usr/bin/env bash
# Verify the built image, manifest, size, UBI headroom, baked cores/dashboards and
# sysupgrade metadata.
# Usage: scripts/verify-manifest.sh [target-dir]
set -euo pipefail

DIR="${1:-bin/targets/mediatek/filogic}"
MAX_IMAGE_BYTES="${MAX_IMAGE_BYTES:-85000000}" # ~81.1 MiB ceiling (leaves >= ~25 MiB raw UBI overlay on 110 MiB UBI)
UBI_USABLE_BYTES="${UBI_USABLE_BYTES:-111149056}" # 106 MiB typical usable UBI volume space on 110 MiB custom U-Boot layout
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
GUARD_CHECK="$SCRIPT_DIR/check-openclash-guard.py"

[ -d "$DIR" ] || { echo "verify-manifest: missing $DIR" >&2; exit 1; }
[ -f "$GUARD_CHECK" ] || { echo "verify-manifest: missing helper $GUARD_CHECK" >&2; exit 1; }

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
	momo \
	luci-app-momo \
	luci-compat \
	rpcd \
	rpcd-mod-ucode \
	rpcd-mod-file \
	libubus-lua \
	luci-lib-jsonc \
	luci-lib-nixio \
	ucode \
	ucode-mod-fs \
	ucode-mod-ubus \
	ucode-mod-uci \
	jsonfilter \
	jshn \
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
	nftables-json \
	kmod-tun \
	kmod-dummy \
	kmod-inet-diag \
	kmod-netlink-diag \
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
	luci-app-ssr-plus \
	xray-core \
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
	sing-box \
	v2ray-geoip \
	v2ray-geosite
do
	no_pkg "$p"
done

# Post-build backstop for the English-only check in verify-config.sh:
# verify-config.sh is the primary pre-compile gate (a selected LUCI_LANG_* /
# luci-i18n-* fails before compile); this confirms the actual built package
# manifest agrees. If it fires here, the compile step may have succeeded but
# the workflow run fails and no artifact/release is published.
if awk '$1 ~ /^luci-i18n-/ { found = 1 } END { exit found ? 0 : 1 }' "$MANIFEST"; then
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

# sysupgrade-tar layout: a CONTROL file and root/kernel entries.
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
TAR_VERBOSE="$TMP_DIR/tar.list"
tar -tvf "$IMAGE" > "$TAR_VERBOSE" 2>/dev/null || true

if ! grep -qE '/CONTROL$' "$TAR_VERBOSE"; then
	echo "verify-manifest: image has no CONTROL file" >&2
	fail=1
else
	CONTROL="$(awk '{ n = split($0, a, " "); if (a[n] ~ /\/CONTROL$/) { print a[n]; exit } }' "$TAR_VERBOSE")"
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

# Verify both baked proxy cores exist inside the squashfs rootfs with 0755 root/root.
if [ -n "$ROOT_ENTRY" ] && command -v unsquashfs >/dev/null 2>&1; then
	ROOT_IMG="$TMP_DIR/root.squashfs"
	SQFS_LIST="$TMP_DIR/squashfs.list"
	tar -xOf "$IMAGE" "$ROOT_ENTRY" > "$ROOT_IMG"
	unsquashfs -ll "$ROOT_IMG" > "$SQFS_LIST"
	for core in etc/openclash/core/clash_meta usr/bin/sing-box; do
		line="$(awk -v p="$core" '$NF == "squashfs-root/" p || $NF == p { print; exit }' "$SQFS_LIST")"
		if [ -z "$line" ]; then
			echo "verify-manifest: missing baked core /$core in squashfs" >&2
			fail=1
			continue
		fi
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
	done

	# Exact OpenClash core layout + init guard + china_ip_route default.
	# Only /etc/openclash/core/clash_meta (0755 root:root, regular file) may
	# exist under /etc/openclash/core, and no /etc/openclash/clash entry may
	# be baked (the init creates the symlink at runtime).
	if ! python3 "$GUARD_CHECK" check-core-list "$SQFS_LIST" --label "verify-manifest: OpenClash core layout"; then
		fail=1
	fi
	OC_INIT="$TMP_DIR/openclash.init"
	OC_CONFIG="$TMP_DIR/openclash.config"
	if ! unsquashfs -cat "$ROOT_IMG" etc/init.d/openclash > "$OC_INIT" 2>/dev/null; then
		echo "verify-manifest: missing OpenClash init /etc/init.d/openclash in squashfs" >&2
		fail=1
	else
		if ! grep -F 'SAFE_PATHS=/usr/share/openclash:/rom/usr/share/openclash:/etc/ssl' "$OC_INIT" >/dev/null; then
			echo "verify-manifest: OpenClash init lacks /rom/usr/share/openclash in SAFE_PATHS" >&2
			fail=1
		fi
		if ! python3 "$GUARD_CHECK" check-init "$OC_INIT" --label "verify-manifest: OpenClash init"; then
			fail=1
		fi
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/config/openclash > "$OC_CONFIG" 2>/dev/null; then
		echo "verify-manifest: missing OpenClash config /etc/config/openclash in squashfs" >&2
		fail=1
	elif ! python3 "$GUARD_CHECK" check-config "$OC_CONFIG" --label "verify-manifest: OpenClash package config"; then
		fail=1
	fi

	# Baked Momo dashboard (Yacd-meta): served from /rom by
	# momo.mixin.external_control_ui_path (set by etc/uci-defaults/zzz-dashboard-defaults).
	dash_index="$(awk '$NF == "squashfs-root/usr/share/momo/ui/index.html" { print; exit }' "$SQFS_LIST")"
	if [ -z "$dash_index" ]; then
		echo "verify-manifest: missing baked /usr/share/momo/ui/index.html in squashfs" >&2
		fail=1
	else
		dash_owner="$(echo "$dash_index" | awk '{ print $2 }')"
		dash_bytes="$(echo "$dash_index" | awk '{ print $3 }')"
		if [ "$dash_owner" != "root/root" ] || [ "$dash_bytes" -lt 100 ]; then
			echo "verify-manifest: bad baked dashboard index: $dash_index" >&2
			fail=1
		else
			printf 'verify-manifest: baked /usr/share/momo/ui/index.html = %s bytes, %s\n' "$dash_bytes" "$dash_owner"
		fi
	fi
	dash_js="$(awk '$NF ~ /^squashfs-root\/usr\/share\/momo\/ui\/assets\/.*\.js$/ { n++ } END { print n + 0 }' "$SQFS_LIST")"
	if [ "$dash_js" -lt 1 ]; then
		echo "verify-manifest: missing baked /usr/share/momo/ui/assets/*.js in squashfs" >&2
		fail=1
	else
		echo "verify-manifest: baked momo Yacd-meta JS assets = $dash_js"
	fi
	dash_css="$(awk '$NF ~ /^squashfs-root\/usr\/share\/momo\/ui\/assets\/.*\.css$/ { n++ } END { print n + 0 }' "$SQFS_LIST")"
	if [ "$dash_css" -lt 1 ]; then
		echo "verify-manifest: missing baked /usr/share/momo/ui/assets/*.css in squashfs" >&2
		fail=1
	fi
	dash_fonts="$(awk '$NF ~ /^squashfs-root\/usr\/share\/momo\/ui\/.*\.(woff2?|ttf)$/ { n++ } END { print n + 0 }' "$SQFS_LIST")"
	if [ "$dash_fonts" -lt 1 ]; then
		echo "verify-manifest: baked momo Yacd-meta dashboard has no local fonts" >&2
		fail=1
	else
		echo "verify-manifest: baked momo Yacd-meta local font files = $dash_fonts"
	fi
	if ! unsquashfs -cat "$ROOT_IMG" usr/share/momo/ui/index.html 2>/dev/null | grep -F '<title>yacd</title>' >/dev/null; then
		echo "verify-manifest: baked momo UI is not Yacd-meta (index title changed)" >&2
		fail=1
	fi
	if unsquashfs -cat "$ROOT_IMG" usr/share/momo/ui/index.html 2>/dev/null | grep -qi 'zashboard'; then
		echo "verify-manifest: baked momo UI still contains zashboard markup" >&2
		fail=1
	fi
	if awk '$NF ~ /^squashfs-root\/usr\/share\/momo\/ui\/.*zashboard/ { found = 1 } END { exit found ? 0 : 1 }' "$SQFS_LIST"; then
		echo "verify-manifest: zashboard files still present under /usr/share/momo/ui" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/uci-defaults/zzz-dashboard-defaults 2>/dev/null | grep -F "momo.mixin.external_control_ui_path='/rom/usr/share/momo/ui'" >/dev/null; then
		echo "verify-manifest: zzz-dashboard-defaults does not point momo external_ui at /rom/usr/share/momo/ui" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/uci-defaults/zzz-dashboard-defaults 2>/dev/null | grep -F "momo.mixin.external_control_ui_download_url='https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip'" >/dev/null; then
		echo "verify-manifest: zzz-dashboard-defaults does not set the Yacd-meta update URL" >&2
		fail=1
	fi
	if unsquashfs -cat "$ROOT_IMG" etc/uci-defaults/99-router-defaults 2>/dev/null | grep -F '/rom/usr/share/momo/ui' >/dev/null; then
		echo "verify-manifest: 99-router-defaults still sets momo dashboard defaults (should be in zzz-dashboard-defaults)" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/uci-defaults/99-router-defaults 2>/dev/null | grep -F "openclash.config.small_flash_memory='0'" >/dev/null; then
		echo "verify-manifest: 99-router-defaults lost the OpenClash small_flash_memory=0 guard" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/uci-defaults/99-router-defaults 2>/dev/null | grep -F 'root:x:0:0:root:/root:/bin/ash' >/dev/null; then
		echo "verify-manifest: 99-router-defaults lost the root-login-shell normalization" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/passwd 2>/dev/null | grep -E '^root:[^:]*:0:0:[^:]*:[^:]*:/bin/bash$' >/dev/null; then
		echo "verify-manifest: root login shell in /etc/passwd is not /bin/bash" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/shells 2>/dev/null | grep -x '/bin/bash' >/dev/null; then
		echo "verify-manifest: /etc/shells does not list /bin/bash" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/config/momo 2>/dev/null | grep -F "option 'external_control_ui_path' '/rom/usr/share/momo/ui'" >/dev/null; then
		echo "verify-manifest: /etc/config/momo default UI path is not the baked /rom path" >&2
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

	# OpenClash serves the baked MetaCubeXD from /rom; zashboard is not baked and
	# runtime updates are read-only (patch-openclash-dashboard.sh).
	oc_index="$(awk '$NF == "squashfs-root/usr/share/openclash/ui/metacubexd/index.html" { print; exit }' "$SQFS_LIST")"
	if [ -z "$oc_index" ]; then
		echo "verify-manifest: missing baked /usr/share/openclash/ui/metacubexd/index.html in squashfs" >&2
		fail=1
	else
		oc_owner="$(echo "$oc_index" | awk '{ print $2 }')"
		oc_bytes="$(echo "$oc_index" | awk '{ print $3 }')"
		if [ "$oc_owner" != "root/root" ] || [ "$oc_bytes" -lt 100 ]; then
			echo "verify-manifest: bad baked OpenClash dashboard index: $oc_index" >&2
			fail=1
		else
			printf 'verify-manifest: baked /usr/share/openclash/ui/metacubexd/index.html = %s bytes, %s\n' "$oc_bytes" "$oc_owner"
		fi
	fi
	oc_js="$(awk '$NF ~ /^squashfs-root\/usr\/share\/openclash\/ui\/metacubexd\/_nuxt\/.*\.js$/ { n++ } END { print n + 0 }' "$SQFS_LIST")"
	if [ "$oc_js" -lt 1 ]; then
		echo "verify-manifest: missing baked /usr/share/openclash/ui/metacubexd/_nuxt/*.js in squashfs" >&2
		fail=1
	else
		echo "verify-manifest: baked OpenClash MetaCubeXD JS assets = $oc_js"
	fi
	oc_fonts="$(awk '$NF ~ /^squashfs-root\/usr\/share\/openclash\/ui\/metacubexd\/.*\.(woff2?|ttf)$/ { n++ } END { print n + 0 }' "$SQFS_LIST")"
	if [ "$oc_fonts" -lt 1 ]; then
		echo "verify-manifest: baked OpenClash MetaCubeXD dashboard has no local fonts" >&2
		fail=1
	else
		echo "verify-manifest: baked OpenClash MetaCubeXD local font files = $oc_fonts"
	fi
	if awk '$NF ~ /^squashfs-root\/usr\/share\/openclash\/ui\/zashboard(\/|$)/ { found = 1 } END { exit found ? 0 : 1 }' "$SQFS_LIST"; then
		echo "verify-manifest: zashboard files still present under /usr/share/openclash/ui" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" usr/share/openclash/ui/metacubexd/index.html 2>/dev/null | grep -F '<title>MetaCubeXD</title>' >/dev/null; then
		echo "verify-manifest: baked OpenClash UI is not MetaCubeXD (index title changed)" >&2
		fail=1
	fi
	if awk '{ p = $NF; sub(/\/$/, "", p); if (p ~ /^squashfs-root\/usr\/share\/openclash\/ui\/[^/]+$/ && p !~ /\/ui\/metacubexd$/) { found = 1 } } END { exit found ? 0 : 1 }' "$SQFS_LIST"; then
		echo "verify-manifest: unexpected dashboard directory under /usr/share/openclash/ui" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" usr/share/openclash/yml_change.sh 2>/dev/null | grep -F "Value['external-ui'] = '/rom/usr/share/openclash/ui'" >/dev/null; then
		echo "verify-manifest: OpenClash yml_change.sh does not serve external-ui from /rom" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" usr/share/openclash/openclash_download_dashboard.sh 2>/dev/null | grep -F 'baked dashboards: read-only /rom' >/dev/null; then
		echo "verify-manifest: OpenClash download_dashboard.sh is not the read-only /rom variant" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" usr/lib/lua/luci/controller/openclash.lua 2>/dev/null | grep -F '/rom/usr/share/openclash/ui' >/dev/null; then
		echo "verify-manifest: OpenClash LuCI controller still references /usr/share/openclash/ui" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" www/luci-static/resources/openclash/js/guide.js 2>/dev/null | grep -F 'MetaCubeXD is the recommended one' >/dev/null; then
		echo "verify-manifest: OpenClash guide.js does not recommend MetaCubeXD" >&2
		fail=1
	fi
	if unsquashfs -cat "$ROOT_IMG" www/luci-static/resources/openclash/js/guide.js 2>/dev/null | grep -F 'Zashboard is the recommended one' >/dev/null; then
		echo "verify-manifest: OpenClash guide.js still recommends zashboard" >&2
		fail=1
	fi
	if unsquashfs -cat "$ROOT_IMG" www/luci-static/resources/openclash/js/status.js 2>/dev/null | grep -F '/ui/zashboard/' >/dev/null; then
		echo "verify-manifest: OpenClash status.js still has a zashboard Copy Address fallback" >&2
		fail=1
	fi
	if unsquashfs -cat "$ROOT_IMG" usr/lib/lua/luci/model/cbi/openclash/settings.lua 2>/dev/null | grep -F 'Update Zashboard Version' >/dev/null; then
		echo "verify-manifest: OpenClash settings.lua still offers the Zashboard update row" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/config/openclash 2>/dev/null | grep -F "option default_dashboard 'metacubexd'" >/dev/null; then
		echo "verify-manifest: /etc/config/openclash default_dashboard is not metacubexd" >&2
		fail=1
	fi
	if ! unsquashfs -cat "$ROOT_IMG" etc/uci-defaults/zzz-dashboard-defaults 2>/dev/null | grep -F "openclash.config.default_dashboard='metacubexd'" >/dev/null; then
		echo "verify-manifest: zzz-dashboard-defaults does not migrate OpenClash to metacubexd" >&2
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

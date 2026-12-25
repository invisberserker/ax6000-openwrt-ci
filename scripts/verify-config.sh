#!/usr/bin/env bash
# Verify the resolved .config before compiling.
# Usage: scripts/verify-config.sh [path/to/.config]
set -euo pipefail

CFG="${1:-.config}"
[ -f "$CFG" ] || { echo "verify-config: missing $CFG" >&2; exit 1; }

fail=0
require() {
	local sym="$1"
	if ! grep -qx "CONFIG_${sym}=y" "$CFG"; then
		echo "verify-config: missing CONFIG_${sym}=y" >&2
		fail=1
	fi
}
forbid() {
	local sym="$1"
	if grep -qE "^CONFIG_${sym}=[ym]$" "$CFG"; then
		echo "verify-config: forbidden CONFIG_${sym}=y/m" >&2
		fail=1
	fi
}

# Target / storage
require TARGET_mediatek_filogic_DEVICE_xiaomi_redmi-router-ax6000

# Package manager: APK only. The seed pins these, but keep the check here so a
# future LEDE default change or seed edit cannot silently bring opkg back.
require USE_APK
require PACKAGE_apk-openssl
forbid PACKAGE_apk-mbedtls
forbid PACKAGE_opkg

# LuCI / package manager / PPPoE
require PACKAGE_luci
require PACKAGE_luci-app-firewall
require PACKAGE_luci-app-package-manager
require PACKAGE_luci-proto-ppp

# LuCI is English-only: no language catalogs or translation packages.
# This is the PRECOMPILE gate: it runs before make download/compile, so a
# selected LUCI_LANG_* or luci-i18n-* package fails the run before any build.
if grep -qE '^CONFIG_LUCI_LANG_[A-Za-z0-9_]+=[ym]$' "$CFG"; then
	echo "verify-config: forbidden LuCI language catalog selected" >&2
	fail=1
fi
if grep -qE '^CONFIG_PACKAGE_luci-i18n-[^=]+=[ym]$' "$CFG"; then
	echo "verify-config: forbidden LuCI translation package selected" >&2
	fail=1
fi

# OpenClash + mihomo (binary is baked by the workflow)
require PACKAGE_luci-app-openclash
forbid PACKAGE_mihomo

# OpenWrt-momo + sing-box (binary is baked by the workflow)
require PACKAGE_momo
require PACKAGE_luci-app-momo
forbid PACKAGE_sing-box

# ssr-plus / Xray are excluded in this flavor
forbid PACKAGE_luci-app-ssr-plus
forbid PACKAGE_xray-core

# DNS / firewall / proxy kmods
require PACKAGE_dnsmasq-full
require PACKAGE_dnsmasq_full_nftset
require PACKAGE_dnsmasq_full_ipset
require PACKAGE_ipset
forbid PACKAGE_dnsmasq_full_tftp
forbid PACKAGE_dnsmasq
require PACKAGE_firewall4
require PACKAGE_nftables-json
require PACKAGE_kmod-tun
require PACKAGE_kmod-dummy
require PACKAGE_kmod-inet-diag
require PACKAGE_kmod-netlink-diag
require PACKAGE_kmod-nft-tproxy
require PACKAGE_kmod-nft-fullcone
require PACKAGE_kmod-nft-nat
require PACKAGE_kmod-nft-socket
# cgroupv2 socket matching used by momo hijack.ut for router_proxy loop prevention.
require KERNEL_CGROUPS
require KERNEL_CGROUP_BPF
# Software/hardware flow offload (fastpath toggled by the proxy switch).
require PACKAGE_kmod-nft-offload
require PACKAGE_kmod-nf-flow

# Hidden runtime glue: rpcd + ucode modules used by LuCI and momo's
# mixin/hijack/rpcd scripts.
require PACKAGE_rpcd
require PACKAGE_rpcd-mod-ucode
require PACKAGE_libubus-lua
require PACKAGE_luci-lib-jsonc
require PACKAGE_luci-lib-nixio
require PACKAGE_ucode-mod-fs
require PACKAGE_ucode-mod-ubus
require PACKAGE_ucode-mod-uci

# WiFi / device
require PACKAGE_wpad-basic-mbedtls
forbid PACKAGE_wpad-openssl
forbid PACKAGE_wpad-basic-wolfssl
require PACKAGE_kmod-mt7915e
require PACKAGE_kmod-mt7986-firmware
require PACKAGE_mt7986-wo-firmware
require PACKAGE_iw
require PACKAGE_wireless-regdb
require PACKAGE_kmod-leds-ws2812b
require PACKAGE_kmod-crypto-hw-safexcel
require PACKAGE_uboot-envtools
require PACKAGE_autocore-arm

# WAN / IPv6 / runtime
require PACKAGE_ppp
require PACKAGE_ppp-mod-pppoe
require PACKAGE_odhcp6c
require PACKAGE_odhcpd-ipv6only
require PACKAGE_luci-proto-ipv6
require PACKAGE_zram-swap
require PACKAGE_htpdate

# bash is explicitly selected in the seed (OpenClash no longer depends on +bash);
# it stays in the image for SSH/agent debugging and bash-specific commands.
require PACKAGE_bash

# UI extras deliberately kept
require PACKAGE_luci-app-upnp
require PACKAGE_luci-app-ddns
require PACKAGE_ddns-scripts
require PACKAGE_luci-app-arpbind
require PACKAGE_luci-app-wol
require PACKAGE_luci-app-nlbwmon
require PACKAGE_nlbwmon
require PACKAGE_luci-app-autoreboot
require PACKAGE_htop
require PACKAGE_kmod-sched-core
require PACKAGE_kmod-sched-bpf
require PACKAGE_kmod-tcp-bbr
require PACKAGE_kmod-sched
require PACKAGE_kmod-xdp-sockets-diag

# Deliberately removed
forbid PACKAGE_ddns-scripts_aliyun
forbid PACKAGE_ddns-scripts_dnspod
forbid PACKAGE_luci-app-vsftpd
forbid PACKAGE_vsftpd-alt
forbid PACKAGE_luci-app-vlmcsd
forbid PACKAGE_vlmcsd
forbid PACKAGE_luci-app-filetransfer
forbid PACKAGE_luci-app-accesscontrol
forbid PACKAGE_luci-app-turboacc
forbid PACKAGE_coremark
forbid PACKAGE_kmod-veth
forbid PACKAGE_luci-app-opkg

if [ "$fail" -ne 0 ]; then
	echo "verify-config: FAILED" >&2
	exit 1
fi

echo "verify-config: OK ($CFG)"

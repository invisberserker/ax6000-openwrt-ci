# Redmi AX6000 — lede firmware build

Self-built lede firmware for the **Xiaomi Redmi AX6000** (MediaTek MT7986A,
128 MB NAND, 512 MB RAM), built by GitHub Actions from
[coolsnowwolf/lede](https://github.com/coolsnowwolf/lede) master with the
default kernel (6.18), firewall4/nftables and the APK package manager
(`apk-openssl`).

The image is static: every package is baked into the read-only squashfs and
remote APK feeds are cleared on first boot. To change packages, rebuild — do
not install at runtime.

Two proxy stacks are baked in, but **neither starts until you pick one**:

- **OpenClash + mihomo** (latest stable mihomo core and latest-release MetaCubeXD dashboard, both resolved at build time; explicit upstream OpenClash feed, see [Proxy](#proxy))
- **luci-app-ssr-plus + Xray** (VLESS/REALITY etc.)

Also baked in: `dnsmasq-full` (nftset/ipset, required by both proxies),
`wpad-basic-mbedtls`, PPPoE, htpdate (no RTC), zram-swap, `bash` (root's login
shell, kept explicitly for SSH/agent debugging even though OpenClash no longer depends
on it), the upstream LuCI default themes (Design, with Bootstrap), and an English-only
LuCI UI. The Proxy Switch page and its helper are in `files/`.

## Design decisions

Short rationale for the non-obvious choices, so they are not regressed by
accident:

| Decision | Why |
|---|---|
| 5 GHz defaults to **HE160** (verified by the first-boot migration) | The radio is 160 MHz-capable; 160 MHz lets a 2x2 client saturate the 1 GbE ports. Stock lede always generates HE80 and LuCI only offers 160 on a fixed 1..100 channel. |
| 2.4 GHz defaults to **HE40 + `noscan`** | The generator hardcodes 20 MHz; the 4x4 radio can do 40 MHz. `noscan` forces it (hostapd otherwise drops to 20 MHz). |
| Width migration runs **after network/wifi is up**, then verifies the live AP width | At uci-defaults time the radio and regdb are not up, so `iw phy` shows no usable 5 GHz channel. Applying early silently leaves 80 MHz. The service reverts and retries once on failure, so 5 GHz can never be lost. |
| **Flow offload + PPE hardware offload + WED on by default; fastpath owned by Proxy Switch** | The fastpath bypasses netfilter, so it runs only while no proxy is active. Proxy Switch disables it (restarting the firewall, which flushes flows) before starting a proxy and re-enables it for Off. WED stays attached but only forwards offloaded flows, so it idles while the fastpath is off. |
| **BBR + fq** enabled | Improves TCP that the router terminates itself (proxy upstream legs, downloads, DNS/TCP). Forwarded NAT traffic and Wi-Fi airtime are unaffected. |
| `firewall.@defaults[0].tcpcca='bbr'` | lede's firewall4 patch re-applies `tcpcca` on every firewall start and ships `cubic`, which would silently override BBR at boot. |
| APK pinned explicitly (`CONFIG_USE_APK=y`, `apk-openssl`) | LEDE switched its default to APK in December 2026; pinning keeps the build on APK and opkg out even if the upstream default changes again. |
| Remote APK feeds disabled | Runtime packages can mismatch this kernel/ABI; the image is treated as immutable. Rebuild instead. |
| **Cores and dashboard resolved at build time, baked read-only** | Each build resolves the latest stable mihomo release, checks the arm64 asset size/digest/ELF and records version/hashes in `mihomo.pin` and `sources.lock`; it also resolves the latest MetaCubeXD release, checks its identity/`appVersion` and records `metacubexd.pin`. Both are served read-only from `/rom`; Update Dashboard cannot write there, and zashboard is archived and no longer baked. |
| **OpenClash from the explicit upstream feed** | OpenClash is built from `vernesong/OpenClash` `master` instead of the coolsnowwolf/luci vendored copy. `scripts/prepare-feeds.sh` strips the luci duplicate after `feeds update -a`; `scripts/patch-openclash-defaults.sh` keeps `china_ip_route '1'`, and the patches/verifiers enforce the OpenClash init guard and dashboard/contracts wiring. |
| **`bash` explicitly baked (root login shell)** | OpenClash upstream dropped its `+bash` dependency when its scripts moved to `/bin/sh`, which would silently remove bash from the image. `CONFIG_PACKAGE_bash=y` keeps bash for SSH/agent debugging and bash-specific commands, and root's login shell is `/bin/bash` (fresh images via base-files `passwd`; `99-router-defaults` normalizes the old `/bin/ash` entry on keep-settings upgrades). `/bin/sh` and `/bin/ash` stay busybox ash, so init/sysupgrade/post-install scripts using shebangs are unaffected; `verify-config.sh`/`verify-manifest.sh` enforce the package, login shell and `/etc/shells`. |
| **Upstream drift fails CI before compile** | Feeds track branches. `prepare-feeds.sh` and `patch-*` scripts fail on missing anchors/defaults; the bake scripts fail on unstable tags, asset/digest mismatches or unsafe/bad binaries; `verify-precompile.sh` checks the OpenClash dashboard/init/keep/core-pin contracts before `make download`; `verify-manifest.sh` checks the built squashfs. A changed upstream assumption is a red run, not a broken flash. |
| LuCI theme follows upstream defaults (Design, with Bootstrap) | Theme is not a functional or size requirement (the Design + config set is ~75 KiB smaller packaged than Argon, ~40 KiB larger installed). Upstream actively maintains Design and Argon is stale, and opting out of Design kept breaking when new Design defaults were added upstream. |
| LuCI kept English-only (no `luci-i18n-*` catalogs) | No translation requirement; `default-settings` otherwise selects `LUCI_LANG_zh_Hans` and auto-pulls zh-cn packs for every selected app (the theme switch added `luci-i18n-design-config-zh-cn` that way). `patch-default-settings.sh` drops the language deps, first boot pins `lang=en` and clears stale language entries, and the verifiers reject language catalogs and translation packages. |
| Proxy mode resets to **Off** on every new rootfs | Prevents a stale proxy from starting behind a firewall/DNS state that no longer matches. Re-select after an upgrade. |
| “Keep settings” preserves `/etc/config/`, not the baked OpenClash data | The multi-ten-MiB core and geodata come from the new image; backing them up bloats the overlay and can fail the restore. |

Opinionated defaults (hostname, SSID, timezone, LAN subnet, initial root
password) are seeded by `scripts/patch-default-settings.sh`. They are a matter
of taste and are intentionally not documented here — change that script if you
want your own values.

## Hardware notes

- MT7986A, 4x4 2.4 GHz + 4x4 5 GHz (open-source **mt76** driver), 128 MB NAND,
  512 MB RAM.
- The router has four **1 GbE** ports; the 2.5 Gb/s link is internal
  (CPU↔switch) and cannot be reached from a port.
- Mainline `mtk_eth_soc`/`mt76` support the MT7986 PPE (hardware flow offload)
  and WED, so the routed fastpath can be fully offloaded without a vendor SDK.
- Measured with an HE160 2x2 Wi-Fi 6 client: 2401.9 Mbit/s link rate and
  **~940 Mbit/s / ~113 MiB/s** to a wired 1 GbE peer — i.e. the port ceiling,
  not the Wi-Fi limit. 160 MHz is the fast and stable setting on this
  image/driver pair; 80 MHz works too and is the documented fallback.

## Build

Actions → **Build lede for Redmi AX6000 (Classic: OpenClash + SSR-Plus)** → **Run
workflow**.

- The only input is `lede_ref` (default `master`); pin a full commit SHA for a
  rollback build. Feeds still come from current heads.
- This is the Classic OpenClash + SSR-Plus flavor, maintained alongside the default
  Momo build on master. Use `.github/workflows/openwrt-build-classic.yml`; it
  publishes `classic-build-*` releases so builds cannot collide with the default
  `momo-build-*` releases. The file is kept on master (identical to `classic-flavor`)
  so the Actions tab exposes **Run workflow**; choose `classic-flavor` under “Use
  workflow from”. Its guard rejects `master` and other trees before any build step.
- The workflow verifies the host toolchain non-interactively, applies the
  patches in `scripts/` (lede host-tools ordering race, first-boot defaults and
  English-only LuCI, OpenClash core-chown/defaults and dashboard/read-only
  guards), resolves and bakes the latest stable mihomo core and latest
  MetaCubeXD dashboard, runs
  `scripts/verify-precompile.sh` before `make download`, records the exact
  lede/feed/repo commits and resolved mihomo/MetaCubeXD versions, hashes and
  URLs in `sources.lock`, and fails on
  a missing/forbidden package, pre-compile contract drift, over-size image/UBI
  headroom, missing or misowned core/dashboard, feed-clear/keep guard drift,
  English-only regression, or mismatched sysupgrade `BOARD`.
- A successful run creates a GitHub Release with the sysupgrade image,
  manifest, `SHA256SUMS`, `sources.lock`, `diffconfig.txt` and the build log.
- On failure, the `ax6000-classic-build-logs-<run>-<attempt>` artifact carries
  available logs; early failures before `build.log` exists still upload
  `logs/diagnostics.txt` with repo/lede/feed revisions, copies of the upstream
  OpenClash init/Makefile/scripts, resolved pin files, and any patch/bake-step
  logs captured before the failure.
- Release tags and titles use the build date:
  `classic-build-<date>-<run>-<attempt>` / `AX6000 Classic firmware <date> <run>`;
  the sysupgrade image is stamped the same way,
  `...-sysupgrade-<date>.bin`. The workflow records the date once before
  compiling, so tag, title, image name and `SHA256SUMS` always agree.
- Artifacts are named `ax6000-classic-firmware-<run>-<attempt>`.

### Cores at build time

There is no core pin to maintain by hand. Each build resolves the latest stable
[mihomo](https://github.com/MetaCubeX/mihomo) GitHub release, downloads the arm64 asset,
verifies its size/digest when GitHub provides them, checks that it is an arm64 ELF, and
bakes it uncompressed at `files/etc/openclash/core/clash_meta`. `mihomo.pin` records the
resolved tag, archive SHA256, uncompressed binary SHA256 and URL in `sources.lock`, and the
release notes show the resolved version. Drafts, prereleases and non-`X.Y.Z` tags are
rejected. To replay a previous build, pass the recorded tag (`MIHOMO_VERSION=<tag>
scripts/bake-mihomo-core.sh openwrt`); the workflow itself always takes the latest stable
release.

### OpenClash dashboard at build time

There is no dashboard pin to maintain by hand. Each run resolves the latest
[MetaCubeXD](https://github.com/MetaCubeX/metacubexd) GitHub release, downloads
`compressed-dist.tgz`, checks its identity/`appVersion`, computes its SHA256 and bakes it
into `files/usr/share/openclash/ui/metacubexd`; `metacubexd.pin` records
`version`/`sha256`/`url` in `sources.lock` and the release notes.

`patch-openclash-dashboard.sh` removes the feed's bundled snapshot tree
(metacubexd/zashboard), points mihomo's `external-ui` at `/rom/usr/share/openclash/ui`,
adds `/rom/usr/share/openclash` to `SAFE_PATHS`, makes the update/delete/restore paths
read-only (the update script exits before downloading), drops the “Update Zashboard
Version” row, and changes the guide tip and Copy Address fallback to MetaCubeXD.
zashboard is not baked. `verify-precompile.sh` checks the OpenClash dashboard option
contract, init guard, pin and baked UI; `verify-manifest.sh` checks the squashfs.
To replay a specific build: `METACUBEXD_VERSION=<tag> scripts/bake-openclash-dashboard.sh openwrt`.

`sources.lock` is a rollback record, not a forward-compatibility promise: a
later feed snapshot is still a fresh build.

## Flash and recovery

LuCI → System → Backup / Flash Firmware → upload the sysupgrade image.

- **Uncheck “Keep settings”** for the first flash or when changing firmware
  lineage; check it for a same-profile rebuild or a Momo ↔ Classic switch (see
  [Switching between Momo and Classic flavors](#switching-between-momo-and-classic-flavors)).
- Optionally validate first: `sysupgrade -T <image>`; if it rejects the image,
  do not flash it.
- “Keep settings” preserves the whole `/etc/config/` (network, wireless, DHCP,
  firewall, proxy nodes), `/etc/ssrplus/`, `/etc/crontabs/`, the root password
  and SSH host keys, plus the OpenClash `config/`/`custom/`/`overwrite/` data.
  It intentionally resets the proxy mode to Off and re-applies the image
  defaults for flow offloading/packet steering. A Momo image's leftovers are
  pruned on the first boot; see
  [Switching between Momo and Classic flavors](#switching-between-momo-and-classic-flavors).
- Recovery: power off, hold Reset, power on for ~15 s, open
  `http://192.168.31.1` and flash a known-good factory/sysupgrade image. The
  bootloader is never touched by this project.

Partition layout matters (one UBI with `kernel`/`rootfs`/`rootfs_data` vs the
U-Boot “stock” layout). Check before flashing:

```sh
ubus call system board          # board_name must be xiaomi,redmi-router-ax6000
ubinfo -a                       # expect kernel, rootfs, rootfs_data
```

If the layout differs, switch it in U-Boot and flash from the recovery page —
never by sysupgrade from the running system.

## First boot

- The image patches lede's generators, so a clean flash (and a factory reset)
  comes up with the seeded defaults from `scripts/patch-default-settings.sh`.
  The Wi-Fi is open and the root password is a well-known default: set a WPA
  key and a new password immediately.
- No proxy is running: OpenClash ships disabled and ssr-plus is disabled at the
  rc.d level (its `boot()` ignores the enable flag). Select exactly one via
  **Services → Proxy Switch**. With the proxy Off, the flow-offload fastpath
  and WED are active; selecting a proxy disables the fastpath.
- The overlay is copy-on-write: a clean first boot writes generated configs,
  host keys and first-run package data, so expect roughly **1–3 MiB used**, not
  zero. Overlay usage and the OpenClash keep-list edge case are covered in
  [Sysupgrade and overlay](#sysupgrade-and-overlay).

## Wi-Fi, width and throughput

### Measured result

With **HE160** and a 2x2 Wi-Fi 6 client: 2401.9 Mbit/s link rate and
**~940 Mbit/s (~113 MiB/s)** to a wired peer, saturating the 1 GbE port.
HE80 tops out lower (the exact number depends on the client); it is the
fallback, not the default.

### Why stock lede starts at 80 MHz

- `mac80211_get_band_width()` hardcodes 80 for every VHT/HE radio, so a clean
  flash generates `channel 36`, `htmode HE80`.
- LuCI only offers 160 MHz when the channel is fixed to 1..100; a width list of
  `[20, 40, 80]` means the channel is `auto` or > 100, not that the radio
  lacks 160 MHz support.
- A wide channel must form a valid block: channels 1–100 can carry a 160 MHz
  block (36–64 is non-DFS under lede's patched US/CN regdb). 149–161 can do
  80 MHz, and **165 is 20 MHz only** — netifd computes an invalid centre for
  it and hostapd fails with “Could not set channel for kernel driver”.
- `channel auto` is also unsafe: ACS does not consider width and may pick a
  DFS channel (60 s CAC).

### How the image fixes it

The migration is split in two, because uci-defaults run too early:

1. `files/etc/uci-defaults/99-wifi-width` only seeds a marker:
   `/etc/wifi-width-seed` for a clean flash/factory reset, or
   `/etc/wifi-width-repair` for a carried-over config with `auto`/165 or a
   width below 80 MHz. A deliberate 80 MHz channel (e.g. 149) is left alone.
2. `/etc/init.d/wifi-width-apply` (START=21, after network) runs
   `wifi-width-fix --apply`, reloads the radios and **verifies the live AP
   width** with `iw dev <if> info`. If 160 MHz did not come up it restores the
   previous config and reloads; after a second failure it gives up and keeps
   the old width. Logs: `logread | grep wifi-width`,
   `/tmp/wifi-width-apply.log`.

The tool (`/usr/sbin/wifi-width-fix`) never lowers a working setting. On 5 GHz
it raises the width to `HE160`/`VHT160` when the current channel can carry a
160 MHz block, repairs `auto`/165/disabled channels by pinning the first
driver-reported usable channel, and falls back to `HE80` on channels that
cannot do 160. It also sets `acs_exclude_dfs 1`. On 2.4 GHz it raises 20 MHz to
`HE40` and adds `noscan 1`.

```sh
wifi-width-fix            # dry run: print what would change
wifi-width-fix --apply    # apply, backup in /tmp/wireless.pre-wifi-width-fix
```

In LuCI: Network → Wireless → 5 GHz → Edit → Country, fixed **Channel 36**
(or any 1..100) and **Width 160 MHz**, then Save & Apply from a wired client
(a Wi-Fi apply can roll back after 90 s).

### 80 MHz fallback

If a client or region misbehaves at 160 MHz, pin 80 MHz and keep everything
else:

```sh
uci set wireless.radio1.channel='36'      # or 149/153/157/161
uci set wireless.radio1.htmode='HE80'     # VHT80 only without 802.11ax
uci set wireless.radio1.acs_exclude_dfs='1'
uci commit wireless && wifi reload
```

`HE160` vs `VHT160`: HE is Wi-Fi 6, VHT is Wi-Fi 5. The PHY rate on a 160 MHz
channel can be the same, but HE adds OFDMA/MU-MIMO/BSS colouring and keeps
Wi-Fi 5 clients working. `VHT160` is only a diagnostic fallback here.

### 2.4 GHz

`HE40` + `noscan 1` forces 40 MHz; without `noscan`, hostapd drops to 20 MHz
when it sees a neighbouring 40 MHz BSS. For a crowded neighbourhood set
`htmode HE20` and remove `noscan`, or keep 40 MHz opportunistic by removing
only `noscan`.

### Offload and WED

`flow_offloading` and `flow_offloading_hw` are enabled by default. The second
uses the MT7986 PPE in hardware (mainline has `offload_version 2` and
`mtk_ppe_offload`; `firewall4` pulls `kmod-nft-offload`/`kmod-nf-flow`).

Both bypass netfilter, so **Proxy Switch owns them**: before starting
OpenClash or Xray it disables both and restarts the firewall (which flushes
existing flows); on Off it enables them again. `/etc/init.d/offload-mode`
(START=18, before firewall) applies the same rule at boot, so a reboot cannot
leave the fastpath on while a proxy is configured. Manual toggles in the app
pages or LuCI firewall are allowed — run the proxy switch again (or reboot) to
reconcile.

WED (Wireless Ethernet Dispatch) is attached permanently via
`/etc/modules.conf` (`options mt7915e wed_enable=Y`). It is not a separate
netfilter bypass: it only forwards flows that were explicitly offloaded, so it
stays out of the way whenever the fastpath flags are off.

`bridger` is not installed: it is only needed to offload **bridged L2**
wireless↔wired traffic; routed WAN traffic already uses PPE+WED through the
nft flowtable. Bridged traffic stays in software (fine at 1 GbE). Add
`CONFIG_PACKAGE_bridger=y` and stop it while proxying if you ever want that too.

Offloaded flows do not pass netfilter, so `nlbwmon` and firewall counters
undercount while the fastpath is on. Check the state with:

```sh
nft list ruleset | grep -A4 flowtable    # flowtable present only when proxy is Off
dmesg | grep -iE 'ppe|wed'
```

## TCP congestion control

BBR is enabled for the router's own TCP stack (`CONFIG_PACKAGE_kmod-tcp-bbr`
installs `net.ipv4.tcp_congestion_control=bbr`) and `fq` is the default qdisc
(`CONFIG_PACKAGE_kmod-sched` + `files/etc/sysctl.d/13-tcp-fq.conf`). It only
affects connections the router terminates (proxy upstream legs, downloads,
DNS-over-TCP); forwarded NAT traffic and Wi-Fi airtime are unchanged.
`99-router-defaults` also sets `firewall.@defaults[0].tcpcca='bbr'` because
lede's firewall4 patch would otherwise reset it to cubic on every boot. Check:

```sh
sysctl net.ipv4.tcp_congestion_control   # bbr
sysctl net.core.default_qdisc            # fq
```

To go back to CUBIC: set `tcpcca` to `cubic` in Network → Firewall → General
(or remove the kpackage from `configs/ax6000.seed`) and rebuild.

## Proxy

Both stacks are installed; **one at a time** via **Services → Proxy Switch**
(Off / OpenClash / Xray). The switch helper stops both cores, waits, recreates
the dnsmasq/firewall state and starts the selected one; it runs detached from
LuCI and the page shows live state. Do not use the per-app Enable toggles as
the master control. The switch also owns the flow-offload fastpath: manual
toggles are fine, but run the switch again afterwards to reconcile.

Both proxy LuCI pages are English-source and render in English on this
English-only image. A few hardcoded Chinese strings remain inside the upstream
packages (OpenClash example placeholders/YAML template comments, ssr-plus
subscription, backup and update log messages).

- **OpenClash / mihomo:** the core is baked read-only at
  `/etc/openclash/core/clash_meta` together with geodata and default providers.
  `small_flash_memory` must stay `0` (`99-router-defaults`), otherwise the init
  script moves the core/geodata to `/tmp` on every start and it disappears
  after a reboot. Do not use the in-app core upload/update buttons — the
  overlay cannot hold an extracted core; rebuild to update (the build resolves
  the latest stable mihomo release). Its dashboard is the latest **MetaCubeXD**
  release resolved at build time, baked
  read-only at `/usr/share/openclash/ui/metacubexd`; zashboard is **not** baked.
  `scripts/patch-openclash-dashboard.sh` removes the feed's bundled UI tree,
  points `external-ui` at `/rom/usr/share/openclash/ui`, adds
  `/rom/usr/share/openclash` to `SAFE_PATHS`, makes update/delete/restore paths
  read-only, drops the “Update Zashboard Version” row and changes the onboarding
  tip and Copy Address fallback to MetaCubeXD. Rebuild to update.
- **ssr-plus / Xray:** VLESS/REALITY is configured in the ssr-plus pages; only
  the `xray-core` binary is installed (no other engines). Two easy mistakes:
  select the node as **Global Server**, and keep its type `v2ray` (the importer
  writes `type 'v2ray'` + `v2ray_protocol`). Otherwise the panel stays at
  `NOT RUNNING` with no obvious error. If the generated config is empty,
  `rpcd`/`ubus` is the usual cause.

## Sysupgrade and overlay

With **Keep settings**:

- Preserved: all of `/etc/config/` (base-files directory conffile), so network,
  wireless, DHCP, firewall and proxy nodes survive; `/etc/ssrplus/` (its
  directory conffile becomes `/lib/upgrade/keep.d/luci-app-ssr-plus`, so the
  default and user-edited lists and `ssrplus-persist/` survive);
  `/etc/crontabs/` (cron jobs); `/etc/shadow`, `/etc/passwd`, `/etc/group`,
  `/etc/dropbear/` (root password/SSH keys), `/etc/profile.d/` and
  `/etc/sysupgrade.conf` (the old image's copy is restored over the new one);
  `files/etc/sysupgrade.conf` adds the OpenClash `config/` (subscriptions),
  `custom/` and `overwrite/` data.
- Not preserved (recreated by the new image): the baked core/geodata, dashboard
  files, `/etc/uci-defaults/`, and runtime state under `/tmp`, `/var/etc` and
  `/usr/share/nftables.d/`; runtime `.apk` installs also come from the new
  rootfs.
- On a keep-settings upgrade `zzz-dashboard-defaults` resets a preserved
  `openclash.config.default_dashboard=zashboard` (or an empty/unknown value) to
  the baked `metacubexd`, so the panel does not point at a missing UI.
- The APK/opkg change does not alter this: the package database lives in the
  rootfs and is replaced, while only the keep lists (configs, keys, cron,
  flavor data and the listed OpenClash data) survive.
- The proxy mode is reset to Off by design.
- Root's login shell is `/bin/bash`; `/bin/sh`/`/bin/ash` remain busybox ash, so init,
  sysupgrade and package post-install scripts (which run via their shebangs) are
  unaffected. Fresh images ship the bash root entry in base-files `/etc/passwd`;
  `99-router-defaults` rewrites the old `/bin/ash` root entry from a preserved
  `/etc/passwd` and ensures `/bin/bash` is in `/etc/shells`, leaving a deliberately
  changed shell alone.

### Switching between Momo and Classic flavors

The `classic-flavor` (`luci-app-ssr-plus`/Xray) and master (Momo) images share the LEDE
base, OpenClash and the same UCI layout, so one can be flashed over the other with
**Keep settings**. No manual cleanup is needed: the new image's
`/etc/uci-defaults/zzz-flavor-cleanup` removes the other flavor's leftovers on first boot,
after all package uci-defaults have run.

**What survives a switch (both directions):**

- `/etc/config/` in full (base-files keeps the directory), including network, wireless,
  DHCP, firewall, LuCI, `proxy_switch`, `openclash`, `htpdate` and OpenClash's generated
  sections. `/etc/sysupgrade.conf` is itself a base-files conffile, so the old image's copy
  is restored; `zzz-flavor-cleanup` strips the other flavor's entries and ensures this
  flavor's paths.
- `/etc/shadow`, `/etc/passwd`, `/etc/group`, `/etc/dropbear/` (SSH keys),
  `/etc/crontabs/` (cron jobs), `/etc/ssrplus/` (lists and `ssrplus-persist/`, kept by
  `/lib/upgrade/keep.d/luci-app-ssr-plus`) and
  `/etc/openclash/{config,custom,overwrite}/` (subscriptions, custom rules, overwrite
  files). OpenClash data is shared and stays intact in both directions; downloaded
  providers, history and cache are not in the keep list and are recreated/re-downloaded
  by OpenClash.
- The proxy mode is reset to **Off** and both proxy init scripts are disabled
  (`99-proxy-defaults`); re-select after boot as usual.

**What `zzz-flavor-cleanup` prunes:**

| Image | Removed on first boot (left over from the other flavor) |
|---|---|
| classic-flavor | `/etc/momo/` (profiles/subscriptions/run), `/etc/config/momo`, `firewall.momo`, `#momo` lines in `/etc/crontabs/root`, and defensively `/etc/config/sing-box`, `/etc/sing-box` and `99-momo` |
| master (Momo) | `/etc/ssrplus/` (lists and `ssrplus-persist/`), `/etc/config/shadowsocksr{,_redirect,-opkg}`, `firewall.shadowsocksr`, stale `ucitrack` `shadowsocksr` entries, ssr-plus `dhcp` markers (`_ssrp_filter_aaaa`, legacy `_unused_ssrp_changed`/`_orig_*`), ssr-plus lines in `/etc/crontabs/root` (`ssrplus.log`), and defensively `99-ssrplus-pppoe` and `/usr/share/nftables.d/ruleset-post/99-shadowsocksr.nft` |

Momo's `profiles/`+`subscriptions/` are kept by `/lib/upgrade/keep.d/momo` (mirrored in
`files/etc/sysupgrade.conf`); `/etc/ssrplus/` is kept by
`/lib/upgrade/keep.d/luci-app-ssr-plus`; `/etc/crontabs/` by busybox's
`/lib/upgrade/keep.d/busybox`. Those keep lists are why the other flavor's data is in the
backup at all; the new image prunes it after restore.

**Switching back starts the other flavor fresh.** Cleanup deletes the other flavor's
config/data rather than hiding it: classic → master → classic gives fresh SSR-Plus
defaults and an empty `/etc/ssrplus/`; master → classic → master gives a fresh `momo`
config with no profiles/subscriptions. Save SSR-Plus nodes (`/etc/config/shadowsocksr`
and `/etc/ssrplus/` lists) or Momo profiles/subscriptions first if you want to restore
them. Shared OpenClash data, network/Wi-Fi/DHCP/firewall/LuCI config and SSH keys are
unaffected.

**Before flashing:** prefer setting **Services → Proxy Switch → Off** first. If OpenClash
was active during sysupgrade, `99-proxy-defaults` restores the dnsmasq redirect settings
OpenClash saved in `/etc/config/openclash` (`redirect_dns=1` and `dnsmasq_*`) before
disabling OpenClash, so DNS does not point at a stopped port; switching it Off first is
still cleanest because OpenClash's own stop routine also clears runtime firewall/DNS
state. SSR-Plus's dnsmasq markers are reverted by the Momo cleanup.

Overlay notes:

- Baseline after a clean boot is ~1–3 MiB (generated configs, host keys,
  first-run package data).
- OpenClash's own writable data (subscriptions, downloaded rule/proxy
  providers, fake-IP history, cache) lives under `/etc/openclash/` by design
  and does count toward the overlay. After the first proxy start this is
  typically a few MiB.
- The MetaCubeXD dashboard is baked in the squashfs and served read-only from
  `/rom`; Update Dashboard fails read-only and adds nothing to the overlay.
- OpenClash's init runs an unguarded `chown root:root` on the managed core path
  (`$CLASH` in raw upstream, `$meta_core_path` in the newer coolsnowwolf/luci
  vendor copy). On squashfs that makes overlayfs copy the whole baked core into
  the overlay on the first start (UBIFS compresses it to a large fraction of the
  volume).
  `scripts/patch-openclash-init.sh` replaces the chown with a no-op at build
  time (the core is root-owned in the squashfs), so the core stays in `/rom`;
  an image without the patch fills the overlay on the first proxy start.
- OpenClash's first-boot script writes `/lib/upgrade/keep.d/luci-app-openclash`
  with the **whole** `/etc/openclash/` directory. On an older image a
  keep-settings upgrade would therefore back up and restore the baked core +
  geodata: a large archive whose extracted tree fills most of the ~48 MiB
  overlay (UBIFS compresses it, but it still wastes the volume and can fail if
  compression goes badly).
  `files/etc/uci-defaults/zzz-openclash-keep` overrides that file with only
  `config/`, `custom/` and `overwrite/`, and `99-router-defaults` removes a
  stray `/sysupgrade.tgz` (the keep-settings archive) if an interrupted boot
  left one behind.

Inspect the overlay:

```sh
df -h /overlay
du -xhd1 /overlay/upper 2>/dev/null | sort -n | tail
```

## Maintenance

- **Update firmware:** run the workflow again. It follows lede master and feed
  heads, resolves the latest stable mihomo core and MetaCubeXD dashboard and
  creates a release if the build passes.
- **If master is broken:** find the last green lede commit and rerun with
  `lede_ref=<commit>`. Feeds stay current; if they also drift, use the feed
  revisions from the last good release's `sources.lock`.
- **Core/dashboard versions:** need no manual bump. Each build resolves the
  latest stable mihomo release and latest MetaCubeXD release, records them in
  `mihomo.pin`/`metacubexd.pin` and `sources.lock`, and shows them in the release
  notes; the core is read-only in `/rom`. To replay a previous build, pass the
  recorded version to the bake scripts (see
  [Cores at build time](#cores-at-build-time) and
  [OpenClash dashboard at build time](#openclash-dashboard-at-build-time)); the
  workflow itself always takes the latest releases.
- **Upstream OpenClash contracts:** OpenClash comes from the explicit upstream
  `openclash` feed (`vernesong/OpenClash` `master`); `scripts/prepare-feeds.sh`
  strips the luci feed duplicate, and `patch-openclash-*.sh` plus the guard
  helpers enforce the dashboard, init/core chown and `china_ip_route` contracts.
  The OpenClash package version is resolved at build time and recorded in
  `sources.lock`/logs rather than pinned; there is no version-equality gate.
  When upstream switches defaults or the guard shape, a patch or verifier fails
  and asks for review; update the patch/verifier, do not bypass it.
- **Bump Xray:** it comes from the helloworld `dev` feed; pin a feed revision
  in `configs/feeds.conf` if needed.
- **Change packages or kernel options:** edit `configs/ax6000.seed`; the
  verifiers fail on missing/forbidden symbols.
- **Known-good rollback:** keep the last release image and its `sources.lock`.
- **Host-tools race:** lede's `tools/Makefile` doesn't declare that the
  CMake-based `dwarves` host tool depends on `cmake`, so a clean parallel build
  can intermittently fail with `CMake Error: Could not find CMAKE_ROOT`. The
  workflow runs `scripts/patch-lede-tools.sh` to add the missing dependency;
  it is idempotent and skips if upstream fixes it. This is an upstream bug, not
  an image-config problem.

## Troubleshooting

- **Proxy says `NOT RUNNING`:** check the app's own log; for ssr-plus make sure
  the node is the Global Server and its type is `v2ray`; if its generated
  config is 0 bytes, restart `rpcd`.
- **5 GHz stays at 80/20 MHz:** `logread | grep wifi-width`; check
  `iw reg get` and `iw phy`; the channel must be a fixed 1..100 for 160 MHz.
- **A Wi-Fi width change rolls back:** apply from a wired client; LuCI's
  checked apply has a 90 s rollback window.
- **BBR not active:** `sysctl net.ipv4.tcp_congestion_control`; the firewall
  `tcpcca` option must be `bbr` too.
- **Fastpath state looks wrong:** `nft list ruleset | grep -A4 flowtable`
  (should be present only with the proxy Off) and `dmesg | grep -iE 'ppe|wed'`;
  re-run Proxy Switch to reconcile.
- **Overlay jumped by tens of MiB after the first proxy start:** unpatched
  OpenClash copied the baked core into the overlay (see above). Current builds
  replace that chown with a no-op. On an old flash: switch the proxy Off,
  apply the fix from `scripts/patch-openclash-init.sh` to
  `/etc/init.d/openclash`, remove
  `/overlay/upper/etc/openclash/core/clash_meta` and reboot (or do a
  keep-settings sysupgrade).
- **Update Dashboard errors / does nothing:** intentional — the dashboard is
  baked read-only in `/rom` and OpenClash's update script exits read-only. Rebuild
  to update. If the overlay grows by several MiB under
  `/overlay/upper/usr/share/openclash/ui` or OpenClash shows a blank panel after a
  keep-settings upgrade, an old image or a bypassed patch let a dashboard copy up
  or kept `default_dashboard=zashboard`; check
  `uci -q get openclash.config.default_dashboard` and
  `ls /rom/usr/share/openclash/ui` (migrated by `zzz-dashboard-defaults`).
- **Build fails:** read `build.log`; the parsers and patch scripts print the
  file/line they expected. `sysupgrade -T` rejection means a profile mismatch.

## Local build

The GitHub workflow is the authoritative recipe. A rough manual build uses the
same repo files: clone lede, run `scripts/patch-default-settings.sh` and
`scripts/patch-lede-tools.sh`, copy `files/` to `openwrt/files/`, update
feeds, run `scripts/prepare-feeds.sh`, apply `scripts/patch-openclash-init.sh`,
`scripts/patch-openclash-dashboard.sh` and `scripts/patch-openclash-defaults.sh`,
bake the latest stable mihomo core and latest MetaCubeXD dashboard the same way
the workflow does (`scripts/bake-mihomo-core.sh openwrt`,
`scripts/bake-openclash-dashboard.sh openwrt`), run
`scripts/verify-precompile.sh .` and `scripts/verify-config.sh .config` before
`make download`, then `make -j$(nproc)` and
`scripts/verify-manifest.sh bin/targets/mediatek/filogic`. Host packages are
listed in the workflow's “Install build dependencies” step. On a small VM use
fewer jobs to avoid OOM during Go/Ruby builds.

## Sources

coolsnowwolf/lede, coolsnowwolf/luci, coolsnowwolf/packages,
fw876/helloworld, vernesong/OpenClash (explicit `openclash` feed),
MetaCubeX/mihomo, MetaCubeX/metacubexd, openwrt/mt76.

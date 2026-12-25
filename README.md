# Redmi AX6000 — lede firmware build

Self-built [coolsnowwolf/lede](https://github.com/coolsnowwolf/lede) firmware for the
**Xiaomi Redmi AX6000** (MediaTek MT7986A, 128 MB NAND, 512 MB RAM): default kernel
(6.18), firewall4/nftables and the APK package manager (`apk-openssl`). Every package
is baked into the read-only squashfs and remote APK feeds are cleared on first boot;
for permanent changes edit `configs/ax6000.seed` and rebuild.

Two proxy stacks are baked in, but neither starts until you pick one via
**Services → Proxy Switch**:

- **OpenClash + mihomo** — latest stable mihomo core and latest-release MetaCubeXD dashboard (both resolved at build time; explicit upstream OpenClash feed).
- **OpenWrt-momo + sing-box** — latest stable static musl core and latest-release Yacd-meta dashboard (both resolved/built at build time).

Also baked: `dnsmasq-full` (nftset/ipset), `wpad-basic-mbedtls`, PPPoE, htpdate, zram-swap,
`bash` (root's login shell, kept explicitly for SSH/agent debugging even though OpenClash
no longer depends on it), upstream LuCI default themes (Design + Bootstrap), an
English-only LuCI UI, and the Proxy Switch page/helper in `files/`.

## Design decisions

| Decision | Why |
|---|---|
| 5 GHz defaults to **HE160**, verified at first boot | Radio is 160 MHz-capable and a 2x2 client then saturates the 1 GbE ports. Stock lede hardcodes HE80 and LuCI only offers 160 on a fixed channel 1..100. |
| 2.4 GHz defaults to **HE40 + `noscan`** | The 4x4 radio supports 40 MHz; the generator hardcodes 20 MHz and hostapd otherwise drops to 20 when it sees a neighbouring 40 MHz BSS. |
| Width migration runs **after Wi-Fi is up**, then verifies the live AP width | uci-defaults run too early (`iw phy` has no usable 5 GHz channel). The service reverts/retries once on failure, so 5 GHz cannot be lost. |
| **Flow offload + PPE + WED on by default; fastpath owned by Proxy Switch** | Offload bypasses netfilter, so it runs only while no proxy is active. Proxy Switch disables it (restarting the firewall) before starting a proxy and re-enables it for Off. WED only forwards offloaded flows, so it idles while the fastpath is off. |
| **BBR + fq**, and firewall `tcpcca='bbr'` | Speeds up TCP the router terminates (proxy upstream legs, downloads, DNS/TCP); forwarded NAT and Wi-Fi airtime are unaffected. lede's firewall4 patch otherwise resets `tcpcca` to cubic on every start. |
| **APK pinned explicitly** (`CONFIG_USE_APK=y`, `apk-openssl`) | LEDE switched its default to APK in December 2026; pinning keeps the build on APK and opkg out if upstream flips again. |
| **Remote APK feeds cleared; local `.apk` still allowed** | `99-zz-immutable-apk` truncates `distfeeds.list` so `apk upgrade` cannot pull packages for another snapshot/kernel ABI. Local `apk add --no-network /tmp/pkg.apk` still works (policy, not a lock). |
| **Cores, geodata and dashboards baked read-only** | The multi-ten-MiB `clash_meta` and `sing-box` cores, bundled geodata and baked dashboards would fill most of the 36.6 MiB overlay if downloaded/copied up. Served from `/rom`; core/dashboard updates and Update Dashboard cannot write there. |
| **Cores and dashboards resolved at build time, not pinned by hand** | Each build resolves the latest stable mihomo/sing-box releases and the latest MetaCubeXD release; Momo also resolves the latest Yacd-meta release (built from its tag source). Versions and hashes are recorded in `mihomo.pin`, `sing-box.pin`, `metacubexd.pin`, `yacd-meta.pin` and `sources.lock`; zashboard is archived and dropped sing-box support. |
| **OpenClash from the explicit upstream feed** | OpenClash is built from `vernesong/OpenClash` `master` instead of the coolsnowwolf/luci vendored copy. `scripts/prepare-feeds.sh` strips the luci duplicate after `feeds update -a`; `scripts/patch-openclash-defaults.sh` keeps `china_ip_route '1'`, and the patches/verifiers enforce the OpenClash init guard and dashboard/contracts wiring. |
| **`bash` explicitly baked (root login shell)** | OpenClash upstream dropped its `+bash` dependency when its scripts moved to `/bin/sh`, which would silently remove bash from the image. `CONFIG_PACKAGE_bash=y` keeps bash for SSH/agent debugging and bash-specific commands, and root's login shell is `/bin/bash` (fresh images via base-files `passwd`; `99-router-defaults` normalizes the old `/bin/ash` entry on keep-settings upgrades). `/bin/sh` and `/bin/ash` stay busybox ash, so init/sysupgrade/post-install scripts using shebangs are unaffected; `verify-config.sh`/`verify-manifest.sh` enforce the package, login shell and `/etc/shells`. |
| **Upstream drift fails CI before compile** | Feeds track branches. `prepare-feeds.sh`/`patch-*` scripts fail on missing anchors or changed defaults; the bake scripts fail on unstable tags, asset/digest mismatches or unsafe/bad binaries; `verify-precompile.sh` asserts the expected contracts and core pins before `make download`; `verify-manifest.sh` checks the built squashfs. A changed assumption is a red run, not a broken flash. |
| **LuCI theme follows upstream defaults** (Design, with Bootstrap) | Actively maintained; opting out kept breaking when new Design defaults were added. Size is not a functional requirement. |
| **LuCI English-only** (no translation packages) | No translation requirement; `default-settings` would pull `LUCI_LANG_zh_Hans`. First boot pins `lang=en`, and `verify-config.sh`/`verify-manifest.sh` reject `LUCI_LANG_*`/`luci-i18n-*`. The static dashboards keep their own upstream JS locale strings; no LuCI translation packages are added for them. |
| **Proxy mode resets to Off on every new rootfs** | Prevents a stale proxy from starting behind firewall/DNS state that no longer matches. Re-select after an upgrade. |
| **“Keep settings” preserves config, keys and user data only** | `/etc/config/`, SSH keys, OpenClash `config/`+`custom/`+`overwrite/` and Momo `profiles/`+`subscriptions/` survive. Baked cores, geodata, dashboards and runtime `.apk`s do not (would bloat/fail the backup). |

Opinionated defaults (hostname, SSID, timezone, LAN subnet, initial root password) are
seeded by `scripts/patch-default-settings.sh` and intentionally not documented here.

## Hardware notes

- MT7986A, 4x4 2.4 GHz + 4x4 5 GHz (open-source **mt76**), 128 MB NAND, 512 MB RAM.
- Four 1 GbE ports; the 2.5 Gb/s link is internal (CPU↔switch).
- Mainline `mtk_eth_soc`/`mt76` support MT7986 PPE hardware flow offload and WED, so
  routed WAN traffic can be fully offloaded without a vendor SDK.
- Measured with an HE160 2x2 Wi-Fi 6 client: 2401.9 Mbit/s link rate and
  **~940 Mbit/s / ~113 MiB/s** to a wired 1 GbE peer (the port ceiling). HE80 is the
  fallback.

## Build

Two workflows live on `master`:

- **Momo — Build lede for Redmi AX6000 (Momo):**
  `.github/workflows/openwrt-build.yml` (OpenClash + OpenWrt-momo).
- **Classic — Build lede for Redmi AX6000 (Classic: OpenClash + SSR-Plus):**
  `.github/workflows/openwrt-build-classic.yml`, the OpenClash + SSR-Plus flavor.
  The file is kept on `master` (identical to `classic-flavor`) so GitHub exposes
  **Run workflow**, but the build runs from the `classic-flavor` branch; its guard
  rejects `master` and other trees. Classic keeps its SSR-Plus/Xray stack (no
  Momo) and shares the same build-time MetaCubeXD dashboard/read-only hardening
  as Momo, with its own pre-compile verifier and manifest checks aligned with
  the default build's robustness.

Run either from Actions → the workflow → **Run workflow**. The only input is `lede_ref`
(default `master`; pin a full commit SHA for a rollback build); feeds still come from
current heads.

The default workflow verifies the host toolchain, applies the patches in
`scripts/`, resolves and bakes the latest stable cores and dashboards (downloading the
matching Bun for Yacd-meta when needed), runs `scripts/verify-precompile.sh` before
`make download`, records lede/feed commits and resolved core/dashboard versions,
hashes and URLs in `sources.lock`, and fails on a missing/forbidden package, over-size
image, missing/wrong core or dashboard, or mismatched sysupgrade `BOARD`.

### Cores at build time

There are **no hand-maintained core pins in the workflow**. Each build resolves the latest
stable GitHub release, so a routine image rebuild also picks up core updates:

- **mihomo (both flavors):** latest stable release tag → `mihomo-linux-arm64-<tag>.gz`;
  the release asset size/digest are verified when GitHub provides them, the archive is
  gunzipped and checked as an arm64 ELF, and `mihomo.pin` records the tag, archive SHA256,
  uncompressed binary SHA256 and download URL.
- **sing-box (Momo):** latest stable release tag →
  `sing-box-<version>-linux-arm64-musl.tar.gz`; same release metadata/checks, safe tarball
  validation, static-musl/arm64 ELF checks, and `sing-box.pin` records the bare version,
  archive SHA256, binary SHA256 and URL.

Release resolution rejects drafts, prereleases and non-`X.Y.Z` tags. `sources.lock`
carries `mihomo_version/sha256/binary_sha256/url` (both flavors), and on Momo also
`sing_box_version/sha256/binary_sha256/url`; release notes show the resolved versions.
`verify-precompile.sh` checks each pin against the staged binary. To replay a specific
build, pass the recorded version to the bake scripts (`MIHOMO_VERSION=<tag>`, or on Momo
`SING_BOX_VERSION=<version>`); the workflow itself always takes the latest stable release.

### Dashboards at build time

There are **no dashboard pins in the workflow**. Both flavors resolve the latest
MetaCubeXD release; Momo also resolves the latest Yacd-meta release, and each run records
exactly what it used:

- **MetaCubeXD:** latest GitHub release tag → `compressed-dist.tgz`; its SHA256 is
  recorded in `metacubexd.pin` and `sources.lock` (both flavors).
- **Yacd-meta (Momo):** latest GitHub release tag → tag commit → immutable source archive;
  `package.json` supplies the version and required Bun version. The matching Bun
  binary is downloaded automatically when the installed one differs. Built with
  `bun install --frozen-lockfile && bun --bun run build` (Bun runtime forced so Vite
  output does not depend on whether Node is on PATH); `yacd-meta.pin` records the
  version, commit, source SHA256, Bun version, built-tree hash and archive URL.

`sources.lock` carries `metacubexd_version/sha256/url` (both flavors), and on Momo also
`yacd_meta_version/commit/source_sha256/bun_version/bundle_sha256/url`; release notes
show the resolved versions. `verify-precompile.sh` checks the baked UIs against those
pin files. To replay a specific build, pass optional overrides to the bake scripts
(`METACUBEXD_VERSION=<tag>`, or on Momo `YACD_META_VERSION=<tag> YACD_META_COMMIT=<commit>`);
the workflow itself always takes the latest releases.

**Why Yacd-meta is built from source:** its releases have **no frontend assets**, only
source. Its `gh-pages` branch is a single force-pushed orphan commit rebuilt from
`master` on every push (`.github/workflows/push.yml`) — not a release artifact, and the
old commit can disappear on the next force-push (the current `gh-pages` was already
ahead of `v0.9.0`). Building the tag's source archive tracks the release itself.

### Fail-fast checks

1. `prepare-feeds.sh` and the `patch-*` scripts abort if the explicit OpenClash feed
   package is missing, a duplicate luci copy remains, or their expected
   anchors/files/defaults changed (including the feed-bundled OpenClash UI tree, the
   `china_ip_route '1'` default, and momo's default dashboard path/URL).
2. The bake scripts (`bake-mihomo-core.sh`, `bake-sing-box-core.sh`,
   `bake-openclash-dashboard.sh`, `bake-momo-dashboard.sh`) abort if the latest stable
   release cannot be resolved, the tag is not stable, the expected asset is missing or
   its size/digest does not match, an archive is unsafe, or the ELF/static/UI assertions
   fail. They write the pin files used by `sources.lock`.
3. `verify-precompile.sh` runs after feeds, patches and baking: explicit OpenClash feed
   layout, rootfs copy recipe, exact `default_dashboard`/type values
   and fallback, feed UI tree absent, baked MetaCubeXD identity/`_nuxt` layout and
   `metacubexd.pin`, `SAFE_PATHS`, the OpenClash init/core guard allowlist and
   `china_ip_route '1'` default, exact download-option set/URLs/prefixes, read-only guard
   placement, controller/guide/status/settings patches and `default_dashboard` writer
   allowlist; `zzz-openclash-keep` data keep-list; momo Makefile install
   recipes, `mixin.uc` mappings (path, download URL, controller, secret),
   `core_only`/`-D $RUN_DIR`, patched `momo.conf`/`migrate.sh`, LuCI preset list and
   Update/Open Dashboard rpcd contract, `external_control_ui_*` writer allowlist; baked
   core pins/binaries (`mihomo.pin`, `sing-box.pin`) and MetaCubeXD/Yacd-meta assets,
   `yacd-meta.pin` and `zzz-dashboard-defaults`; APK feed-clear policy.
4. `make defconfig` + `verify-config.sh` enforce target/package invariants (APK-only,
   required/forbidden packages, no `LUCI_LANG_*`/`luci-i18n-*`); primary English-only gate.
5. `verify-manifest.sh` checks the built squashfs (cores and core layout; dashboard assets;
   no zashboard directories; patched scripts/guide/status/settings; OpenClash init/core
   guard and `china_ip_route` default; `zzz-openclash-keep`; `zzz-dashboard-defaults`;
   config defaults), UBI size/headroom, sysupgrade `BOARD` and the package manifest
   (including a backstop `luci-i18n-*` check). On failure no artifact/release is published.

`verify-precompile.log`, the patch/bake step logs under `openwrt/logs/`, and the resolved
pin files are uploaded with failure artifacts. Early failures (before `build.log` exists)
still upload `logs/diagnostics.txt` with repo/lede/feed revisions and copies of the
upstream OpenClash init/Makefile/scripts. A successful
default run creates a release tagged `momo-build-<date>-<run>-<attempt>` / titled
`AX6000 Momo firmware <date> <run>`, with the sysupgrade image
(`...-sysupgrade-<date>.bin`), manifest, `SHA256SUMS`, `sources.lock`, `diffconfig.txt`
and build log; artifacts are `ax6000-momo-firmware-<run>-<attempt>`. Classic runs use
`classic-build-<date>-<run>-<attempt>` / `AX6000 Classic firmware <date> <run>` and
artifacts `ax6000-classic-firmware-<run>-<attempt>`.

OpenClash comes from the explicit upstream `openclash` feed (`vernesong/OpenClash`
`master`), so its package version is resolved at build time and reported by
`verify-precompile.sh`/recorded in `sources.lock` rather than pinned by hand. There is no
version-equality gate: fail-fast comes from the structural checks — the patch scripts'
anchors, the init guard allowlist, and `verify-precompile.sh`'s dashboard/init/China-route
contracts. If upstream changes the guarded chown/chmod shape, core paths,
`default_dashboard`/update wiring or `china_ip_route` default, a patch or verifier fails
before compile; review the change and update the patch/verifier instead of bypassing it.

## Flash and recovery

LuCI → System → Backup / Flash Firmware → upload the sysupgrade image. Uncheck **Keep
settings** for the first flash or a lineage change; check it for a same-profile rebuild.
Optionally validate with `sysupgrade -T <image>` first. Recovery: power off, hold Reset,
power on for ~15 s, open `http://192.168.31.1` and flash a known-good factory/sysupgrade
image (the bootloader is never touched).

Check the UBI layout before flashing; if it is not the expected one, switch it in U-Boot
and flash from the recovery page rather than sysupgrade:

```sh
ubus call system board          # board_name must be xiaomi,redmi-router-ax6000
ubinfo -a                       # expect kernel, rootfs, rootfs_data
```

## First boot

The image patches lede's generators, so a clean flash/factory reset comes up with the
seeded defaults. Wi-Fi is open and the root password is a well-known default: set a WPA
key and a new password immediately. No proxy runs: both stacks ship disabled; select one
via **Services → Proxy Switch**. With the proxy Off, flow offload and WED are active;
selecting a proxy disables the fastpath. Expect ~1–3 MiB overlay use after clean boot.

## Wi-Fi, width and throughput

With **HE160** and a 2x2 Wi-Fi 6 client: 2401.9 Mbit/s link rate and **~940 Mbit/s
(~113 MiB/s)** to a wired peer, saturating the 1 GbE port. HE80 is the fallback.

Why stock lede starts at 80 MHz: `mac80211_get_band_width()` hardcodes 80 for every
VHT/HE radio; LuCI only offers 160 MHz on a fixed channel 1..100 (a width list without
160 just means channel `auto` or >100). Channels 1–100 carry a 160 MHz block (36–64 is
non-DFS under lede's patched regdb); 149–161 can do 80 MHz; **165 is 20 MHz only** and
hostapd fails on an invalid centre; `auto` may pick a DFS channel (60 s CAC).

The migration is split because uci-defaults run too early:

1. `files/etc/uci-defaults/99-wifi-width` seeds `/etc/wifi-width-seed` (clean flash) or
   `/etc/wifi-width-repair` (carried-over config with `auto`/165 or width <80 MHz).
2. `/etc/init.d/wifi-width-apply` (START=21, after network) runs `wifi-width-fix
   --apply`, reloads the radios and verifies the live AP width via `iw dev <if> info`.
   On failure it restores the previous config and reloads; after a second failure it
   keeps the old width. Logs: `logread | grep wifi-width`, `/tmp/wifi-width-apply.log`.

`wifi-width-fix` never lowers a working setting: on 5 GHz it raises to HE160/VHT160 when
the channel can carry it, repairs `auto`/165/disabled channels to the first usable
channel, falls back to HE80 on channels that cannot do 160, and sets `acs_exclude_dfs 1`;
on 2.4 GHz it raises 20→HE40 and adds `noscan 1`. Dry run: `wifi-width-fix`.

In LuCI: Network → Wireless → 5 GHz → Edit → Country, fixed **Channel 36** (or any
1..100), **Width 160 MHz**, Save & Apply from a wired client (a Wi-Fi apply can roll back
after 90 s). 80 MHz fallback:

```sh
uci set wireless.radio1.channel='36'      # or 149/153/157/161
uci set wireless.radio1.htmode='HE80'     # VHT80 only without 802.11ax
uci set wireless.radio1.acs_exclude_dfs='1'
uci commit wireless && wifi reload
```

HE vs VHT: HE is Wi-Fi 6 (OFDMA/MU-MIMO/BSS colouring, Wi-Fi 5 clients still work);
VHT160 is only a diagnostic fallback. For 2.4 GHz, `HE40` + `noscan 1` forces 40 MHz;
in a crowded neighbourhood set `HE20` and remove `noscan` (or keep 40 opportunistic by
removing only `noscan`).

### Offload and WED

`flow_offloading` and `flow_offloading_hw` are on by default; the latter uses the MT7986
PPE. Both bypass netfilter, so **Proxy Switch owns them**: it disables both and restarts
the firewall (flushing flows) before starting a proxy, and re-enables them for Off.
`/etc/init.d/offload-mode` (START=18, before firewall) applies the same rule at boot, so
a reboot cannot leave the fastpath on while a proxy is configured. Manual toggles in the
app pages or LuCI firewall are allowed; run Proxy Switch again (or reboot) to reconcile.
WED is attached permanently via `/etc/modules.conf` (`options mt7915e wed_enable=Y`); it
only forwards explicitly offloaded flows, so it stays out of the way when the fastpath is
off. `bridger` is not installed (only needed for bridged L2 wireless↔wired offload; add
`CONFIG_PACKAGE_bridger=y` if ever needed). Offloaded flows bypass firewall counters and
`nlbwmon`; check state with:

```sh
nft list ruleset | grep -A4 flowtable    # present only when proxy is Off
dmesg | grep -iE 'ppe|wed'
```

## TCP congestion control

BBR is enabled for the router's own TCP stack (`kmod-tcp-bbr` + `files/etc/sysctl.d/13-tcp-fq.conf`)
and `99-router-defaults` sets `firewall.@defaults[0].tcpcca='bbr'` because lede's
firewall4 would otherwise reset it to cubic each boot. Check:
`sysctl net.ipv4.tcp_congestion_control` (`bbr`) and `sysctl net.core.default_qdisc`
(`fq`). To revert, set `tcpcca` to `cubic` in Network → Firewall → General (or remove the
kpackage from `configs/ax6000.seed`) and rebuild.

## Proxy

Both stacks are installed; **one at a time** via **Services → Proxy Switch**
(Off/OpenClash/Momo). The helper stops both cores, waits, recreates dnsmasq/firewall
state and starts the selected one; it runs detached from LuCI and the page shows live
state. Do not use the per-app Enable toggles as the master control. The switch also owns
the flow-offload fastpath; manual toggles are fine, but run the switch again to reconcile.

Both proxy LuCI pages are English-source and render in English on this English-only
image. A few hardcoded Chinese strings remain inside upstream OpenClash (placeholders and
YAML template comments); momo's LuCI JS/ucode is English/ASCII. “English-only” means
LuCI's active language and selected translation packages, not that every upstream byte is
ASCII. OpenClash's package still bundles `openclash.zh-cn.lmo`; momo's upstream includes
`po/zh_Hans/momo.po` as the hidden `luci-i18n-momo-zh-cn` package. `99-router-defaults`
sets `luci.main.lang=en` and deletes `luci.languages`; `verify-config.sh` /
`verify-manifest.sh` reject selected `LUCI_LANG_*` / `luci-i18n-*` packages.

- **OpenClash / mihomo:** core baked read-only at `/etc/openclash/core/clash_meta` with
  geodata and default providers. `small_flash_memory` must stay `0` (`99-router-defaults`),
  otherwise the init script moves core/geodata to `/tmp` and they vanish after reboot. Do
  not use the in-app core upload/update buttons; rebuild to update (the build resolves the
  latest stable mihomo release). The only dashboard is the latest **MetaCubeXD** release
  resolved at build time, baked read-only
  at `/usr/share/openclash/ui/metacubexd`; zashboard is not baked.
  `patch-openclash-dashboard.sh` removes the feed's bundled UI tree, points
  mihomo `external-ui` at `/rom/usr/share/openclash/ui`, adds `/rom/usr/share/openclash`
  to `SAFE_PATHS`, makes update/delete/restore paths read-only, drops the “Update
  Zashboard Version” row, and changes the onboarding tip and Copy Address fallback to
  MetaCubeXD. Update by rebuilding (the build fetches the latest release; see
  [Dashboards at build time](#dashboards-at-build-time)).
- **Momo / sing-box:** static musl `sing-box` at `/usr/bin/sing-box`; `momo/Makefile` is
  patched to drop the `+sing-box` dependency. Momo uses `socket cgroupv2`
  (`CONFIG_KERNEL_CGROUPS`, `CONFIG_KERNEL_CGROUP_BPF`, `kmod-nft-socket`) and
  `kmod-dummy` (`momo-dummy`), all baked. The dashboard is the latest **Yacd-meta**
  release, built from its tag source archive and baked read-only at `/usr/share/momo/ui`
  (`scripts/bake-momo-dashboard.sh`). `patch-momo-dashboard.sh` repoints the default
  `external_control_ui_path`/`external_control_ui_download_url` to `/rom` + Yacd-meta and
  drops the Zashboard LuCI presets; `zzz-dashboard-defaults` re-applies path/URL (and
  OpenClash's `default_dashboard=metacubexd`) after package uci-defaults for keep-settings
  upgrades. Update Dashboard still tries its download but fails writing `/rom`;
  rebuild to update. The Clash API listener still comes from the selected profile or
  `momo.mixin.external_control_api_listen` (not opened by default).

### Momo TUN mode + LAN whitelisting

For a `sing-box` TUN profile with only a whitelist of LAN devices routed:

1. **Disable `auto_route` in the `tun` inbound** (`"auto_route": false`, omit/disable
   `auto_redirect`/`strict_route`). Momo creates its own policy-routing table
   (`tun_route_table`, default 81) and `table inet momo` rules (`lan_tun`/`router_tun`);
   `auto_route` would take over all traffic and bypass per-device ACLs.
2. **Keep a `direct` `dns-in` inbound** matching `momo.core.dns_inbound_tag` (default
   `dns-in`, e.g. `"listen": "::", "listen_port": 1053`) with
   `{ "inbound": "dns-in", "action": "hijack-dns" }` near the top of `route.rules`
   (before `ip_is_private`). Momo does not modify dnsmasq; it redirects port 53 in
   `lan_dns_hijack` per ACL rule. `"listen"` is not optional: sing-box defaults omitted
   listen to `127.0.0.1`, while the nftables redirect to `:5553` rewrites LAN packets to
   the router's LAN IP, so a loopback-only `dns-in` never sees them. A `direct` inbound
   exposes the redirected destination port (5553), not 53, and nothing is sniffed on
   `dns-in`, so match by inbound tag, not `port: 53`/`protocol: dns`. If the profile also
   carries `redirect-in`/`tproxy-in` for mode switches, type them `redirect`/`tproxy` with
   the same non-loopback listen. For Fake-IP Ping hijack, align the fake-IP DNS server tag
   with `momo.core.fake_ip_dns_server_tag` (default `fake-ip-dns-server`).
3. **Whitelist LAN devices in Momo → Proxy Config → LAN Proxy → Access Control:** disable
   or delete the default catch-all (`dns=1, proxy=1`, no IP/MAC), add enabled rules with
   only the whitelisted MACs/static IPs and DNS+Proxy enabled. Unlisted devices stay on
   dnsmasq and direct WAN.
4. **Keep flow offload off while Momo is active:** `firewall4`'s global `forward`
   flowtable would short-circuit `mangle_prerouting_lan` marking for whitelisted devices;
   `network.globals.packet_steering=1` still keeps software NAT near 1 Gbps for direct
   devices.

## Sysupgrade and overlay

With **Keep settings**:

- Preserved: `/etc/config/` (all configs), `/etc/crontabs/`, `/etc/shadow`,
  `/etc/passwd`, `/etc/group`, `/etc/dropbear/`, `/etc/profile.d/`,
  `/etc/sysupgrade.conf` (the old image's copy is restored over the new one),
  OpenClash `config/`+`custom/`+`overwrite/` and Momo `profiles/`+`subscriptions/`
  (see `files/etc/sysupgrade.conf`, `/lib/upgrade/keep.d/momo` and
  `zzz-openclash-keep`).
- Not preserved (from the new image): baked cores, geodata, dashboard files,
  `/etc/momo/run/`, `/etc/uci-defaults/`, and runtime `.apk` installs (APK DB comes from
  the new rootfs).
- `zzz-dashboard-defaults` re-points momo at `/rom/usr/share/momo/ui` + Yacd-meta URL,
  removes stale `/etc/momo/run/ui`, and rewrites a preserved
  `openclash.config.default_dashboard=zashboard`/empty/unknown value to `metacubexd`.
- The proxy mode is reset to Off by design.
- Root's login shell is `/bin/bash`; `/bin/sh`/`/bin/ash` remain busybox ash, so init,
  sysupgrade and package post-install scripts (which run via their shebangs) are
  unaffected. Fresh images ship the bash root entry in base-files `/etc/passwd`;
  `99-router-defaults` rewrites the old `/bin/ash` root entry from a preserved
  `/etc/passwd` and ensures `/bin/bash` is in `/etc/shells`, leaving a deliberately
  changed shell alone.

### Switching between Momo and Classic flavors

The master (Momo) and `classic-flavor` (`luci-app-ssr-plus`/Xray) images share the LEDE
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
  `/etc/crontabs/` (cron jobs) and `/etc/openclash/{config,custom,overwrite}/`
  (subscriptions, custom rules, overwrite files). OpenClash data is shared and stays
  intact in both directions; downloaded providers, history and cache are not in the keep
  list and are recreated/re-downloaded by OpenClash.
- The proxy mode is reset to **Off** and both proxy init scripts are disabled
  (`99-proxy-defaults`); re-select after boot as usual.

**What `zzz-flavor-cleanup` prunes:**

| Image | Removed on first boot (left over from the other flavor) |
|---|---|
| master (Momo) | `/etc/ssrplus/` (lists and `ssrplus-persist/`), `/etc/config/shadowsocksr{,_redirect,-opkg}`, `firewall.shadowsocksr`, stale `ucitrack` `shadowsocksr` entries, ssr-plus `dhcp` markers (`_ssrp_filter_aaaa`, legacy `_unused_ssrp_changed`/`_orig_*`), ssr-plus lines in `/etc/crontabs/root` (`ssrplus.log`), and defensively `99-ssrplus-pppoe` and `/usr/share/nftables.d/ruleset-post/99-shadowsocksr.nft` |
| classic-flavor | `/etc/momo/` (profiles/subscriptions/run), `/etc/config/momo`, `firewall.momo`, `#momo` lines in `/etc/crontabs/root`, and defensively `/etc/config/sing-box`, `/etc/sing-box` and `99-momo` |

Momo's `profiles/`+`subscriptions/` are kept by `/lib/upgrade/keep.d/momo` (mirrored in
`files/etc/sysupgrade.conf`); `/etc/ssrplus/` is kept by
`/lib/upgrade/keep.d/luci-app-ssr-plus`; `/etc/crontabs/` by busybox's
`/lib/upgrade/keep.d/busybox`. Those keep lists are why the other flavor's data is in the
backup at all; the new image prunes it after restore.

**Switching back starts the other flavor fresh.** Cleanup deletes the other flavor's
config/data rather than hiding it: master → classic → master gives a fresh `momo` config
with no profiles/subscriptions; classic → master → classic gives fresh SSR-Plus defaults
and an empty `/etc/ssrplus/`. Save Momo profiles/subscriptions or SSR-Plus nodes first if
you want to restore them. Shared OpenClash data, network/Wi-Fi/DHCP/firewall/LuCI config
and SSH keys are unaffected.

**Before flashing:** prefer setting **Services → Proxy Switch → Off** first. If OpenClash
was active during sysupgrade, `99-proxy-defaults` restores the dnsmasq redirect settings
OpenClash saved in `/etc/config/openclash` (`redirect_dns=1` and `dnsmasq_*`) before
disabling OpenClash, so DNS does not point at a stopped port; switching it Off first is
still cleanest because OpenClash's own stop routine also clears runtime firewall/DNS
state. SSR-Plus's dnsmasq markers are reverted by the Momo cleanup.

Overlay/UBI notes (128 MB NAND, 110 MiB custom-U-Boot UBI, ~106 MiB usable):

- The sysupgrade image (kernel + squashfs with both cores, geodata and both dashboards)
  leaves the balance of the ~106 MiB usable UBI as `rootfs_data`; `verify-manifest.sh`
  reports exact image size and UBI headroom each build.
- Clean boot uses ~1–3 MiB (generated configs, host keys, first-run data; momo adds a few
  KiB of config/secret; logs go to tmpfs under `/var/log/momo/`). The dashboards
  (MetaCubeXD and Yacd-meta, uncompressed) live in the squashfs, not the overlay; both
  Update Dashboard buttons fail read-only.
- Unlike OpenClash's init, `OpenWrt-momo` never `chown`/`chmod`s `/usr/bin/sing-box`, so
  the baked binary stays in `/rom`.
- OpenClash's writable data lives under `/etc/openclash/` (subscriptions, providers,
  fake-IP history, cache) and counts toward the overlay (typically a few MiB after first
  proxy start; `.mrs` providers are far smaller than YAML).
- Momo's runtime state lives under `/etc/momo/`: `profiles/`+`subscriptions/` (small,
  kept), `run/config.json` (~30 KiB) and `run/cache.db` (DNS/fake-IP/RDRC cache, ~2 MiB in
  the audited run). Set `experimental.cache_file.store_dns=false` and
  `momo.mixin.cache_store_rdrc=0` for a smaller cache; keep `cache_store_fakeip=1` for
  fake-IP persistence.
- OpenClash's init runs an unguarded `chown root:root` on the managed core path
  (`$CLASH` symlink in raw upstream, `$meta_core_path` in the newer coolsnowwolf/luci
  vendor copy) on every start; on squashfs that copies the whole baked core into the
  overlay on first start.
  `patch-openclash-init.sh` replaces that `chown` with a no-op (the core is root-owned in
  the image), so it stays in `/rom`. On an old image, switch the proxy Off, apply the
  patch, remove `/overlay/upper/etc/openclash/core/clash_meta` and reboot (or do a
  keep-settings sysupgrade).
- OpenClash's first-boot script writes a keep list for all of `/etc/openclash/`, which
  would back up the baked core + geodata on keep-settings upgrades.
  `files/etc/uci-defaults/zzz-openclash-keep` replaces it with `config/`, `custom/` and
  `overwrite/`. `99-router-defaults` removes a stray `/sysupgrade.tgz`.
- OpenClash's first-boot uci-defaults also copies bundled geo/rule files into
  `/usr/share/openclash/backup` for LuCI's restore-default actions; remove that directory
  if unused.

Inspect the overlay:

```sh
df -h /overlay
du -xhd1 /overlay/upper 2>/dev/null | sort -n | tail
```

## Runtime APK installs and overlay budget

`99-zz-immutable-apk` clears remote feed lists; it does not remove `apk` or lock the
filesystem. Root can install local `.apk`s without a feed:

```sh
# .apk must be aarch64_cortex-a53 (and modules for the exact baked kernel).
scp nano-9.3-r1.apk root@192.168.111.1:/tmp/
ssh root@192.168.111.1 'apk add --no-network /tmp/nano-9.3-r1.apk'
apk list --installed nano    # apk info nano / apk del nano
```

- No feed needed; missing dependencies fail fast, so pass dependency `.apk`s in the same
  transaction. Use `--allow-untrusted` only for a package you trust.
- No “lost on reboot” warning on overlayfs; the install survives reboot but not
  sysupgrade (only `/etc/config/`, `/etc/crontabs/`, keys, flavor data and the keep
  list are restored).
- Packages/ABI are tied to the baked snapshot; `apk upgrade` after restoring a feed list
  is unsupported. Local `.apk`s built from the same lede tree/config are the reliable
  path.
- Everything lands in the overlay: APK copies up `/lib/apk/db/installed` (~241 KiB),
  `scripts.tar.gz` (~22 KiB) and `/etc/apk/world` (~3.6 KiB), plus installed files and
  `/lib/apk/packages/<pkg>.list`. A tiny `nano` install adds ~0.4 MiB apparent. The
  reference router had 8.4 MiB used of 36.6 MiB with both proxies started; runtime
  packages compete with OpenClash providers/caches for that budget.
- Remote feeds are policy, not security: `/rom/etc/apk/repositories.d/distfeeds.list`
  still exists and root can restore URLs. That is deliberately unsupported.

## Maintenance

- **Update firmware:** run the workflow again; it follows lede/feeds, resolves the
  latest stable cores and dashboards and creates a release if the build passes.
- **Master broken:** rerun with `lede_ref=<last green commit>`. Feeds stay current; if
  they also drifted, use feed revisions from the last good `sources.lock`.
- **Core/dashboard versions:** need no manual bump. Each build resolves the latest stable
  mihomo/sing-box releases and latest dashboards, records them in the pin files and
  `sources.lock`, and shows them in the release notes; cores are read-only in `/rom`. To
  replay a previous build, pass the recorded versions to the bake scripts (see
  [Cores at build time](#cores-at-build-time) and
  [Dashboards at build time](#dashboards-at-build-time)); the workflow itself always takes
  the latest releases.
- **Upstream OpenClash contracts:** OpenClash comes from the explicit upstream `openclash`
  feed (`vernesong/OpenClash` `master`); `scripts/prepare-feeds.sh` strips the luci feed
  duplicate, `patch-openclash-*.sh` and the guard helpers enforce the dashboard, init/core
  chown and `china_ip_route` contracts, and the momo default UI path/URL/presets are
  asserted too. When upstream switches defaults or the guard shape, review the failing
  guard and update the patch/verifier; do not bypass it.
- **Packages/kernel:** edit `configs/ax6000.seed`; verifiers fail on missing/forbidden
  symbols. Runtime `.apk` installs are for experiments only.
- **Rollback:** keep the last good release image and `sources.lock`; pass the recorded
  core versions and dashboard version/commit overrides to the bake scripts to replay it.
- **Host-tools race:** lede's `tools/Makefile` misses `dwarves → cmake`; the workflow runs
  `patch-lede-tools.sh` (idempotent, upstream bug workaround).

## Troubleshooting

- **Proxy says `NOT RUNNING`:** check OpenClash → Overview → Start Log or Momo → Log →
  App/Core Log. For Momo TUN ensure `dns-in`/`tun-in` tags match Core settings and
  `auto_route` is false.
- **Momo TUN core runs/logs refresh but no sites load:** check `/var/log/momo/app.log`
  for `Check`/`Test`/`TUN device is online`/`Hijack successful`, and
  `netstat -lntup | grep 5553` (must not show `127.0.0.1:5553`; see TUN steps above).
  `nft list chain inet momo lan_dns_hijack`/`lan_tun` counters should move. Start from
  **Proxy Switch** so flow offload is off and OpenClash is stopped.
- **5 GHz stays at 80/20 MHz:** `logread | grep wifi-width`; check `iw reg get`, `iw phy`
  and a fixed 1..100 channel. **Width change rolls back:** apply from a wired client.
- **BBR inactive:** `sysctl net.ipv4.tcp_congestion_control`; firewall `tcpcca` must be
  `bbr`. **Fastpath wrong:** `nft list ruleset | grep -A4 flowtable` (only when proxy
  Off), `dmesg | grep -iE 'ppe|wed'`; re-run Proxy Switch.
- **Overlay jumped by tens of MiB after first proxy start:** unpatched OpenClash copied the
  core (see Sysupgrade/overlay). **Update Dashboard errors/nothing:** intentional; rebuild
  to update the dashboards. If overlay grows by MiB under `/overlay/upper/usr/share/openclash/ui` or
  `/overlay/upper/etc/momo/run/ui`, a bypassed patch let a dashboard copy up; reflash.
- **OpenClash missing/blank panel after upgrading from an old image:** a preserved
  `default_dashboard=zashboard` is migrated by `zzz-dashboard-defaults`; check
  `uci -q get openclash.config.default_dashboard` and `ls /rom/usr/share/openclash/ui`.
  The old zashboard UI is intentionally not baked.
- **Momo dashboard says “Clash API has not been configured”:** set **API Listen** (e.g.
  `0.0.0.0:9090`) in Momo → Mixin → External Control Config or in the selected profile.
- **`apk` feed list empty / `apk update` fails:** expected (`99-zz-immutable-apk`). Use
  `apk add --no-network /tmp/pkg.apk` (and dependency `.apk`s); do not enable an APK cache
  under `/var` (tmpfs). “Lost on next reboot” only applies to tmpfs roots.
- **Build fails:** read `build.log`; patch/verifier output names the changed file and
  assumption. A pre-compile failure is in `verify-precompile.log`; `sysupgrade -T`
  rejection means a profile mismatch. A failure in `verify-manifest` means the artifact is
  not published.

## Local build

The GitHub workflow is authoritative; a rough manual build:

1. Clone lede to `openwrt/`; run `scripts/patch-lede-tools.sh openwrt` and
   `scripts/patch-default-settings.sh openwrt`; copy `files/.` to `openwrt/files/` and
   `configs/feeds.conf` to `openwrt/feeds.conf`.
2. In `openwrt/`: `./scripts/feeds update -a`; `../scripts/prepare-feeds.sh`;
   `../scripts/patch-momo-makefile.sh`; `./scripts/feeds update -i && ./scripts/feeds install -a`;
   `../scripts/patch-openclash-init.sh`; `../scripts/patch-openclash-dashboard.sh`;
   `../scripts/patch-openclash-defaults.sh`; `../scripts/patch-momo-dashboard.sh`.
3. Bake the latest stable cores and dashboards as the workflow does. The scripts resolve
   the latest stable releases and download the matching Bun for Yacd-meta automatically;
   optional overrides are shown for replaying versions from a previous `sources.lock`:

   ```sh
   scripts/bake-mihomo-core.sh openwrt
   scripts/bake-sing-box-core.sh openwrt
   scripts/bake-openclash-dashboard.sh openwrt
   scripts/bake-momo-dashboard.sh openwrt

   # optional: replay exact versions from a previous sources.lock
   MIHOMO_VERSION=<tag> scripts/bake-mihomo-core.sh openwrt
   SING_BOX_VERSION=<version> scripts/bake-sing-box-core.sh openwrt
   METACUBEXD_VERSION=<tag> scripts/bake-openclash-dashboard.sh openwrt
   YACD_META_VERSION=<tag> YACD_META_COMMIT=<commit> \
     scripts/bake-momo-dashboard.sh openwrt
   ```

4. In `openwrt/`: `cp ../configs/ax6000.seed .config && make defconfig`;
   `../scripts/verify-config.sh .config`; `../scripts/verify-precompile.sh .`; then
   `make download`, `make -j$(nproc)` and
   `../scripts/verify-manifest.sh bin/targets/mediatek/filogic`.

Host packages are in the workflow's “Install build dependencies” step; use fewer jobs on
a small VM to avoid OOM during Ruby/host builds.

## Sources

coolsnowwolf/lede, coolsnowwolf/luci, coolsnowwolf/packages,
nikkinikki-org/OpenWrt-momo, SagerNet/sing-box, vernesong/OpenClash (explicit
`openclash` feed),
MetaCubeX/mihomo, MetaCubeX/metacubexd, MetaCubeX/Yacd-meta, openwrt/mt76.

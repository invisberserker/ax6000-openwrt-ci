# Redmi AX6000 — lede firmware build

Self-built lede firmware for the **Xiaomi Redmi AX6000** (MediaTek MT7986A,
128 MB NAND, 512 MB RAM), built by GitHub Actions from
[coolsnowwolf/lede](https://github.com/coolsnowwolf/lede) master with the
default kernel (6.18), firewall4/nftables and the APK package manager
(`apk-openssl`).

The image is static: every package is baked into the read-only squashfs and
remote APK feeds are cleared on first boot. For permanent changes, edit
`configs/ax6000.seed` and rebuild. Root can still install a local `.apk` from
`/tmp` at runtime — no feed is needed — but it consumes the UBIFS overlay and
does not survive a keep-settings sysupgrade (see
[Runtime APK installs and overlay budget](#runtime-apk-installs-and-overlay-budget)).

Two proxy stacks are baked in, but **neither starts until you pick one**:

- **OpenClash + mihomo** (pinned core, see [Proxy](#proxy))
- **OpenWrt-momo + sing-box** (pinned static musl core, see [Proxy](#proxy))

Also baked in: `dnsmasq-full` (nftset/ipset, required by both proxies),
`wpad-basic-mbedtls`, PPPoE, htpdate (no RTC), zram-swap, the upstream LuCI
default themes (Design, with Bootstrap), and an English-only LuCI UI. The
Proxy Switch page and its helper are in `files/`.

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
| Remote APK feed lists cleared; local `.apk` still allowed | `99-zz-immutable-apk` truncates `distfeeds.list` so `apk update`/`apk upgrade` cannot pull packages built for another snapshot/kernel ABI. This is policy, not a lock: local `apk add --no-network /tmp/pkg.apk` works (tested), writes the overlay and is lost on sysupgrade. See [Runtime APK installs and overlay budget](#runtime-apk-installs-and-overlay-budget). |
| Cores, geodata and dashboards baked read-only | The 54.7 MiB `clash_meta`, 83 MiB `sing-box`, 10 MiB geodata and the pinned dashboards (MetaCubeXD 7.9 MiB + Yacd-meta 2.7 MiB) would fill most of the 36.6 MiB overlay if downloaded/copied up. Baked and served from `/rom`; Update Dashboard cannot write there, so it cannot create a second copy. |
| Dashboards pinned from upstream releases, not feed bundles | OpenClash's feed source tree bundles stale UI snapshots (metacubexd ~v1.176, zashboard Oct-2025). The workflow instead downloads pinned MetaCubeXD (release tarball + SHA256) and Yacd-meta (gh-pages commit zip + SHA256) into `files/`, removes the feed's bundled UI tree, and records the pins in `sources.lock`. zashboard is not baked. |
| Upstream drift fails CI **before compile** | Feeds track branches. `patch-*` scripts fail on missing anchors or changed dashboard defaults; `scripts/verify-precompile.sh` checks OpenClash/Momo Makefiles, momo mixin/init/LuCI wiring, default dashboard, pinned dashboard identity/layout and update paths before `make download`; `verify-manifest.sh` checks the built squashfs. A changed upstream assumption is a red run, not a broken flash. |
| LuCI theme follows upstream defaults (Design, with Bootstrap) | Theme is not a functional or size requirement (the Design + config set is ~75 KiB smaller packaged than Argon, ~40 KiB larger installed). Upstream actively maintains Design and Argon is stale, and opting out of Design kept breaking when new Design defaults were added upstream. |
| LuCI kept English-only (no translation packages selected) | No translation requirement; `default-settings` would otherwise select `LUCI_LANG_zh_Hans` and auto-pull zh-cn packs. `patch-default-settings.sh` drops the language deps/catalog, first boot pins `lang=en` + clears `luci.languages`, and `verify-config.sh`/`verify-manifest.sh` reject `LUCI_LANG_*`/`luci-i18n-*`. See [Proxy](#proxy) for the momo `po` / OpenClash `.lmo` nuance. |
| Proxy mode resets to **Off** on every new rootfs | Prevents a stale proxy from starting behind a firewall/DNS state that no longer matches. Re-select after an upgrade. |
| “Keep settings” preserves `/etc/config/` and listed user data, not baked files or runtime `.apk`s | The ~55 MiB `clash_meta` core + geodata, ~83 MiB `sing-box` binary and runtime packages live in the rootfs/overlay, not the keep list; backing them up bloats the archive and can fail the restore. Only config, SSH keys, OpenClash `config/`+`custom/`+`overwrite/` and Momo profiles/subscriptions survive. |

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

Actions → **Build lede for Redmi AX6000 (APK + Momo)** → **Run workflow**.

- The only input is `lede_ref` (default `master`); pin a full commit SHA for a
  rollback build. Feeds still come from current heads.
- Use `.github/workflows/openwrt-build-momo.yml` on `experiment/openwrt-momo`;
  it publishes `momo-build-*` releases so test builds cannot collide with
  master's `build-*` or `apk-build-*` tags. To expose **Run workflow** in the
  Actions UI, a copy of the workflow file must also exist on the default
  branch; choose `experiment/openwrt-momo` under “Use workflow from”. Running
  it against a tree without the Momo config fails fast before the build.
- The workflow verifies the host toolchain non-interactively, applies the
  patches in `scripts/` (lede host-tools ordering race, first-boot defaults and
  English-only LuCI, `momo/Makefile` `+sing-box` removal, OpenClash core-chown
  guard, OpenClash read-only-dashboard/pinned-UI guard, momo dashboard
  defaults), bakes the pinned `mihomo` and static musl `sing-box` cores plus
  the pinned MetaCubeXD (OpenClash) and Yacd-meta (momo) dashboards, runs
  `scripts/verify-precompile.sh` before `make download`, records the exact
  lede/feed/repo/core/dashboard revisions and package manager in
  `sources.lock`, and fails on a missing/forbidden package, over-size image,
  missing/wrong baked core or dashboard, or mismatched sysupgrade `BOARD`.
- **Fail-fast checks, in order** (so an upstream Makefile/logic change shows
  up as a red run instead of a flashable broken image):
  1. `patch-momo-makefile.sh`, `patch-openclash-init.sh`,
     `patch-openclash-dashboard.sh`, `patch-momo-dashboard.sh` abort if their
     exact expected files/lines/anchors are gone, if the feed-bundled UI tree
     cannot be removed, or if upstream momo's default dashboard path/URL changed.
  2. `scripts/verify-precompile.sh` runs after feeds, patches and baking and
     before `make download`: OpenClash package version, rootfs copy recipe,
     exact `default_dashboard`/type values and `yml_change.sh` fallback, feed UI
     tree removed, pinned MetaCubeXD identity/`_nuxt` layout, `/rom`
     `external-ui`, `SAFE_PATHS`, exact download-option set/URLs/prefixes,
     read-only guard placement/paths, controller/guide/status/settings patched
     and no new `default_dashboard` writer or dashboard shell script; momo
     Makefile install recipes, `mixin.uc` `external_ui` /
     `external_ui_download_url` / `external_controller` / `secret` mapping and
     merge order, `core_only` mixin invocation, `-D $RUN_DIR`, `momo.conf`
     patched path/URL and mixin section, LuCI preset list and Update/Open
     Dashboard rpcd contract, no new `external_control_ui_*` writer/path; baked
     MetaCubeXD and Yacd-meta assets plus `zzz-dashboard-defaults` ordering and
     UCI defaults; APK feed-clear policy.
  3. `make defconfig` + `verify-config.sh` enforce target/package invariants
     (APK-only, required/forbidden packages, no `LUCI_LANG_*` /
     `luci-i18n-*` selection) **before compile**; this is the primary
     English-only gate.
  4. `verify-manifest.sh` checks the built squashfs (cores; pinned MetaCubeXD
     and Yacd-meta assets; no zashboard directories; patched OpenClash
     script/guide/status/settings; `zzz-dashboard-defaults`; config defaults),
     UBI size/headroom, sysupgrade `BOARD` and the final package manifest
     (including a backstop `luci-i18n-*` check). It runs after compile because
     it checks the actual artifact; if it fails, the workflow run fails and
     artifact upload/release are skipped.
  `verify-precompile.log` is uploaded with the artifacts and failure logs.
- A successful run creates a GitHub Release with the sysupgrade image,
  manifest, `SHA256SUMS`, `sources.lock`, `diffconfig.txt` and the build log.
- Release tags and titles use the build date:
  `momo-build-<date>-<run>-<attempt>` / `AX6000 Momo firmware <date> <run>`;
  the sysupgrade image is stamped the same way, `...-sysupgrade-<date>.bin`.
  The workflow records the date once before compiling, so tag, title, image
  name and `SHA256SUMS` always agree.
- Artifacts are named `ax6000-momo-firmware-<run>-<attempt>`.

`sources.lock` is a rollback record, not a forward-compatibility promise: a
later feed snapshot is still a fresh build.

## Flash and recovery

LuCI → System → Backup / Flash Firmware → upload the sysupgrade image.

- **Uncheck “Keep settings”** for the first flash or when changing firmware
  lineage; check it for a same-profile rebuild.
- Optionally validate first: `sysupgrade -T <image>`; if it rejects the image,
  do not flash it.
- “Keep settings” preserves the whole `/etc/config/` (network, wireless, DHCP,
  firewall, proxy nodes), the root password and SSH host keys, the OpenClash
  `config/`/`custom/`/`overwrite/` data, and the Momo `profiles/`/`subscriptions/`
  data. It intentionally resets the proxy mode to Off and re-applies the image
  defaults for flow offloading/packet steering.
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
- No proxy is running: both OpenClash and Momo ship disabled. Select exactly one
  via **Services → Proxy Switch**. With the proxy Off, the flow-offload fastpath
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
OpenClash or Momo it disables both and restarts the firewall (which flushes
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
(Off / OpenClash / Momo). The switch helper stops both cores, waits, recreates
the dnsmasq/firewall state and starts the selected one; it runs detached from
LuCI and the page shows live state. Do not use the per-app Enable toggles as
the master control. The switch also owns the flow-offload fastpath: manual
toggles are fine, but run the switch again afterwards to reconcile.

Both proxy LuCI pages are English-source and render in English on this
English-only image. A few hardcoded Chinese strings remain inside the upstream
OpenClash package (example placeholders/YAML template comments).

“English-only” is about LuCI's active language and selected translation
packages, not a claim that every upstream byte is ASCII. OpenClash's main
package bundles `openclash.zh-cn.lmo` plus some hardcoded Chinese strings;
momo's LuCI JS/ucode is English/ASCII, but upstream now includes
`po/zh_Hans/momo.po` (defined as the hidden, unselected `luci-i18n-momo-zh-cn`
package). `99-router-defaults` sets `luci.main.lang=en` and deletes
`luci.languages`; `verify-config.sh` / `verify-manifest.sh` reject selected
`LUCI_LANG_*` / `luci-i18n-*` packages. The baked static dashboards
(MetaCubeXD, Yacd-meta) also contain their own upstream UI locale strings
inside their JS bundles; no LuCI translation packages are added for them.

- **OpenClash / mihomo:** the core is baked read-only at
  `/etc/openclash/core/clash_meta` together with geodata and default providers.
  `small_flash_memory` must stay `0` (`99-router-defaults`), otherwise the init
  script moves the core/geodata to `/tmp` on every start and it disappears
  after a reboot. Do not use the in-app core upload/update buttons — the
  overlay cannot hold an extracted core; pin a new version and rebuild. Its
  dashboard is **pinned MetaCubeXD** (`METACUBEXD_VERSION` +
  `METACUBEXD_SHA256` in the workflow), baked read-only at
  `/usr/share/openclash/ui/metacubexd`; zashboard is **not** baked.
  `scripts/patch-openclash-dashboard.sh` removes the feed's bundled UI
  snapshots, points mihomo's `external-ui` at `/rom/usr/share/openclash/ui`,
  adds `/rom/usr/share/openclash` to the core's `SAFE_PATHS`, turns the
  dashboard update/delete/restore paths read-only (the update script exits
  before downloading), drops the "Update Zashboard Version" row, and changes
  the onboarding tip and Copy Address fallback to MetaCubeXD. A click cannot
  copy a second multi-MiB dashboard into the overlay. Update the dashboard by
  bumping the pin and rebuilding.
- **Momo / sing-box:** the static musl `sing-box` binary is baked read-only
  at `/usr/bin/sing-box`, and `momo`'s `Makefile` is patched at build time
  (`scripts/patch-momo-makefile.sh`) to drop the `+sing-box` package
  dependency so LEDE does not compile Go/sing-box from source. Momo uses
  `socket cgroupv2` (`CONFIG_KERNEL_CGROUPS`, `CONFIG_KERNEL_CGROUP_BPF`,
  `kmod-nft-socket`) and `kmod-dummy` (`momo-dummy`) — all baked into the
  image. Momo's Clash-API dashboard is **pinned Yacd-meta**
  (`YACD_META_COMMIT` + `YACD_META_SHA256` in the workflow), **baked
  read-only** at `/usr/share/momo/ui` (`scripts/bake-momo-dashboard.sh`).
  `scripts/patch-momo-dashboard.sh` changes momo's default
  `external_control_ui_path` / `external_control_ui_download_url` to the baked
  `/rom` path and Yacd-meta update URL and drops the Zashboard presets from
  LuCI. `files/etc/uci-defaults/zzz-dashboard-defaults` re-applies the momo
  path/URL (and OpenClash's `default_dashboard=metacubexd`) after the package
  uci-defaults, so keep-settings upgrades from zashboard images move to the
  baked dashboards. The UI is served from the squashfs instead of being
  downloaded into `/etc/momo/run/ui` on the overlay. Momo's Update Dashboard
  still tries its download but fails when writing `/rom` (no lower+upper
  duplicate); bump the pins and rebuild to update it. The Clash API listener
  itself still has to come from the selected profile or
  `momo.mixin.external_control_api_listen` (the image does not open it by
  default).

### Momo TUN mode + LAN device whitelisting

When using a `sing-box` TUN profile on a router with `momo` and only routing
a whitelist of LAN devices:

1. **Disable `auto_route` in the `tun` inbound** (`"auto_route": false`, and
   omit or disable `auto_redirect` / `strict_route`). `momo` creates its own
   policy-routing table (`tun_route_table`, default `81`) and `table inet momo`
   nftables rules (`lan_tun` / `router_tun`); enabling `auto_route` in
   `sing-box` would take over all router/LAN traffic globally and bypass Momo's
   per-device ACLs.
2. **Keep a `direct` `dns-in` inbound** matching `momo.core.dns_inbound_tag`
   (default `dns-in`, e.g. `"listen": "::", "listen_port": 1053`) with
   `{ "inbound": "dns-in", "action": "hijack-dns" }` near the top of
   `route.rules` (before the `ip_is_private` rule). `momo` does not modify
   `dnsmasq`; instead it redirects port 53 in `lan_dns_hijack` per ACL rule.
   The `"listen"` is not optional: sing-box defaults an omitted `listen` to
   `127.0.0.1`, while nftables `redirect to :5553` in `prerouting` rewrites LAN
   packets to the router's **LAN IP**, so a loopback-only `dns-in` never sees
   LAN queries. A `direct` inbound exposes the redirected destination port
   (5553), not 53, and nothing is sniffed on `dns-in`, so a `port: 53` /
   `protocol: dns` rule does not match it either — match it by inbound tag.
   If the profile also carries `redirect-in` / `tproxy-in` inbounds for mode
   switches, type them `redirect` / `tproxy` and give them the same non-loopback
   `listen`; `momo` requires those types when those modes are selected. If you
   use the optional Fake-IP Ping hijack, align the fake-IP DNS server tag with
   `momo.core.fake_ip_dns_server_tag` (default `fake-ip-dns-server`).
3. **Whitelist LAN devices in Momo → Proxy Config → LAN Proxy → Access Control:**
   disable or delete the default catch-all rule (`dns=1, proxy=1` with no
   IP/MAC), and add an enabled rule listing only the whitelisted device MACs
   (or static IPs) with `DNS` and `Proxy` enabled. Unlisted LAN devices stay on
   untouched `dnsmasq` and direct WAN routing.
4. **Flow offload stays off while Momo is active:** `firewall4`'s `flowtable`
   is global on `forward` and would short-circuit `mangle_prerouting_lan`
   packet marking for whitelisted devices; `network.globals.packet_steering=1`
   still keeps software NAT near 1 Gbps for direct devices.

### Pin a new mihomo, sing-box or dashboard version

Edit `.github/workflows/openwrt-build-momo.yml`:

```yaml
env:
  MIHOMO_VERSION: v1.19.35
  MIHOMO_SHA256: <sha256 of mihomo-linux-arm64-<version>.gz>
  SING_BOX_VERSION: 1.14.10
  SING_BOX_SHA256: <sha256 of sing-box-<version>-linux-arm64-musl.tar.gz>
  METACUBEXD_VERSION: v1.280.2
  METACUBEXD_SHA256: <sha256 of compressed-dist.tgz>
  YACD_META_COMMIT: <full 40-char gh-pages commit>
  YACD_META_SHA256: <sha256 of the commit zip>
```

Then run the workflow. It downloads `mihomo-linux-arm64-<version>.gz` and
`sing-box-<version>-linux-arm64-musl.tar.gz` (always use the `-linux-arm64-musl`
static build — the non-musl `linux-arm64` archive is dynamically linked to
glibc and will not run on OpenWrt), MetaCubeXD's `compressed-dist.tgz` release
asset, and the Yacd-meta gh-pages commit archive from
`https://github.com/MetaCubeX/Yacd-meta/archive/<commit>.zip`, checks all four
SHA256 sums, verifies the ELF architecture (and static linkage for
`sing-box`) plus the dashboard layouts/identities, bakes the cores and both
dashboards read-only, and records the pins in `sources.lock`. Use stable
releases (no `Prerelease-Alpha`).

- **MetaCubeXD:** use the `compressed-dist.tgz` asset from
  `https://github.com/MetaCubeX/metacubexd/releases/tag/<version>`; the bake
  script checks that the built UI reports the same `appVersion` as the pin.
- **Yacd-meta:** release tags are source-only; the built UI is on `gh-pages`.
  Pin the current `gh-pages` commit and the SHA256 of its commit archive:

  ```sh
  YACD_META_COMMIT="$(git ls-remote https://github.com/MetaCubeX/Yacd-meta.git \
      refs/heads/gh-pages | awk '{print $1}')"
  curl -fsSL -o /tmp/yacd-meta.zip \
      "https://github.com/MetaCubeX/Yacd-meta/archive/${YACD_META_COMMIT}.zip"
  sha256sum /tmp/yacd-meta.zip
  ```

  The image's momo update URL (`external_control_ui_download_url`) stays on
  Yacd-meta's `gh-pages` branch zip because that is the value momo's LuCI
  preset uses; the baked UI itself is pinned to the commit above.

## Sysupgrade and overlay

With **Keep settings**:

- Preserved: all of `/etc/config/` (base-files directory conffile), so network,
  wireless, DHCP, firewall and proxy profiles survive; `/etc/shadow`,
  `/etc/passwd`, `/etc/group` and `/etc/dropbear/` keep the root password and
  SSH keys; `files/etc/sysupgrade.conf` keeps the OpenClash `config/`
  (subscriptions), `custom/` and `overwrite/` data, plus Momo's `profiles/`
  and `subscriptions/` (mirrored by `/lib/upgrade/keep.d/momo`).
- Not preserved (recreated by the new image): the baked `clash_meta` and
  `sing-box` cores, geodata, the pinned dashboards at
  `/usr/share/openclash/ui/metacubexd` and `/usr/share/momo/ui`,
  `/etc/momo/run/`, `/etc/uci-defaults/`, and **any runtime `.apk` installs**
  (the APK `world` and `installed` DB also come from the new image). On a
  keep-settings upgrade, `zzz-dashboard-defaults` sets
  `momo.mixin.external_control_ui_path` / `external_control_ui_download_url`
  to the new image's baked Yacd-meta and removes any stale overlay dashboard,
  and resets a preserved `openclash.config.default_dashboard=zashboard` (or
  empty/unknown value) to the baked `metacubexd`.
- The APK/opkg change does not alter this: the package database lives in the
  rootfs and is replaced, while only `/etc/config` and the listed data survive.
- The proxy mode is reset to Off by design.

Overlay and UBI layout notes (128 MB NAND, 110 MiB custom U-Boot UBI / ~106 MiB usable):

- The built sysupgrade image (`kernel` + `squashfs` rootfs with both baked
  `clash_meta` and `sing-box` cores, geodata and both dashboards) is
  ~58–63 MiB, leaving ~43–47 MiB raw UBI (`rootfs_data`) / ~38–41 MiB usable
  UBIFS overlay; `verify-manifest.sh` computes and reports exact numbers on
  every CI build.
- Baseline after a clean boot is ~1–3 MiB (generated configs, host keys,
  first-run package data; `momo` adds only a few KiB of config/secret on first
  boot, and logs go to tmpfs under `/var/log/momo/`). The dashboards (momo
  Yacd-meta 2.7 MiB and OpenClash MetaCubeXD 7.9 MiB, uncompressed, ~10.6 MiB
  total; zashboard is no longer baked) are **in the squashfs**, not in the
  overlay; Momo's Update Dashboard fails trying to write `/rom` and
  OpenClash's update script exits read-only, so neither adds a copy either.
- Unlike OpenClash's init script, `OpenWrt-momo` never runs `chown` or `chmod`
  on `/usr/bin/sing-box`, so the 83 MiB binary stays in read-only `/rom`
  (squashfs) and is never copied into the writable overlay.
- OpenClash's own writable data (subscriptions, downloaded rule/proxy
  providers, fake-IP history, cache) lives under `/etc/openclash/` by design
  and does count toward the overlay. After the first proxy start this is
  typically a few MiB (the imported config's YAML rule providers are the
  biggest item; binary `.mrs` providers are much smaller than YAML). The
  baked dashboards add 0 because they are served read-only from `/rom`.
- Momo's runtime state lives under `/etc/momo/`: `profiles/` and
  `subscriptions/` (small, kept across sysupgrade) and `run/` (`config.json`
  ~30 KiB; `cache.db` for DNS/fake-IP/RDRC cache — ~2 MiB in the audited run
  with `store_dns`/`cache_store_rdrc` on). Set `experimental.cache_file.store_dns`
  to `false` and `momo.mixin.cache_store_rdrc=0` if you want a smaller cache;
  keep `cache_store_fakeip=1` to preserve fake-IP mappings across restarts.
- OpenClash's first-boot uci-defaults also copies already-baked
  `oc-cn-domain.mrs` (~544 KiB) and the china IP sets (~132 KiB) into
  `/usr/share/openclash/backup` (~772 KiB apparent); that backup is used by
  LuCI's restore-default actions, not a core copy. Remove that directory (or
  the files you don't restore) if you never use restore-defaults.
- OpenClash's init unconditionally `chown`s the baked core. On squashfs that
  makes overlayfs copy the whole 54.7 MiB core into the overlay on the first
  start (UBIFS compresses it to ~20-28 MiB, most of the volume).
  `scripts/patch-openclash-init.sh` replaces the chown with a no-op at build
  time (the core is root-owned in the squashfs), so the core stays in `/rom`;
  an image without the patch fills the overlay on the first proxy start.
- OpenClash's first-boot script writes `/lib/upgrade/keep.d/luci-app-openclash`
  with the **whole** `/etc/openclash/` directory. On an older image a
  keep-settings upgrade would therefore back up and restore the 55 MiB core +
  geodata: a ~25–30 MiB archive whose extracted 65 MiB tree fills most of the
  ~48 MiB overlay (UBIFS compresses it, but it still wastes the volume and can
  fail if compression goes badly).
  `files/etc/uci-defaults/zzz-openclash-keep` overrides that file with only
  `config/`, `custom/` and `overwrite/`, and `99-router-defaults` removes a
  stray `/sysupgrade.tgz` (the keep-settings archive) if an interrupted boot
  left one behind.
- Both dashboards are **baked in the squashfs** and read-only at runtime: Momo
  (Yacd-meta) is served from `/rom/usr/share/momo/ui`, OpenClash (MetaCubeXD)
  from `/rom/usr/share/openclash/ui/metacubexd` (see [Proxy](#proxy)). The
  overlay starts without a multi-MiB dashboard download or copy-up, the first
  Momo start does not need GitHub for its UI, and neither Update Dashboard
  button can write into the overlay: Momo's update fails when it tries to
  write `/rom`, and OpenClash's update script exits read-only (dashboard
  updates ship in a new image after bumping the pins).

Inspect the overlay:

```sh
df -h /overlay
du -xhd1 /overlay/upper 2>/dev/null | sort -n | tail
```

## Runtime APK installs and overlay budget

`99-zz-immutable-apk` clears the **remote feed lists**; it does not remove the
APK tool or lock the filesystem. Root can install local `.apk` files without a
feed, which is why the overlay size matters:

```sh
# .apk must be for aarch64_cortex-a53 (and module packages for this kernel).
# Keep the archive on /tmp (tmpfs) so only installed files stay in the overlay.
scp nano-9.3-r1.apk root@192.168.111.1:/tmp/
ssh root@192.168.111.1 'apk add --no-network /tmp/nano-9.3-r1.apk'

# Dependencies already in the image resolve normally. If one is missing, pass
# every needed .apk in the same transaction (or install deps first):
apk add --no-network /tmp/foo.apk /tmp/libfoo.apk

# Unsigned/local-built package: only if you trust it, bypass signature checks:
apk add --allow-untrusted --no-network /tmp/foo.apk

apk list --installed nano    # apk info nano / apk del nano
apk del nano
```

How it behaves on this image (verified on a copy of the release rootfs with
`distfeeds.list` emptied):

- **No feed needed.** `apk add --no-network /tmp/nano.apk` installed a mirror
  package (signed by a key already in `/etc/apk/keys`) without `apk update`,
  `--allow-untrusted` or `--force-non-repository`. `apk del nano` removed it.
  Missing dependencies fail fast (`unable to select packages: libstdcpp6 (no
  such package)`), so pass the dependency `.apk`s as well.
- **No “lost on reboot” refusal on this root.** The
  `non-repository package ... would be lost on next reboot` check applies when
  the root is tmpfs (initramfs). Here `/` is overlayfs on UBIFS, which APK
  treats as permanent; a local install persists across reboots. Use
  `--force-non-repository` only for throwaway tmpfs roots, never here.
- **Architecture/ABI limits.** Packages must be `aarch64_cortex-a53` (musl).
  Kernel modules must match the exact baked kernel (`uname -r`); packages built
  from another lede/OpenWrt snapshot can fail dependency checks or load with a
  vermagic mismatch. The mirror feed list is from an older snapshot than this
  image, so restoring it and running `apk upgrade` is not a safe update path;
  local `.apk`s built from the same lede tree/config are the reliable route.
- **It all lands in the overlay.** APK copies up its lower DB files on first
  use — `/lib/apk/db/installed` (~241 KiB), `scripts.tar.gz` (~22 KiB),
  `/etc/apk/world` (~3.6 KiB) — then writes each installed file and
  `/lib/apk/packages/<pkg>.list` under `/overlay/upper`. A tiny `nano` install
  (78 KiB `.apk`, 148 KiB installed) adds ~0.4 MiB apparent through the DB
  copy-ups; after UBIFS compression it is smaller, but bigger binaries, fonts
  or kernel modules dominate quickly. The reference router had **8.4 MiB used
  of 36.6 MiB** with both proxies started (26+ MiB free); runtime packages
  compete with OpenClash rule/proxy providers, caches and configs for that
  budget.
- **Survives reboot, not sysupgrade.** Keep-settings replaces the rootfs and
  restores only `/etc/config/`, keys and the explicit keep list; runtime
  packages, their files and the APK DB are recreated from the new image. Build
  packages into `configs/ax6000.seed` for permanent changes.
- **Remote feeds are policy, not security.** The image copy of
  `/etc/apk/repositories.d/distfeeds.list` still exists in `/rom`; root can
  write URLs back and run `apk update`. That is deliberately unsupported: feed
  snapshots drift from the baked kernel/ABI. Check overlay use with
  `df -h /overlay` and `du -xhd1 /overlay/upper | sort -n | tail`.

## Maintenance

- **Update firmware:** run the workflow again. It follows lede master and feed
  heads and creates a release if the build passes.
- **If master is broken:** find the last green lede commit and rerun with
  `lede_ref=<commit>`. Feeds stay current; if they also drift, use the feed
  revisions from the last good release's `sources.lock`.
- **Bump mihomo, sing-box or a dashboard:** see [Pin a new mihomo, sing-box or dashboard version](#pin-a-new-mihomo-sing-box-or-dashboard-version).
- **Upstream drifted (CI failed in a patch or `verify-precompile.sh`):** the
  log names the changed file/assumption. Update the corresponding patch/verifier
  and re-run; do not bypass it with a flash from an older image. In particular,
  OpenClash's `default_dashboard`/download options, the package version check
  (`EXPECTED_OC_VERSION`), momo's default dashboard path/URL/LuCI presets and
  its Update/Open Dashboard rpcd contract are pinned contracts: if upstream
  switches its default dashboard or changes that wiring, the run fails before
  compile and asks for review (see [Build](#build)).
- **Change packages or kernel options:** edit `configs/ax6000.seed`; the
  verifiers fail on missing/forbidden symbols. Runtime `.apk` installs are only
  for experiments; see [Runtime APK installs and overlay budget](#runtime-apk-installs-and-overlay-budget).
- **Known-good rollback:** keep the last release image and its `sources.lock`.
- **Host-tools race:** lede's `tools/Makefile` doesn't declare that the
  CMake-based `dwarves` host tool depends on `cmake`, so a clean parallel build
  can intermittently fail with `CMake Error: Could not find CMAKE_ROOT`. The
  workflow runs `scripts/patch-lede-tools.sh` to add the missing dependency;
  it is idempotent and skips if upstream fixes it. This is an upstream bug, not
  an image-config problem.

## Troubleshooting

- **Proxy says `NOT RUNNING`:** check the app's own log (OpenClash → Overview →
  Start Log, or Momo → Log → App Log / Core Log); for Momo TUN profiles ensure
  `dns-in` and `tun-in` tags match Momo → Core settings and `auto_route` is
  `false`.
- **Momo TUN core runs and logs refresh, but no sites load:** check
  `/var/log/momo/app.log` for `Check` / `Test` / `TUN device is online` /
  `Hijack successful`, and `netstat -lntup | grep 5553` — it must not show
  `127.0.0.1:5553` (see step 2 above: `dns-in` needs `"listen": "::"` and an
  `inbound: dns-in -> hijack-dns` rule). `nft list chain inet momo
  lan_dns_hijack` / `lan_tun` counters should move while browsing; a silent
  hijack (`Hijack failed`) or `tun0` timeout leaves the core running with no
  rules. Start momo from **Services → Proxy Switch** so flow offload is off and
  OpenClash is stopped.
- **5 GHz stays at 80/20 MHz:** `logread | grep wifi-width`; check
  `iw reg get` and `iw phy`; the channel must be a fixed 1..100 for 160 MHz.
- **A Wi-Fi width change rolls back:** apply from a wired client; LuCI's
  checked apply has a 90 s rollback window.
- **BBR not active:** `sysctl net.ipv4.tcp_congestion_control`; the firewall
  `tcpcca` option must be `bbr` too.
- **Fastpath state looks wrong:** `nft list ruleset | grep -A4 flowtable`
  (should be present only with the proxy Off) and `dmesg | grep -iE 'ppe|wed'`;
  re-run Proxy Switch to reconcile.
- **Overlay jumped by ~28 MiB after the first proxy start:** unpatched
  OpenClash copied the baked core into the overlay (see above). Current builds
  replace that chown with a no-op. On an old flash: switch the proxy Off,
  apply the fix from `scripts/patch-openclash-init.sh` to
  `/etc/init.d/openclash`, remove
  `/overlay/upper/etc/openclash/core/clash_meta` and reboot (or do a
  keep-settings sysupgrade).
- **Update Dashboard in Momo or OpenClash errors / does nothing:** intentional
  in current images — both dashboards are baked read-only, Momo's update fails
  writing `/rom` (`momo.mixin.external_control_ui_path=/rom/usr/share/momo/ui`),
  and OpenClash's update script exits read-only (`external-ui=/rom/usr/share/openclash/ui`).
  Bump `METACUBEXD_VERSION`/`METACUBEXD_SHA256` or
  `YACD_META_COMMIT`/`YACD_META_SHA256` and rebuild to update. If the overlay
  grows by several MiB under `/overlay/upper/usr/share/openclash/ui` or
  `/overlay/upper/etc/momo/run/ui`, an old image or a bypassed patch let a
  dashboard copy up; reflash the fixed image.
- **OpenClash shows a missing/blank panel after upgrading from an old image:**
  a keep-settings upgrade preserves `/etc/config/openclash`; an old
  `default_dashboard=zashboard` is migrated to `metacubexd` by
  `zzz-dashboard-defaults`. Check with
  `uci -q get openclash.config.default_dashboard` and
  `ls /rom/usr/share/openclash/ui`; if an old image's config still says
  `zashboard`, set it to `metacubexd` and restart OpenClash (or reflash the
  current image). The old zashboard UI is intentionally not baked.
- **Momo dashboard says "Clash API has not been configured":** the image does
  not set `momo.mixin.external_control_api_listen`; set **API Listen** (e.g.
  `0.0.0.0:9090`) in Momo → Mixin → External Control Config or in the selected
  profile. Yacd-meta uses the YACD preset / `gh-pages` URL; its
  Update Dashboard button still cannot write `/rom`.
- **`apk` says the feed list is empty / `apk update` fails:** expected;
  `99-zz-immutable-apk` truncates `distfeeds.list`. Local installs still work:
  `apk add --no-network /tmp/pkg.apk` (see [Runtime APK installs and overlay budget](#runtime-apk-installs-and-overlay-budget)).
- **`apk add` says `unable to select packages`:** a dependency is not in the
  image. Put the dependency `.apk`s on `/tmp` and pass them all in one
  `apk add --no-network /tmp/pkg.apk /tmp/libdep.apk`. `UNTRUSTED signature`
  means the package is not signed by a key in `/etc/apk/keys`; use
  `--allow-untrusted` only for a package you built/trust.
- **`apk` warns a non-repository package is “lost on next reboot”:** that check
  is for a tmpfs root; on this overlay/UBIFS image the install persists. Use
  `--force-non-repository` only on throwaway tmpfs roots. Do not enable an APK
  cache under `/var/cache/apk` (`/var` is tmpfs here); keep local `.apk` files
  on `/tmp` and remove them after install.
- **Build fails:** read `build.log`; patch/verifier scripts print the file and
  assumption they expected. A `verify-precompile` failure is in
  `verify-precompile.log` and happens before compile/download; `sysupgrade -T`
  rejection means a profile mismatch.

## Local build

The GitHub workflow is the authoritative recipe. A rough manual build uses the
same repo files:

1. From the repo root: clone lede to `openwrt/`, run
   `scripts/patch-lede-tools.sh openwrt` and
   `scripts/patch-default-settings.sh openwrt`, copy `files/.` to
   `openwrt/files/` and `configs/feeds.conf` to `openwrt/feeds.conf`.
2. From `openwrt/`: `./scripts/feeds update -a`;
   `../scripts/patch-momo-makefile.sh`; `./scripts/feeds update -i &&
   ./scripts/feeds install -a`; `../scripts/patch-openclash-init.sh`;
   `../scripts/patch-openclash-dashboard.sh`; `../scripts/patch-momo-dashboard.sh`.
3. From `openwrt/`: bake the `mihomo` and static musl `sing-box` cores the same
   way the workflow does, then bake the dashboards with the command below
   (pins below).
4. From `openwrt/`: `cp ../configs/ax6000.seed .config && make defconfig`,
   `../scripts/verify-config.sh .config`, `../scripts/verify-precompile.sh .`,
   then `make download`, `make -j$(nproc)` and
   `../scripts/verify-manifest.sh bin/targets/mediatek/filogic`.

Host packages are listed in the workflow's “Install build dependencies” step.
On a small VM use fewer jobs to avoid OOM during Ruby/host builds.

The baked dashboards are fetched with the same pins as the workflow:

```sh
METACUBEXD_VERSION=v1.280.2 \
METACUBEXD_SHA256=feeae9a2fbd9fe63cb7ce9aafc009e4ddfc2fb51fedbb552848d827c4caec565 \
	scripts/bake-openclash-dashboard.sh openwrt

YACD_META_COMMIT=bb3e67021893ed91362770c43f8aa812429aa384 \
YACD_META_SHA256=2b7bb77fd67461194c9cff93eaaeba5eef17b2097627a02244c82fa7905022c7 \
	scripts/bake-momo-dashboard.sh openwrt
```

## Sources

coolsnowwolf/lede, coolsnowwolf/luci, coolsnowwolf/packages,
nikkinikki-org/OpenWrt-momo, SagerNet/sing-box, vernesong/OpenClash,
MetaCubeX/mihomo, MetaCubeX/metacubexd, MetaCubeX/Yacd-meta, openwrt/mt76.

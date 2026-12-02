# Redmi AX6000 — lede firmware build

Self-built lede firmware for the **Xiaomi Redmi AX6000** (MediaTek MT7986A,
128 MB NAND, 512 MB RAM), built by GitHub Actions from
[coolsnowwolf/lede](https://github.com/coolsnowwolf/lede) master with the
default kernel (6.18), firewall4/nftables and opkg.

The image is static: every package is baked into the read-only squashfs and
remote opkg feeds are cleared on first boot. To change packages, rebuild — do
not install at runtime.

Two proxy stacks are baked in, but **neither starts until you pick one**:

- **OpenClash + mihomo** (pinned core, see [Proxy](#proxy))
- **luci-app-ssr-plus + Xray** (VLESS/REALITY etc.)

Also baked in: `dnsmasq-full` (nftset/ipset, required by both proxies),
`bridger` (LAN bridge offload), `wpad-basic-mbedtls`, PPPoE, htpdate (no RTC),
zram-swap, Argon theme and zh-cn LuCI. The Proxy Switch page and its helper
are in `files/`.

## Bridger experiment status (test branch)

This branch exists to evaluate `bridger` with WED on this device. `master`
deliberately does not build bridger; it keeps the bridger-less image with only
the routed fastpath.

Current status: **not production-ready on this kernel.**

- The build succeeds with upstream master `8c0806b`, plus `libudebug` and the
  tc/flower/BPF modules.
- Offload does engage: on a fresh boot/first flow, a 1 GbE Wi-Fi↔NAS transfer
  leaves the CPU ~98% idle, and `bridger -d` logs
  `Add flow on wlan1: Success` / `Add flow on eth0: Success`.
- After the first connection between the same two MACs ends, later connections
  fall back to the software bridge (~25–30% system CPU), even though the
  filters remain installed and bridger reports no error. Direction is not the
  variable: the first flow after a clean start is fast, later flows are not,
  and a reboot restores one fast flow.
- Root cause: a known kernel/bridger interaction. On MT7986 with OpenWrt
  25.12-era `mtk_eth_soc` patches (before `pending-6.18/967-44`,
  [openwrt/openwrt@042f7034ea](https://github.com/openwrt/openwrt/commit/042f7034ea)),
  the PPE base L2 flow is retired when the first connection ends. The flower
  filter stays `in_hw`, but later connections never bind to the PPE again; the
  traffic stays in software until the flow has been idle for ~30 s.
  Upstream main has the kernel fix, the 25.12 branch does not yet
  ([backport PR #26484](https://github.com/openwrt/openwrt/pull/26484)).
- Upstream has a userspace workaround proposal in
  [nbd168/bridger#19](https://github.com/nbd168/bridger/pull/19): detect a
  stalled hardware counter and delete/re-add the offload filter.
- Decision: keep the experiment isolated in this branch and do not merge it
  into `master` until either the kernel fix is backported to the lede 6.18
  patch stack or PR #19 (or an equivalent stall-recovery patch) is validated
  on this image. Re-check upstream in a few months.

The `bridger-test` workflow is manual-only (`workflow_dispatch`) so
documentation commits do not trigger a rebuild.

## Design decisions

Short rationale for the non-obvious choices, so they are not regressed by
accident:

| Decision | Why |
|---|---|
| 5 GHz defaults to **HE160** (verified by the first-boot migration) | The radio is 160 MHz-capable; 160 MHz lets a 2x2 client saturate the 1 GbE ports. Stock lede always generates HE80 and LuCI only offers 160 on a fixed 1..100 channel. |
| 2.4 GHz defaults to **HE40 + `noscan`** | The generator hardcodes 20 MHz; the 4x4 radio can do 40 MHz. `noscan` forces it (hostapd otherwise drops to 20 MHz). |
| Width migration runs **after network/wifi is up**, then verifies the live AP width | At uci-defaults time the radio and regdb are not up, so `iw phy` shows no usable 5 GHz channel. Applying early silently leaves 80 MHz. The service reverts and retries once on failure, so 5 GHz can never be lost. |
| **Flow offload + PPE hardware offload + WED on by default; fastpath owned by Proxy Switch** | The routed fastpath bypasses netfilter, so it runs only while no proxy is active. Proxy Switch disables it (restarting the firewall, which flushes flows) before starting a proxy and re-enables it for Off. WED stays attached but only forwards offloaded flows, so it idles while the routed fastpath is off. |
| **`bridger` for bridged LAN traffic** | Without it, a 1 GbE Wi-Fi→NAS copy keeps the CPU partly busy (~30% system average on the 4x A53) because every frame is bridged in software. Bridger programs those flows into the PPE/WED via tc; it stays running in every proxy mode because proxies only intercept routed traffic, never bridged LAN↔LAN flows. |
| **BBR + fq** enabled | Improves TCP that the router terminates itself (proxy upstream legs, downloads, DNS/TCP). Forwarded NAT traffic and Wi-Fi airtime are unaffected. |
| `firewall.@defaults[0].tcpcca='bbr'` | lede's firewall4 patch re-applies `tcpcca` on every firewall start and ships `cubic`, which would silently override BBR at boot. |
| Remote opkg feeds disabled, signature check restored | Runtime packages can mismatch this kernel/ABI; the image is treated as immutable. Rebuild instead. |
| Proxy mode resets to **Off** on every new rootfs | Prevents a stale proxy from starting behind a firewall/DNS state that no longer matches. Re-select after an upgrade. |
| “Keep settings” preserves `/etc/config/`, not the baked OpenClash data | The 55 MiB core and geodata come from the new image; backing them up bloats the overlay and can fail the restore. |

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

Actions → **Build lede for Redmi AX6000** → **Run workflow**.

- The only input is `lede_ref` (default `master`); pin a full commit SHA for a
  rollback build. Feeds still come from current heads.
- The workflow verifies the host toolchain non-interactively, applies the
  patches in `scripts/` (lede host-tools ordering race, first-boot defaults,
  OpenClash core-chown guard, bridger version pin),
  bakes the pinned mihomo core, records the exact lede/feed/repo/mihomo
  revisions in `sources.lock`, and fails on missing/forbidden packages, an
  over-size image, or a mismatched sysupgrade `BOARD`.
- A successful run creates a GitHub Release with the sysupgrade image,
  manifest, `SHA256SUMS`, `sources.lock`, `diffconfig.txt` and the build log.
- Release tags and titles use the build date:
  `build-<date>-<run>-<attempt>` / `AX6000 firmware <date> <run>`; the
  sysupgrade image is stamped the same way,
  `...-sysupgrade-<date>.bin`. The workflow records the date once before
  compiling, so tag, title, image name and `SHA256SUMS` always agree.
- Artifacts are named `ax6000-firmware-<run>-<attempt>`.

`sources.lock` is a rollback record, not a forward-compatibility promise: a
later feed snapshot is still a fresh build.

## Flash and recovery

LuCI → System → Backup / Flash Firmware → upload the sysupgrade image.

- **Uncheck “Keep settings”** for the first flash or when changing firmware
  lineage; check it for a same-profile rebuild.
- Optionally validate first: `sysupgrade -T <image>`; if it rejects the image,
  do not flash it.
- “Keep settings” preserves the whole `/etc/config/` (network, wireless, DHCP,
  firewall, proxy nodes), the root password and SSH host keys, plus the
  OpenClash `config/`/`custom/`/`overwrite/` data. It intentionally resets the
  proxy mode to Off and re-applies the image defaults for flow
  offloading/packet steering.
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
stays out of the way whenever the routed fastpath flags are off.

`bridger` handles the other half: **bridged L2** flows between LAN ports, e.g.
a wireless client copying files from a wired NAS. It programs those flows into
the PPE/WED through tc, so the CPU stops bridging every frame. It stays
running in **every** proxy mode, because proxies only intercept *routed*
traffic (TPROXY/NAT prerouting) while bridger only sees frames the bridge
forwards between two ports; the two paths do not overlap.

lede still pins bridger from 2023-05-12; on **this test branch**
`scripts/patch-bridger-version.sh` moves it to the latest upstream master
(`8c0806b`, 2026-11-22, experiment). That includes the DSA offload fixes:
the old version can get a false "success" from the MT7531 switch without
installing a rule, leaving the flow on the CPU for its whole lifetime. The
exact commit is recorded in `sources.lock`. Master does not carry this pin or
the bridger package until the experiment is validated.

Private/local destinations are direct in both proxy stacks: OpenClash's rules
and ssr-plus' prerouting chain (in every mode, including Global) return for
`0.0.0.0/8`, `10.0.0.0/8`, `127.0.0.0/8`, `169.254.0.0/16`,
`172.16.0.0/12`, `192.168.0.0/16`, `224.0.0.0/4` and `240.0.0.0/4`. Even a
manually proxied private route would be routed traffic, not bridged, so
bridger still would not touch it.

Offloaded flows do not pass netfilter, so `nlbwmon` and firewall counters
undercount while a fastpath is on. Check the state with:

```sh
nft list ruleset | grep -A4 flowtable    # routed flowtable only when proxy is Off
dmesg | grep -iE 'ppe|wed'
pgrep bridger || echo 'bridger not running'
tc -s filter show dev br-lan ingress 2>/dev/null | head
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
the master control. The switch also owns the routed flow-offload fastpath:
manual toggles are fine, but run the switch again afterwards to reconcile.
Bridger and WED are not touched by the switch: they only offload bridged
LAN↔LAN flows and are safe to run alongside either proxy.

- **OpenClash / mihomo:** the core is baked read-only at
  `/etc/openclash/core/clash_meta` together with geodata and default providers.
  `small_flash_memory` must stay `0` (`99-router-defaults`), otherwise the init
  script moves the core/geodata to `/tmp` on every start and it disappears
  after a reboot. Do not use the in-app core upload/update buttons — the
  overlay cannot hold an extracted core; pin a new version and rebuild.
- **ssr-plus / Xray:** VLESS/REALITY is configured in the ssr-plus pages; only
  the `xray-core` binary is installed (no other engines). Two easy mistakes:
  select the node as **Global Server**, and keep its type `v2ray` (the importer
  writes `type 'v2ray'` + `v2ray_protocol`). Otherwise the panel stays at
  `NOT RUNNING` with no obvious error. If the generated config is empty,
  `rpcd`/`ubus` is the usual cause.

### Pin a new mihomo version

Edit `.github/workflows/openwrt-build.yml`:

```yaml
env:
  MIHOMO_VERSION: v1.19.34
  MIHOMO_SHA256: <sha256 of mihomo-linux-arm64-<version>.gz>
```

Then run the workflow. It downloads
`mihomo-linux-arm64-<version>.gz`, checks the SHA, verifies the ELF
architecture, bakes the core uncompressed and records the version in
`sources.lock`. Use a stable tag (no `Prerelease-Alpha`).

## Sysupgrade and overlay

With **Keep settings**:

- Preserved: all of `/etc/config/` (base-files directory conffile), so network,
  wireless, DHCP, firewall and proxy nodes survive; `/etc/shadow`,
  `/etc/passwd`, `/etc/group` and `/etc/dropbear/` keep the root password and
  SSH keys; `files/etc/sysupgrade.conf` adds the OpenClash `config/` (subscriptions),
  `custom/` and `overwrite/` data.
- Not preserved (recreated by the new image): the baked core/geodata,
  `/etc/uci-defaults/`, and `/etc/ssrplus/` (its list files are not edited
  here; Xray nodes live in `/etc/config/shadowsocksr`).
- The proxy mode is reset to Off by design.

Overlay notes:

- Baseline after a clean boot is ~1–3 MiB (generated configs, host keys,
  first-run package data).
- OpenClash's own writable data (subscriptions, downloaded rule/proxy
  providers, fake-IP history, cache) lives under `/etc/openclash/` by design
  and does count toward the overlay. After the first proxy start this is
  typically a few MiB.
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

Inspect the overlay:

```sh
df -h /overlay
du -xhd1 /overlay/upper 2>/dev/null | sort -n | tail
```

## Maintenance

- **Update firmware:** run the workflow again. It follows lede master and feed
  heads and creates a release if the build passes.
- **If master is broken:** find the last green lede commit and rerun with
  `lede_ref=<commit>`. Feeds stay current; if they also drift, use the feed
  revisions from the last good release's `sources.lock`.
- **Bump mihomo:** see [Pin a new mihomo version](#pin-a-new-mihomo-version).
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
- **Wi-Fi→wired LAN copy still costs CPU:** `pgrep bridger` only proves the
  daemon runs. Run it in debug mode while a transfer is active:
  `/etc/init.d/bridger stop; /usr/sbin/bridger -d >/tmp/bridger.log 2>&1 &`,
  then check `Add flow on ...` lines (errors, or a DSA switch "success" with no
  rule); restart the service afterwards. The bridger commit is in
  `sources.lock`; the current pin includes the DSA offload fix.
- **Overlay jumped by ~28 MiB after the first proxy start:** unpatched
  OpenClash copied the baked core into the overlay (see above). Current builds
  replace that chown with a no-op. On an old flash: switch the proxy Off,
  apply the fix from `scripts/patch-openclash-init.sh` to
  `/etc/init.d/openclash`, remove
  `/overlay/upper/etc/openclash/core/clash_meta` and reboot (or do a
  keep-settings sysupgrade).
- **Build fails:** read `build.log`; the parsers and patch scripts print the
  file/line they expected. `sysupgrade -T` rejection means a profile mismatch.

## Local build

The GitHub workflow is the authoritative recipe. A rough manual build uses the
same repo files: clone lede, run `scripts/patch-default-settings.sh` and
`scripts/patch-lede-tools.sh`, copy `files/` to `openwrt/files/`, update
feeds, bake the mihomo core the same way the workflow does, then
`make defconfig`, `make download`, `make -j$(nproc)` and
`scripts/verify-manifest.sh bin/targets/mediatek/filogic`. Host packages are
listed in the workflow's “Install build dependencies” step. On a small VM use
fewer jobs to avoid OOM during Go/Ruby builds.

## Sources

coolsnowwolf/lede, coolsnowwolf/luci, coolsnowwolf/packages,
fw876/helloworld, vernesong/OpenClash, MetaCubeX/mihomo, openwrt/mt76.
On the test branch, bridger is pinned to upstream master `8c0806b` by
`scripts/patch-bridger-version.sh` (recorded in `sources.lock`) instead of
lede's 2023 checkout.

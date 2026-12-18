#!/usr/bin/env bash
# Fail-fast pre-compile verification for the baked dashboards.
#
# Runs after feeds are installed/patched and the dashboard/cores are baked, but
# BEFORE make download/compile. It asserts the upstream contracts our dashboard
# patches rely on (so a feed/Makefile/logic change fails here instead of
# producing a flashable image with a silently broken/duplicated dashboard), and
# checks the patched scripts and baked assets. The post-build image contents
# are additionally checked by scripts/verify-manifest.sh.
#
# Usage: scripts/verify-precompile.sh [openwrt-tree]   (default: .)
set -euo pipefail

ROOT="${1:-.}"
FEEDS="$ROOT/feeds"
FILES="$ROOT/files"
[ -d "$FEEDS" ] || { echo "verify-precompile: $FEEDS not found (run after feeds install)" >&2; exit 1; }
[ -d "$FILES" ] || { echo "verify-precompile: $FILES not found (run after repository overlay)" >&2; exit 1; }

python3 - "$ROOT" <<'PY'
import os
import re
import sys

root = os.path.abspath(sys.argv[1])
feeds = os.path.join(root, "feeds")
files = os.path.join(root, "files")
errors = []


def err(msg):
    errors.append(msg)


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError as exc:
        err(f"cannot read {path}: {exc}")
        return ""


def walk_files(base):
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames if d != ".git")
        for name in sorted(filenames):
            yield os.path.join(dirpath, name)


def single_by_suffix(suffix, label, base=None, required=True):
    base = base or feeds
    matches = [p for p in walk_files(base) if p.replace(os.sep, "/").endswith(suffix)]
    if required and len(matches) != 1:
        shown = ", ".join(os.path.relpath(p, root) for p in matches[:8]) or "none"
        err(f"{label}: expected exactly one *{suffix} under feeds, found {len(matches)}: {shown}")
        return None
    if len(matches) > 1:
        shown = ", ".join(os.path.relpath(p, root) for p in matches[:8])
        err(f"{label}: ambiguous *{suffix} ({len(matches)} matches): {shown}")
        return None
    return matches[0] if matches else None


def require_file(path, label):
    if not os.path.isfile(path):
        err(f"{label}: missing {path}")
        return False
    return True


# ---------------------------------------------------------------------------
# OpenClash: baked dashboards, /rom external-ui, SAFE_PATHS, read-only updates
# ---------------------------------------------------------------------------
oc_yml = single_by_suffix(
    "/root/usr/share/openclash/yml_change.sh", "OpenClash", required=False
)
if oc_yml is None:
    err(
        "OpenClash: cannot locate luci-app-openclash feed "
        "(expected .../root/usr/share/openclash/yml_change.sh); "
        "feed layout changed, review patch-openclash-dashboard.sh"
    )
else:
    oc_pkg = oc_yml[: -len("/root/usr/share/openclash/yml_change.sh")]
    oc_rel = lambda p: os.path.relpath(p, oc_pkg)

    required = [
        "Makefile",
        "root/usr/share/openclash/yml_change.sh",
        "root/usr/share/openclash/openclash_download_dashboard.sh",
        "root/etc/init.d/openclash",
        "root/etc/uci-defaults/luci-openclash",
        "root/etc/config/openclash",
        "root/usr/share/openclash/ui/metacubexd/index.html",
        "root/usr/share/openclash/ui/zashboard/index.html",
    ]
    files_ok = True
    for rel in required:
        if not require_file(os.path.join(oc_pkg, rel), "OpenClash"):
            files_ok = False

    ctrl_candidates = [
        os.path.join(oc_pkg, rel)
        for rel in (
            "luasrc/controller/openclash.lua",
            "root/usr/lib/lua/luci/controller/openclash.lua",
        )
        if os.path.isfile(os.path.join(oc_pkg, rel))
    ]
    if len(ctrl_candidates) != 1:
        err(
            "OpenClash: expected exactly one controller file "
            "(luasrc/controller/openclash.lua), found "
            f"{len(ctrl_candidates)}; review patch-openclash-dashboard.sh"
        )
        oc_ctrl = None
    else:
        oc_ctrl = ctrl_candidates[0]

    # Makefile contract: root tree source/install + preinst/prerm-only copies.
    mk_path = os.path.join(oc_pkg, "Makefile")
    if files_ok:
        mk = read_text(mk_path)
        for needle in (
            "$(CP) $(CURDIR)/root $(PKG_BUILD_DIR)",
            "$(CP) $(PKG_BUILD_DIR)/root/* $(1)/",
        ):
            if needle not in mk:
                err(
                    "OpenClash Makefile no longer contains expected rootfs copy "
                    f"recipe `{needle}`; review UI install and baked dashboard paths"
                )

        yml = read_text(oc_yml)
        if "Value['external-ui'] = '/rom/usr/share/openclash/ui'" not in yml:
            err("OpenClash yml_change.sh: external-ui is not patched to /rom/usr/share/openclash/ui")
        if "Value['external-ui'] = '/usr/share/openclash/ui'" in yml:
            err("OpenClash yml_change.sh: unpatched external-ui assignment still present")
        if "external-ui-name" not in yml:
            err("OpenClash yml_change.sh: no longer sets external-ui-name; review dashboard selection")

        init = read_text(os.path.join(oc_pkg, "root/etc/init.d/openclash"))
        safe_new = "SAFE_PATHS=/usr/share/openclash:/rom/usr/share/openclash:/etc/ssl"
        if safe_new not in init:
            err("OpenClash init: SAFE_PATHS does not include /rom/usr/share/openclash (mihomo will reject the /rom external-ui path)")
        if "SAFE_PATHS=/usr/share/openclash:/etc/ssl" in init:
            err("OpenClash init: unpatched SAFE_PATHS still present")

        dl_path = os.path.join(oc_pkg, "root/usr/share/openclash/openclash_download_dashboard.sh")
        dl = read_text(dl_path)
        if "baked dashboards: read-only /rom" not in dl:
            err("OpenClash update script: read-only guard marker missing")
        if "is baked read-only in this image; rebuild the firmware to update." not in dl:
            err("OpenClash update script: read-only guard message missing (update button may write to the overlay)")
        unpacks = re.findall(r'UNPACK_FILE_DIR="([^"]+)"', dl)
        if len(unpacks) < 4:
            err(
                "OpenClash update script: expected >=4 UNPACK_FILE_DIR entries "
                f"(dashboard/yacd/zashboard/metacubexd), found {len(unpacks)}"
            )
        for value in unpacks:
            if not value.startswith("/rom/usr/share/openclash/ui/"):
                err(f"OpenClash update script: UNPACK_FILE_DIR is not read-only /rom: {value}")
        for name in ("dashboard", "yacd", "zashboard", "metacubexd"):
            if f'UNPACK_FILE_DIR="/rom/usr/share/openclash/ui/{name}/"' not in dl:
                err(f"OpenClash update script: no /rom UNPACK_FILE_DIR for {name}")

        if oc_ctrl:
            ctrl = read_text(oc_ctrl)
            if re.search(r"(?<!/rom)/usr/share/openclash/ui", ctrl):
                err("OpenClash controller: bare /usr/share/openclash/ui path remains (needs /rom prefix)")
            if "/rom/usr/share/openclash/ui" not in ctrl:
                err("OpenClash controller: no /rom/usr/share/openclash/ui path found")

        uci_defaults_path = os.path.join(oc_pkg, "root/etc/uci-defaults/luci-openclash")
        uci_defaults = read_text(uci_defaults_path)
        if re.search(r"(?<!/rom)/usr/share/openclash/ui", uci_defaults):
            err("OpenClash uci-defaults: bare /usr/share/openclash/ui path remains (restore/delete could copy up)")
        if "/rom/usr/share/openclash/ui" not in uci_defaults:
            err("OpenClash uci-defaults: no /rom/usr/share/openclash/ui path found")

        # Package default dashboard must be one of the baked dashboards. If
        # upstream changes default_dashboard to a new UI, bake it or override.
        cfg = read_text(os.path.join(oc_pkg, "root/etc/config/openclash"))
        m = re.search(r"^\s*option\s+['\"]?default_dashboard['\"]?\s+['\"]?([^'\"\s]+)", cfg, re.M)
        if not m:
            err("OpenClash package config: default_dashboard option not found; review baked dashboards")
        else:
            baked = set()
            ui_root = os.path.join(oc_pkg, "root/usr/share/openclash/ui")
            if os.path.isdir(ui_root):
                for name in sorted(os.listdir(ui_root)):
                    if os.path.isfile(os.path.join(ui_root, name, "index.html")):
                        baked.add(name)
            if m.group(1) not in baked:
                err(
                    f"OpenClash default_dashboard={m.group(1)!r} is not baked "
                    f"(baked: {', '.join(sorted(baked)) or 'none'}); bake it or override the default"
                )

        # Only one shell dashboard updater may exist; a new one means a new
        # update path that our guard would not cover.
        dash_sh = [
            p
            for p in walk_files(oc_pkg)
            if p.endswith(".sh") and "dashboard" in os.path.basename(p).lower()
        ]
        if len(dash_sh) != 1 or os.path.basename(dash_sh[0]) != "openclash_download_dashboard.sh":
            err(
                "OpenClash: expected exactly one dashboard shell updater "
                f"(openclash_download_dashboard.sh), found: "
                + ", ".join(oc_rel(p) for p in sorted(dash_sh))
            )

        # Only yml_change.sh may emit external-ui in shell code.
        ext_ui_sh = [
            p
            for p in walk_files(oc_pkg)
            if p.endswith(".sh") and "external-ui" in read_text(p)
        ]
        if [oc_rel(p) for p in ext_ui_sh] != ["root/usr/share/openclash/yml_change.sh"]:
            err(
                "OpenClash: unexpected shell files set external-ui: "
                + ", ".join(oc_rel(p) for p in sorted(ext_ui_sh))
            )

    # Strict bare-path scan: after patching, the only remaining bare
    # /usr/share/openclash/ui references may be Makefile's preinst/prerm copies
    # FROM the baked tree TO /tmp (they do not write the overlay). Any other
    # occurrence is unpatched or new upstream logic that could copy up UI files.
    bare = re.compile(r"(?<!/rom)/usr/share/openclash/ui")
    allowed_mk = re.compile(
        r'cp\s+-rf\s+"/usr/share/openclash/ui"\s+"/tmp/openclash_ui"'
    )
    allowed_count = 0
    bare_hits = []
    for path in walk_files(oc_pkg):
        text = read_text(path)
        for lineno, line in enumerate(text.splitlines(), 1):
            if line.lstrip().startswith("#"):
                continue
            if not bare.search(line):
                continue
            if os.path.basename(path) == "Makefile" and allowed_mk.search(line):
                allowed_count += 1
                continue
            bare_hits.append(f"{oc_rel(path)}:{lineno}: {line.strip()[:160]}")
    for hit in bare_hits:
        err("OpenClash unpatched / new bare /usr/share/openclash/ui reference: " + hit)

    if not errors:
        print(
            "verify-precompile: OpenClash OK "
            f"({oc_rel(oc_pkg)}; external-ui=/rom, SAFE_PATHS, read-only update guard, "
            f"baked metacubexd+zashboard; allowed Makefile preinst copies: {allowed_count})"
        )

# ---------------------------------------------------------------------------
# OpenWrt-momo: mixin option mapping, init invocation, config section, no
# conflicting baked path; plus our baked UI and UCI default.
# ---------------------------------------------------------------------------
momo_mk = single_by_suffix("/momo/momo/Makefile", "momo", required=False)
if momo_mk is None:
    err(
        "momo: cannot locate OpenWrt-momo package "
        "(expected feeds/momo/momo/Makefile); feed layout changed, review "
        "patch-momo-makefile.sh and dashboard setup"
    )
else:
    momo_dir = momo_mk[: -len("/Makefile")]
    momo_feed = os.path.dirname(momo_dir)

    momo_required = [
        "Makefile",
        "files/ucode/mixin.uc",
        "files/momo.init",
        "files/momo.conf",
        "files/scripts/include.sh",
        "files/uci-defaults/migrate.sh",
    ]
    momo_files_ok = True
    for rel in momo_required:
        if not require_file(os.path.join(momo_dir, rel), "momo"):
            momo_files_ok = False

    if momo_files_ok:
        mk = read_text(momo_mk)
        if "sing-box binary is baked into files/usr/bin/sing-box" not in mk:
            err("momo Makefile: +sing-box removal marker missing; run patch-momo-makefile.sh")
        for needle in (
            "mixin.uc $(1)/etc/momo/ucode/mixin.uc",
            "momo.conf $(1)/etc/config/momo",
            "momo.init $(1)/etc/init.d/momo",
        ):
            if needle not in mk:
                err(
                    "momo Makefile: expected install recipe changed; missing "
                    f"`{needle}` (mixin/config/init now live elsewhere; review baked dashboard path)"
                )

        mixin = read_text(os.path.join(momo_dir, "files/ucode/mixin.uc"))
        if not re.search(
            r"config\['experimental'\]\['clash_api'\]\['external_ui'\]\s*=\s*"
            r"uci\.get\(\s*['\"]momo['\"]\s*,\s*['\"]mixin['\"]\s*,\s*['\"]external_control_ui_path['\"]\s*\)",
            mixin,
        ):
            err(
                "momo mixin.uc: UCI option external_control_ui_path is no longer mapped to "
                "experimental.clash_api.external_ui; our /rom dashboard override would be ignored"
            )
        if not re.search(
            r"config\['experimental'\]\['clash_api'\]\['external_controller'\]\s*=\s*"
            r"uci\.get\(\s*['\"]momo['\"]\s*,\s*['\"]mixin['\"]\s*,\s*['\"]external_control_api_listen['\"]\s*\)",
            mixin,
        ):
            err(
                "momo mixin.uc: UCI option external_control_api_listen is no longer mapped to "
                "experimental.clash_api.external_controller; dashboard API may not match expectations"
            )
        if not re.search(
            r"save_profile\(\s*merge\(\s*profile\s*,\s*trim_all\(\s*config\s*\)\s*\)\s*\)",
            mixin,
        ):
            err(
                "momo mixin.uc: save_profile(merge(profile, trim_all(config))) changed; "
                "verify the mixin still overrides the profile's external_ui"
            )

        init = read_text(os.path.join(momo_dir, "files/momo.init"))
        if not re.search(r'ucode\s+-S\s+"?\$MIXIN_UC"?', init):
            err("momo init: no longer invokes ucode -S \"$MIXIN_UC\"")
        if not re.search(
            r'if \[ "\$core_only" = 0 \]; then\s*\n(?:[^\n]*\n){0,5}\s*ucode -S "\$MIXIN_UC"',
            init,
        ):
            err(
                "momo init: mixin invocation is no longer the expected `if [ \"$core_only\" = 0 ]` "
                "block; dashboard external_ui injection may be skipped or change"
            )
        include_sh = read_text(os.path.join(momo_dir, "files/scripts/include.sh"))
        if not re.search(r"MIXIN_UC=.*mixin\.uc", include_sh):
            err("momo include.sh: MIXIN_UC no longer points at mixin.uc")

        conf = read_text(os.path.join(momo_dir, "files/momo.conf"))
        if not re.search(r"^\s*config\s+mixin\s+['\"]?mixin['\"]?\s*$", conf, re.M):
            err("momo momo.conf: `config mixin 'mixin'` section missing")
        if not re.search(r"^\s*option\s+['\"]?external_control_ui_path['\"]?\s+", conf, re.M):
            err("momo momo.conf: option external_control_ui_path missing")

        # Only the expected files may know the option; a new writer could
        # override our /rom path at boot/upgrade.
        allowed_option_files = {
            "momo/files/ucode/mixin.uc",
            "momo/files/momo.conf",
            "momo/files/uci-defaults/migrate.sh",
            "luci-app-momo/htdocs/luci-static/resources/view/momo/mixin.js",
        }
        writers = []
        for path in walk_files(momo_feed):
            rel = os.path.relpath(path, momo_feed).replace(os.sep, "/")
            text = read_text(path)
            if "external_control_ui_path" not in text:
                continue
            if rel not in allowed_option_files:
                err(
                    f"momo: unexpected upstream reference to external_control_ui_path in {rel}; "
                    "review whether a new default writer overrides /rom/usr/share/momo/ui"
                )
            for lineno, line in enumerate(text.splitlines(), 1):
                if re.search(r"uci\s+(?:-q\s+)?set\s+momo\.mixin\.external_control_ui_path", line):
                    writers.append((rel, lineno, line.strip()))
                    if rel != "momo/files/uci-defaults/migrate.sh":
                        err(
                            f"momo: unexpected UCI writer at {rel}:{lineno}: {line.strip()[:160]}"
                        )
        migrate = read_text(os.path.join(momo_dir, "files/uci-defaults/migrate.sh"))
        if "uci set momo.mixin.external_control_ui_path" in migrate and not re.search(
            r'\[ -z "\$section_mixin" \]\s*&&\s*\{[^}]*uci set momo\.mixin\.external_control_ui_path',
            migrate,
            re.S,
        ):
            err(
                "momo migrate.sh: sets external_control_ui_path unconditionally; "
                "it could override 99-router-defaults on first boot"
            )

        # Upstream must not start shipping its own /usr/share/momo tree: it would
        # conflict with (or replace) our baked UI path.
        for path in walk_files(momo_feed):
            text = read_text(path)
            if "/usr/share/momo" in text:
                err(
                    "momo: upstream now references /usr/share/momo "
                    f"({os.path.relpath(path, momo_feed)}); our baked path/layout needs review"
                )

    if not any(e.startswith("momo") for e in errors):
        print(
            f"verify-precompile: momo OK ({os.path.relpath(momo_dir, root)}; mixin mapping, "
            "core_only mixin invocation, config section, no conflicting writer/path)"
        )

# ---------------------------------------------------------------------------
# Baked assets and repository overlay defaults
# ---------------------------------------------------------------------------
ui_dir = os.path.join(files, "usr/share/momo/ui")
ui_index = os.path.join(ui_dir, "index.html")
ui_assets = os.path.join(ui_dir, "assets")
if not os.path.isfile(ui_index) or os.path.getsize(ui_index) < 100:
    err(
        "baked momo dashboard missing: files/usr/share/momo/ui/index.html "
        "(run scripts/bake-momo-dashboard.sh)"
    )
else:
    js_count = 0
    if os.path.isdir(ui_assets):
        js_count = sum(
            1
            for n in os.listdir(ui_assets)
            if n.endswith(".js") and os.path.isfile(os.path.join(ui_assets, n))
        )
    if js_count < 1:
        err("baked momo dashboard has no files/usr/share/momo/ui/assets/*.js")
    else:
        total = sum(1 for _ in walk_files(ui_dir))
        print(
            f"verify-precompile: baked momo UI OK (index + {js_count} JS asset(s), "
            f"{total} files, {os.path.getsize(ui_index)}-byte index)"
        )

router_defaults_path = os.path.join(files, "etc/uci-defaults/99-router-defaults")
if not os.path.isfile(router_defaults_path):
    err("repo overlay: files/etc/uci-defaults/99-router-defaults missing")
else:
    rd = read_text(router_defaults_path)
    for needle in (
        "momo.mixin.external_control_ui_path='/rom/usr/share/momo/ui'",
        "/rom/usr/share/momo/ui/index.html",
        "rm -rf /etc/momo/run/ui",
        "openclash.config.small_flash_memory='0'",
    ):
        if needle not in rd:
            err(f"repo overlay: 99-router-defaults missing `{needle}`")

apk_defaults_path = os.path.join(files, "etc/uci-defaults/99-zz-immutable-apk")
if not os.path.isfile(apk_defaults_path):
    err("repo overlay: files/etc/uci-defaults/99-zz-immutable-apk missing")
else:
    ad = read_text(apk_defaults_path)
    if not re.search(r":\s*>\s*/etc/apk/repositories\.d/distfeeds\.list", ad):
        err(
            "repo overlay: 99-zz-immutable-apk no longer truncates "
            "/etc/apk/repositories.d/distfeeds.list (remote feed policy changed)"
        )

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
if errors:
    for msg in errors:
        print(f"verify-precompile: ERROR: {msg}", file=sys.stderr)
    print(f"verify-precompile: FAILED ({len(errors)} error(s))", file=sys.stderr)
    sys.exit(1)

print("verify-precompile: OK")
PY

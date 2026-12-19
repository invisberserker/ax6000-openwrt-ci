#!/usr/bin/env bash
# Fail-fast pre-compile verification for the Classic (OpenClash + SSR-Plus) build.
#
# Runs after feeds are patched and the mihomo core is baked, but BEFORE
# make download/compile. It asserts the fallback's upstream and overlay
# contracts (OpenClash init core-chown patch, upstream-bundled default
# dashboard, baked core, APK feed-clear/overlay guards), so upstream drift or a
# skipped patch fails here instead of producing a broken image.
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


def config_option_values(text, option):
    return re.findall(
        r"^\s*option\s+['\"]?" + re.escape(option) + r"['\"]?\s+['\"]?([^'\"\s]+)",
        text,
        re.M,
    )


# ---------------------------------------------------------------------------
# OpenClash package: init core-chown patch and upstream dashboard bundle.
# ---------------------------------------------------------------------------
inits = [
    p
    for p in walk_files(feeds)
    if p.replace(os.sep, "/").endswith("/root/etc/init.d/openclash")
    and "openclash" in p.lower()
]
init_path = None
if len(inits) != 1:
    err(
        "OpenClash: expected exactly one luci-app-openclash init script under feeds "
        f"(found {len(inits)}: {inits}); review patch-openclash-init.sh"
    )
else:
    init_path = inits[0]
    oc_pkg = init_path[: -len("/root/etc/init.d/openclash")]
    oc_rel = lambda p: os.path.relpath(p, oc_pkg)

    required = [
        "Makefile",
        "root/etc/init.d/openclash",
        "root/etc/config/openclash",
        "root/usr/share/openclash/yml_change.sh",
    ]
    files_ok = True
    for rel in required:
        if not os.path.isfile(os.path.join(oc_pkg, rel)):
            err(f"OpenClash: missing {rel} in {oc_rel(oc_pkg)}; review dashboard/core wiring")
            files_ok = False

    ui_root = os.path.join(oc_pkg, "root/usr/share/openclash/ui")
    if not os.path.isdir(ui_root):
        err("OpenClash: root/usr/share/openclash/ui directory missing; review bundled dashboard layout")
        files_ok = False

    if files_ok:
        mk = read_text(os.path.join(oc_pkg, "Makefile"))
        for needle in (
            "$(CP) $(CURDIR)/root $(PKG_BUILD_DIR)",
            "$(CP) $(PKG_BUILD_DIR)/root/* $(1)/",
        ):
            if needle not in mk:
                err(
                    "OpenClash Makefile no longer contains expected rootfs copy "
                    f"recipe `{needle}`; review init/config/dashboard install paths"
                )

        init = read_text(init_path)
        for needle in (
            'CLASH="/etc/openclash/clash"',
            "core is root-owned in squashfs",
        ):
            if needle not in init:
                err(
                    f"OpenClash init: missing `{needle}` (run patch-openclash-init.sh; "
                    "without the no-op chown the baked core copies into the overlay)"
                )
        if re.search(r'(?m)^ {3}chown root:root "\$CLASH"\s*$', init):
            err("OpenClash init: unconditional `chown root:root \"$CLASH\"` still present; run patch-openclash-init.sh")

        cfg = read_text(os.path.join(oc_pkg, "root/etc/config/openclash"))
        defaults = config_option_values(cfg, "default_dashboard")
        if len(defaults) != 1 or not defaults[0]:
            err(
                "OpenClash package config: expected exactly one default_dashboard option; "
                "review upstream dashboard selection"
            )
        else:
            default_dashboard = defaults[0]
            candidates = [
                name
                for name in sorted(os.listdir(ui_root))
                if os.path.isfile(os.path.join(ui_root, name, "index.html"))
            ]
            idx = os.path.join(ui_root, default_dashboard, "index.html")
            if default_dashboard not in candidates or not os.path.isfile(idx) or os.path.getsize(idx) < 100:
                err(
                    f"OpenClash default_dashboard={default_dashboard!r} has no bundled "
                    f"ui/{default_dashboard}/index.html (bundled: {', '.join(candidates) or 'none'}); "
                    "upstream switched default/bundle, review fallback dashboard behavior"
                )
            else:
                print(
                    f"verify-precompile: OpenClash default dashboard OK "
                    f"(default={default_dashboard}; bundled: {', '.join(candidates)})"
                )

        yml = read_text(os.path.join(oc_pkg, "root/usr/share/openclash/yml_change.sh"))
        for needle in (
            "Value['external-ui-name'] = default_dashboard",
            "Value['external-ui'] = '/usr/share/openclash/ui'",
        ):
            if needle not in yml:
                err(
                    f"OpenClash yml_change.sh: expected `{needle}` changed; "
                    "review fallback dashboard wiring (it intentionally keeps the upstream writable UI)"
                )

# ---------------------------------------------------------------------------
# Baked mihomo core (staged in files/ by the workflow before this check).
# ---------------------------------------------------------------------------
core_path = os.path.join(files, "etc/openclash/core/clash_meta")
if not os.path.isfile(core_path):
    err("baked mihomo core missing: files/etc/openclash/core/clash_meta (run the Bake mihomo step)")
else:
    core_size = os.path.getsize(core_path)
    with open(core_path, "rb") as fh:
        magic = fh.read(4)
    if core_size < 1_000_000:
        err(f"baked mihomo core is unexpectedly small: {core_size} bytes")
    elif magic != b"\x7fELF":
        err("baked mihomo core is not an ELF binary")
    elif not os.access(core_path, os.X_OK):
        err("baked mihomo core is not executable (want 0755)")
    else:
        print(f"verify-precompile: baked mihomo core OK ({core_size} bytes, executable ELF)")

# ---------------------------------------------------------------------------
# Repository overlay guards (stronger than the upstream defaults).
# ---------------------------------------------------------------------------
router_defaults = os.path.join(files, "etc/uci-defaults/99-router-defaults")
if not os.path.isfile(router_defaults):
    err("repo overlay: files/etc/uci-defaults/99-router-defaults missing")
else:
    text = read_text(router_defaults)
    if "openclash.config.small_flash_memory='0'" not in text:
        err("repo overlay: 99-router-defaults missing openclash.config.small_flash_memory='0'")

apk_defaults = os.path.join(files, "etc/uci-defaults/99-zz-immutable-apk")
if not os.path.isfile(apk_defaults):
    err("repo overlay: files/etc/uci-defaults/99-zz-immutable-apk missing")
elif not re.search(r":\s*>\s*/etc/apk/repositories\.d/distfeeds\.list", read_text(apk_defaults)):
    err("repo overlay: 99-zz-immutable-apk no longer truncates /etc/apk/repositories.d/distfeeds.list")

keep_script = os.path.join(files, "etc/uci-defaults/zzz-openclash-keep")
if not os.path.isfile(keep_script):
    err("repo overlay: files/etc/uci-defaults/zzz-openclash-keep missing")
else:
    text = read_text(keep_script)
    for needle in (
        "/etc/openclash/config/",
        "/etc/openclash/custom/",
        "/etc/openclash/overwrite/",
    ):
        if needle not in text:
            err(f"repo overlay: zzz-openclash-keep missing `{needle}` (keep-settings would back up the 55 MiB core/geodata)")
    if re.search(r'(?m)^/etc/openclash/\s*$', text):
        err("repo overlay: zzz-openclash-keep keeps all of /etc/openclash/ (includes the baked core/geodata)")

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

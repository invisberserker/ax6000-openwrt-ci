#!/usr/bin/env bash
# Fail-fast pre-compile verification for the baked dashboards.
#
# Runs after feeds are installed/patched and the dashboards/cores are baked, but
# BEFORE make download/compile. It asserts the upstream contracts our dashboard
# patches rely on (so a feed/Makefile/logic change fails here instead of
# producing a flashable image with a silently broken/duplicated/wrong dashboard),
# and checks the patched scripts and baked assets. The post-build image contents
# are additionally checked by scripts/verify-manifest.sh.
#
# Usage: scripts/verify-precompile.sh [openwrt-tree]   (default: .)
set -euo pipefail

ROOT="${1:-.}"
FEEDS="$ROOT/feeds"
FILES="$ROOT/files"
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
GUARD_CHECK="$SCRIPT_DIR/check-openclash-guard.py"
[ -d "$FEEDS" ] || { echo "verify-precompile: $FEEDS not found (run after feeds install)" >&2; exit 1; }
[ -d "$FILES" ] || { echo "verify-precompile: $FILES not found (run after repository overlay)" >&2; exit 1; }
[ -f "$GUARD_CHECK" ] || { echo "verify-precompile: missing helper $GUARD_CHECK" >&2; exit 1; }

python3 - "$ROOT" "$GUARD_CHECK" <<'PY'
import importlib.util
import hashlib
import os
import re
import stat
import struct
import sys

sys.dont_write_bytecode = True

root = os.path.abspath(sys.argv[1])
feeds = os.path.join(root, "feeds")
files = os.path.join(root, "files")
errors = []

_guard_spec = importlib.util.spec_from_file_location("openclash_guard", sys.argv[2])
if _guard_spec is None or _guard_spec.loader is None:
    raise SystemExit(f"verify-precompile: cannot load helper {sys.argv[2]}")
guard = importlib.util.module_from_spec(_guard_spec)
_guard_spec.loader.exec_module(guard)

# Expected upstream/contract values. When an upstream release legitimately
# changes one of these, update the value deliberately (and re-check the patch
# scripts/README) instead of letting the image silently change dashboard.
# The OpenClash package version is read from its Makefile at build time and
# reported (also recorded in sources.lock); it is not pinned here. Structural
# checks below — patch anchors, init guard, dashboard wiring, defaults — are
# what fail fast when upstream drifts.
EXPECTED_OC_DEFAULT = "metacubexd"
EXPECTED_MOMO_UI_PATH = "/rom/usr/share/momo/ui"
EXPECTED_OC_UI_PATH = "/rom/usr/share/openclash/ui"
EXPECTED_YACD_URL = "https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip"

# Upstream OpenClash dashboard option contract (download script + yml_change.sh).
OC_DOWNLOAD_OPTIONS = [
    ("dashboard", "Dashboard", None,
     "https://codeload.github.com/ayanamist/clash-dashboard/zip/refs/heads/gh-pages",
     "clash-dashboard-gh-pages"),
    ("dashboard", "Dashboard", "Meta",
     "https://codeload.github.com/MetaCubeX/Razord-meta/zip/refs/heads/gh-pages",
     "Razord-meta-gh-pages"),
    ("yacd", "Yacd", None,
     "https://codeload.github.com/haishanh/yacd/zip/refs/heads/gh-pages",
     "yacd-gh-pages"),
    ("yacd", "Yacd", "Meta",
     "https://codeload.github.com/MetaCubeX/Yacd-meta/zip/refs/heads/gh-pages",
     "Yacd-meta-gh-pages"),
    ("zashboard", "Zashboard", None,
     "https://codeload.github.com/Zephyruso/zashboard/zip/refs/heads/gh-pages-cdn-fonts",
     "zashboard-gh-pages-cdn-fonts"),
    ("metacubexd", "Metacubexd", None,
     "https://codeload.github.com/MetaCubeX/metacubexd/zip/refs/heads/gh-pages",
     "metacubexd-gh-pages"),
]
OC_YML_URLS = [o[3] for o in OC_DOWNLOAD_OPTIONS]
OC_ALLOWED_DEFAULT_WRITERS = {
    "root/etc/config/openclash",
    "root/usr/share/openclash/yml_change.sh",
    "root/www/luci-static/resources/openclash/js/status.js",
    "luasrc/controller/openclash.lua",
    "luasrc/view/openclash/switch_dashboard.htm",
    "root/www/luci-static/resources/openclash/js/switch_dashboard.js",
}

# Upstream momo dashboard option contract (pre-patch defaults are asserted by
# patch-momo-dashboard.sh; these are the post-patch expected values).
MOMO_PRESETS = [
    ("https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip", "MetaCubeXD"),
    (EXPECTED_YACD_URL, "YACD"),
    ("https://github.com/MetaCubeX/Razord-meta/archive/refs/heads/gh-pages.zip", "Razord"),
]
MOMO_ALLOWED_UI_OPTION_FILES = {
    "momo/files/ucode/mixin.uc",
    "momo/files/momo.conf",
    "momo/files/uci-defaults/migrate.sh",
    "luci-app-momo/htdocs/luci-static/resources/view/momo/mixin.js",
}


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


def check_ui_refs(ui_dir, index_text, label):
    """Every relative src/href in index.html must resolve to a file in the baked UI."""
    for ref in re.findall(r'(?:src|href)="([^"]+)"', index_text):
        if ref.startswith(("http://", "https://", "//", "data:", "#")):
            continue
        if ref.startswith("/"):
            err(f"{label}: index.html uses root-absolute asset reference {ref!r}")
            continue
        clean = ref.split("#", 1)[0].split("?", 1)[0]
        if not clean:
            continue
        if not os.path.isfile(os.path.join(ui_dir, clean)):
            err(f"{label}: index.html references missing asset {ref!r}")


def config_option_values(text, option):
    return re.findall(
        r"^\s*option\s+['\"]?" + re.escape(option) + r"['\"]?\s+['\"]?([^'\"\s]+)",
        text,
        re.M,
    )


def read_pin(path):
    data = {}
    if not os.path.isfile(path):
        return data
    for line in read_text(path).splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            data[key.strip()] = value.strip()
    return data


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_staged_core(name, pin_name, core_rel, version_pattern, expected_url, static=False):
    """Validate a core pin file and the staged binary against it."""
    pin_path = os.path.join(root, pin_name)
    pin = read_pin(pin_path)
    if not pin:
        err(f"{name}: pin file missing: {pin_name} (run the bake step)")
        return
    ver = pin.get("version", "")
    archive_sha = pin.get("sha256", "")
    binary_sha = pin.get("binary_sha256", "")
    url = pin.get("url", "")
    if not re.fullmatch(version_pattern, ver):
        err(f"{pin_name}: invalid version {ver!r}")
    if not re.fullmatch(r"[0-9a-f]{64}", archive_sha):
        err(f"{pin_name}: invalid archive sha256 {archive_sha!r}")
    if not re.fullmatch(r"[0-9a-f]{64}", binary_sha):
        err(f"{pin_name}: invalid binary_sha256 {binary_sha!r}")
    if ver:
        want_url = expected_url(ver)
        if url != want_url:
            err(f"{pin_name}: unexpected url {url!r} (want {want_url!r})")
    core_path = os.path.join(files, core_rel)
    if os.path.islink(core_path) or not os.path.isfile(core_path):
        err(f"{name}: baked core missing or not a regular file: files/{core_rel} (run the bake step)")
        return
    core_stat = os.lstat(core_path)
    core_size = core_stat.st_size
    core_mode = stat.S_IMODE(core_stat.st_mode)
    with open(core_path, "rb") as fh:
        header = fh.read(64)
    if not stat.S_ISREG(core_stat.st_mode):
        err(f"{name}: baked core is not a regular file")
    elif core_size < 1_000_000:
        err(f"{name}: baked core is unexpectedly small: {core_size} bytes")
    elif len(header) < 64 or header[:4] != b"\x7fELF":
        err(f"{name}: baked core is not an ELF binary")
    elif header[4] != 2 or header[5] != 1:
        err(f"{name}: baked core is not a 64-bit little-endian ELF")
    elif struct.unpack_from("<H", header, 16)[0] != 2:
        err(f"{name}: baked core is not an executable ELF (want ET_EXEC)")
    elif struct.unpack_from("<H", header, 18)[0] != 183:
        err(f"{name}: baked core is not an ARM aarch64 ELF")
    elif core_mode != 0o755:
        err(f"{name}: baked core mode is {core_mode:04o} (want 0755)")
    elif core_stat.st_uid != os.geteuid() or core_stat.st_gid != os.getegid():
        err(
            f"{name}: staged core owner is {core_stat.st_uid}:{core_stat.st_gid} "
            f"(want build user {os.geteuid()}:{os.getegid()})"
        )
    else:
        actual_sha = sha256_file(core_path)
        if binary_sha and actual_sha != binary_sha:
            err(f"{name}: staged core sha256 {actual_sha} != {pin_name} binary_sha256 {binary_sha}")
        elif static and core_has_pt_interp(core_path):
            err(f"{name}: baked core is dynamically linked (has PT_INTERP; want static)")
        else:
            print(
                f"verify-precompile: baked {name} core OK ({core_size} bytes, ELF, "
                f"mode 0755, pin {ver}, sha256 {actual_sha})"
            )


def core_has_pt_interp(path):
    """True when an ELF64 LE binary has a PT_INTERP program header (dynamic)."""
    with open(path, "rb") as fh:
        header = fh.read(64)
        if len(header) < 64:
            return True
        phoff = struct.unpack_from("<Q", header, 32)[0]
        phentsize = struct.unpack_from("<H", header, 54)[0]
        phnum = struct.unpack_from("<H", header, 56)[0]
        if phentsize < 4:
            return True
        for i in range(phnum):
            fh.seek(phoff + i * phentsize)
            entry = fh.read(4)
            if len(entry) == 4 and struct.unpack("<I", entry)[0] == 3:
                return True
    return False


# ---------------------------------------------------------------------------
# OpenClash: baked MetaCubeXD at /rom/usr/share/openclash/ui/metacubexd,
# zashboard removed, read-only update/delete paths, drift guards.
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
        "root/www/luci-static/resources/openclash/js/guide.js",
        "root/www/luci-static/resources/openclash/js/status.js",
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

    settings_candidates = [
        os.path.join(oc_pkg, rel)
        for rel in (
            "luasrc/model/cbi/openclash/settings.lua",
            "root/usr/lib/lua/luci/model/cbi/openclash/settings.lua",
        )
        if os.path.isfile(os.path.join(oc_pkg, rel))
    ]
    if len(settings_candidates) != 1:
        err(
            "OpenClash: expected exactly one settings file "
            "(luasrc/model/cbi/openclash/settings.lua), found "
            f"{len(settings_candidates)}; review patch-openclash-dashboard.sh"
        )
        oc_settings = None
    else:
        oc_settings = settings_candidates[0]

    # Feed-bundled dashboard snapshots must be gone: only the baked
    # MetaCubeXD under files/usr/share/openclash/ui/metacubexd is served.
    feed_ui = os.path.join(oc_pkg, "root/usr/share/openclash/ui")
    if os.path.exists(feed_ui):
        err(
            "OpenClash feed still bundles a UI tree at root/usr/share/openclash/ui; "
            "patch-openclash-dashboard.sh must remove it (baked UI is in files/)"
        )
    for path in walk_files(oc_pkg):
        rel = oc_rel(path)
        if rel.startswith("root/usr/share/openclash/") and os.path.basename(path) == "index.html":
            err(f"OpenClash feed still ships a dashboard index.html: {rel}")

    oc_version = "unknown"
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
        ver = re.search(r"^PKG_VERSION:=(\S+)\s*$", mk, re.M)
        if not ver:
            err("OpenClash Makefile: PKG_VERSION not found; review dashboard wiring")
        else:
            oc_version = ver.group(1)

        yml = read_text(oc_yml)
        if f"Value['external-ui'] = '{EXPECTED_OC_UI_PATH}'" not in yml:
            err(f"OpenClash yml_change.sh: external-ui is not patched to {EXPECTED_OC_UI_PATH}")
        if "Value['external-ui'] = '/usr/share/openclash/ui'" in yml:
            err("OpenClash yml_change.sh: unpatched external-ui assignment still present")
        if "Value['external-ui-name'] = default_dashboard" not in yml:
            err("OpenClash yml_change.sh: external-ui-name is not default_dashboard; review dashboard selection")
        for needle in (
            'default_dashboard=$(uci_get_config "default_dashboard" || echo "metacubexd")',
            'yacd_type=$(uci_get_config "yacd_type" || echo "Official")',
            'dashboard_type=$(uci_get_config "dashboard_type" || echo "Official")',
            "case default_dashboard",
        ):
            if needle not in yml:
                err(f"OpenClash yml_change.sh: missing expected dashboard selection contract: {needle!r}")
        for branch in ("dashboard", "yacd", "metacubexd", "zashboard"):
            if f"when '{branch}'" not in yml:
                err(f"OpenClash yml_change.sh: missing `when '{branch}'` branch; review dashboard sources")
        for url in OC_YML_URLS:
            if f"'{url}'" not in yml:
                err(f"OpenClash yml_change.sh: expected external-ui-url changed/missing: {url}")

        init = read_text(os.path.join(oc_pkg, "root/etc/init.d/openclash"))
        safe_new = "SAFE_PATHS=/usr/share/openclash:/rom/usr/share/openclash:/etc/ssl"
        if safe_new not in init:
            err("OpenClash init: SAFE_PATHS does not include /rom/usr/share/openclash (mihomo will reject the /rom external-ui path)")
        if "SAFE_PATHS=/usr/share/openclash:/etc/ssl" in init:
            err("OpenClash init: unpatched SAFE_PATHS still present")
        # Exact guard allowlist: accepts only the known legacy ($CLASH) or new
        # ($meta_core_path) guarded blocks plus the patched no-op marker;
        # rejects weakened guards, unguarded chmod/chown, alternate syntax,
        # extra core writes and path/fallback drift.
        init_guard_errors = guard.check_init_text(init, "OpenClash init")
        errors.extend(init_guard_errors)
        if not init_guard_errors:
            print(f"verify-precompile: OpenClash init guard OK ({guard.describe_init_text(init)})")

        dl_path = os.path.join(oc_pkg, "root/usr/share/openclash/openclash_download_dashboard.sh")
        dl = read_text(dl_path)
        if "baked dashboards: read-only /rom" not in dl:
            err("OpenClash update script: read-only guard marker missing")
        if "is baked read-only in this image; rebuild the firmware to update." not in dl:
            err("OpenClash update script: read-only guard message missing (update button may write to the overlay)")
        guard_pos = dl.find("baked dashboards: read-only /rom")
        lock_call = dl.find("\n   set_lock\n")
        download_path_pos = dl.find("\n   DASH_NAME=")
        if guard_pos < 0 or lock_call < 0 or download_path_pos < 0:
            err("OpenClash update script: guard/lock/download anchors not found (expected guard before set_lock and DASH_NAME)")
        elif not (guard_pos < lock_call and guard_pos < download_path_pos):
            err("OpenClash update script: read-only guard is not before set_lock/DASH_NAME (update could download)")
        elif "exit 1" not in dl[guard_pos : guard_pos + 800]:
            err("OpenClash update script: read-only guard does not exit 1")

        unpacks = re.findall(r'UNPACK_FILE_DIR="([^"]+)"', dl)
        if len(unpacks) != 4:
            err(
                "OpenClash update script: expected exactly 4 UNPACK_FILE_DIR entries "
                f"(dashboard/yacd/zashboard/metacubexd), found {len(unpacks)}; review dashboard option changes"
            )
        for value in unpacks:
            if not value.startswith(EXPECTED_OC_UI_PATH + "/"):
                err(f"OpenClash update script: UNPACK_FILE_DIR is not read-only /rom: {value}")
        for name in ("dashboard", "yacd", "zashboard", "metacubexd"):
            if f'UNPACK_FILE_DIR="{EXPECTED_OC_UI_PATH}/{name}/"' not in dl:
                err(f"OpenClash update script: no /rom UNPACK_FILE_DIR for {name}")
        for _dir, _name, _type, url, prefix in OC_DOWNLOAD_OPTIONS:
            if f'DOWNLOAD_PATH="{url}"' not in dl:
                err(f"OpenClash update script: download URL changed/missing: {url}")
            if f'FILE_PATH_INCLUDE="{prefix}"' not in dl:
                err(f"OpenClash update script: zip root prefix changed/missing: {prefix}")
        for name in ("Dashboard", "Yacd", "Zashboard"):
            if f'DASH_NAME" == "{name}"' not in dl:
                err(f"OpenClash update script: expected dashboard option branch for {name} is missing")
        if 'metacubexd-gh-pages' not in dl:
            err("OpenClash update script: implicit metacubexd branch missing; review dashboard option set")

        if oc_ctrl:
            ctrl = read_text(oc_ctrl)
            if re.search(r"(?<!/rom)/usr/share/openclash/ui", ctrl):
                err("OpenClash controller: bare /usr/share/openclash/ui path remains (needs /rom prefix)")
            if "/rom/usr/share/openclash/ui" not in ctrl:
                err("OpenClash controller: no /rom/usr/share/openclash/ui path found")
            for fn in (
                "action_dashboard_type",
                "action_default_dashboard",
                "action_switch_dashboard",
                "action_delete_dashboard",
            ):
                if f"function {fn}(" not in ctrl:
                    err(f"OpenClash controller: {fn} missing; review dashboard wiring")
            if '"Metacubexd"' not in ctrl:
                err("OpenClash controller: default_dashboard whitelist no longer includes Metacubexd")
            if f'metacubexd = fs.isdirectory("{EXPECTED_OC_UI_PATH}/metacubexd")' not in ctrl:
                err("OpenClash controller: metacubexd existence check is not on /rom")

        uci_defaults_path = os.path.join(oc_pkg, "root/etc/uci-defaults/luci-openclash")
        uci_defaults = read_text(uci_defaults_path)
        if re.search(r"(?<!/rom)/usr/share/openclash/ui", uci_defaults):
            err("OpenClash uci-defaults: bare /usr/share/openclash/ui path remains (restore/delete could copy up)")
        if "/rom/usr/share/openclash/ui" not in uci_defaults:
            err("OpenClash uci-defaults: no /rom/usr/share/openclash/ui path found")

        # Package default must be exactly the baked MetaCubeXD; an upstream
        # switch to another dashboard (even a still-baked one) must fail here.
        cfg = read_text(os.path.join(oc_pkg, "root/etc/config/openclash"))
        for opt, expected in (
            ("default_dashboard", EXPECTED_OC_DEFAULT),
            ("dashboard_type", "Official"),
            ("yacd_type", "Meta"),
        ):
            vals = config_option_values(cfg, opt)
            if len(vals) != 1:
                err(f"OpenClash package config: expected exactly one `option {opt}`; found {len(vals)}")
            elif vals[0] != expected:
                err(
                    f"OpenClash package config {opt}={vals[0]!r} (expected {expected!r}); "
                    "upstream default changed, review dashboard/migration"
                )
        # coolsnowwolf default preserved after migrating to upstream master:
        # exactly one `option china_ip_route '1'` under `config openclash 'config'`.
        cfg_guard_errors = guard.check_config_text(cfg, "OpenClash package config")
        errors.extend(cfg_guard_errors)
        if not cfg_guard_errors:
            print("verify-precompile: OpenClash package config china_ip_route '1' OK")

        # Only the expected shell updater and external-ui setter may exist.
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

        # Guard against a new dashboard/default writer outside the known files.
        for path in walk_files(oc_pkg):
            rel = oc_rel(path)
            text = read_text(path)
            if "default_dashboard" in text and rel not in OC_ALLOWED_DEFAULT_WRITERS:
                err(
                    f"OpenClash: unexpected file references default_dashboard: {rel}; "
                    "review whether a new default/writer can override the baked dashboard"
                )
            if re.search(r"(?:uci:set|uci\s+set)[^\n]*default_dashboard", text) and rel not in (
                "luasrc/controller/openclash.lua",
                "root/usr/lib/lua/luci/controller/openclash.lua",
            ):
                err(f"OpenClash: unexpected default_dashboard UCI writer in {rel}")

        # Guide/status/settings must no longer steer users to zashboard.
        guide = read_text(os.path.join(oc_pkg, "root/www/luci-static/resources/openclash/js/guide.js"))
        if "Zashboard is the recommended one" in guide:
            err("OpenClash guide.js: still recommends zashboard; run patch-openclash-dashboard.sh")
        if "MetaCubeXD is the recommended one" not in guide:
            err("OpenClash guide.js: expected MetaCubeXD recommendation not found")

        status = read_text(os.path.join(oc_pkg, "root/www/luci-static/resources/openclash/js/status.js"))
        if "/ui/zashboard/" in status:
            err("OpenClash status.js: /ui/zashboard/ fallback still present; run patch-openclash-dashboard.sh")
        if status.count("/ui/metacubexd/#/") != 2:
            err(
                "OpenClash status.js: expected two /ui/metacubexd/#/ Copy Address fallbacks, "
                f"found {status.count('/ui/metacubexd/#/')}"
            )

        if oc_settings:
            settings = read_text(oc_settings)
            if "Update Zashboard Version" in settings or 'DummyValue, "Zashboard"' in settings:
                err("OpenClash settings.lua: Zashboard settings row still present; run patch-openclash-dashboard.sh")
            if 'DummyValue, "Metacubexd"' not in settings:
                err("OpenClash settings.lua: Metacubexd settings row missing")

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

    if not any(e.startswith("OpenClash") for e in errors):
        print(
            "verify-precompile: OpenClash OK "
            f"({oc_rel(oc_pkg)}; version {oc_version}; default={EXPECTED_OC_DEFAULT}; "
            f"baked MetaCubeXD from files/, no bundled feed UI; allowed Makefile preinst copies: {allowed_count})"
        )

# ---------------------------------------------------------------------------
# OpenWrt-momo: baked Yacd-meta at /rom/usr/share/momo/ui, patched defaults,
# mixin/init/LuCI/rpcd contracts, no conflicting writer/path.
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
        "files/ucode/include.uc",
        "files/momo.init",
        "files/momo.conf",
        "files/scripts/include.sh",
        "files/uci-defaults/migrate.sh",
        "files/uci-defaults/init.sh",
    ]
    momo_files_ok = True
    for rel in momo_required:
        if not require_file(os.path.join(momo_dir, rel), "momo"):
            momo_files_ok = False

    luci_app = os.path.join(momo_feed, "luci-app-momo")
    luci_required = [
        "htdocs/luci-static/resources/view/momo/mixin.js",
        "htdocs/luci-static/resources/view/momo/app.js",
        "htdocs/luci-static/resources/tools/momo.js",
        "root/usr/share/rpcd/ucode/luci.momo",
        "root/usr/share/rpcd/acl.d/luci-app-momo.json",
    ]
    for rel in luci_required:
        require_file(os.path.join(luci_app, rel), "momo")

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
        mapping_checks = (
            (
                "external_control_ui_path",
                "external_ui",
                "momo mixin.uc: UCI option external_control_ui_path is no longer mapped to "
                "experimental.clash_api.external_ui; our /rom dashboard override would be ignored",
            ),
            (
                "external_control_ui_download_url",
                "external_ui_download_url",
                "momo mixin.uc: UCI option external_control_ui_download_url is no longer mapped to "
                "experimental.clash_api.external_ui_download_url; the update URL contract changed",
            ),
            (
                "external_control_api_listen",
                "external_controller",
                "momo mixin.uc: UCI option external_control_api_listen is no longer mapped to "
                "experimental.clash_api.external_controller; dashboard API may not match expectations",
            ),
            (
                "external_control_api_secret",
                "secret",
                "momo mixin.uc: UCI option external_control_api_secret is no longer mapped to "
                "experimental.clash_api.secret; dashboard auth may break",
            ),
        )
        for uci_opt, yaml_key, message in mapping_checks:
            if not re.search(
                r"config\['experimental'\]\['clash_api'\]\['" + re.escape(yaml_key) + r"'\]\s*=\s*"
                r"uci\.get\(\s*['\"]momo['\"]\s*,\s*['\"]mixin['\"]\s*,\s*['\"]" + re.escape(uci_opt) + r"['\"]\s*\)",
                mixin,
            ):
                err(message)
        if not re.search(
            r"save_profile\(\s*merge\(\s*profile\s*,\s*trim_all\(\s*config\s*\)\s*\)\s*\)",
            mixin,
        ):
            err(
                "momo mixin.uc: save_profile(merge(profile, trim_all(config))) changed; "
                "verify the mixin still overrides the profile's external_ui"
            )
        # A new dashboard/service-api mapping in mixin.uc would change the UI
        # wiring; keep the expected option set visible.
        if "service" in mixin.lower() or "dashboard" in mixin.lower():
            err("momo mixin.uc: unexpected service/dashboard mapping; review first-party dashboard wiring")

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
        if not re.search(r"-D\s+\"?\$RUN_DIR\"?", init):
            err("momo init: sing-box is no longer started with -D $RUN_DIR; relative UI paths would resolve differently")
        include_sh = read_text(os.path.join(momo_dir, "files/scripts/include.sh"))
        if not re.search(r"MIXIN_UC=.*mixin\.uc", include_sh):
            err("momo include.sh: MIXIN_UC no longer points at mixin.uc")
        if 'HOME_DIR="/etc/momo"' not in include_sh or 'RUN_DIR="$HOME_DIR/run"' not in include_sh:
            err("momo include.sh: HOME_DIR/RUN_DIR no longer resolve to /etc/momo/run")

        conf = read_text(os.path.join(momo_dir, "files/momo.conf"))
        if not re.search(r"^\s*config\s+mixin\s+['\"]?mixin['\"]?\s*$", conf, re.M):
            err("momo momo.conf: `config mixin 'mixin'` section missing")
        if not re.search(r"^\s*option\s+['\"]?core_only['\"]?\s+['\"]?0['\"]?\s*$", conf, re.M):
            err("momo momo.conf: core_only no longer defaults to 0; mixin/UI overrides would be skipped")
        for opt, expected in (
            ("external_control_ui_path", EXPECTED_MOMO_UI_PATH),
            ("external_control_ui_download_url", EXPECTED_YACD_URL),
        ):
            vals = config_option_values(conf, opt)
            if len(vals) != 1:
                err(f"momo momo.conf: expected exactly one `option {opt}`; found {len(vals)}")
            elif vals[0] != expected:
                err(
                    f"momo momo.conf: {opt}={vals[0]!r} (expected {expected!r}); "
                    "upstream default changed or patch-momo-dashboard.sh did not run"
                )
        if "Zephyruso/zashboard" in conf:
            err("momo momo.conf: zashboard update URL still present; run patch-momo-dashboard.sh")

        migrate = read_text(os.path.join(momo_dir, "files/uci-defaults/migrate.sh"))
        for opt, expected in (
            ("external_control_ui_path", EXPECTED_MOMO_UI_PATH),
            ("external_control_ui_download_url", EXPECTED_YACD_URL),
        ):
            if not re.search(
                r"^\s*uci set momo\.mixin\." + re.escape(opt) + r"='" + re.escape(expected) + r"'\s*$",
                migrate,
                re.M,
            ):
                err(f"momo migrate.sh: missing expected default `uci set momo.mixin.{opt}='{expected}'`")
        if "Zephyruso/zashboard" in migrate:
            err("momo migrate.sh: zashboard update URL still present; run patch-momo-dashboard.sh")
        if not re.search(
            r'\[ -z "\$section_mixin" \]\s*&&\s*\{[^}]*uci set momo\.mixin\.external_control_ui_path'
            r"[^}]*uci set momo\.mixin\.external_control_ui_download_url",
            migrate,
            re.S,
        ):
            err(
                "momo migrate.sh: default UI path/URL are not inside the guarded "
                "`[ -z \"$section_mixin\" ] && { ... }` block"
            )

        # LuCI/rpcd update & open contracts (our read-only behaviour depends on them).
        mixin_js = read_text(os.path.join(luci_app, "htdocs/luci-static/resources/view/momo/mixin.js"))
        for opt in ("external_control_ui_path", "external_control_ui_download_url"):
            if f"'{opt}'" not in mixin_js:
                err(f"momo LuCI mixin.js: option {opt} missing; review dashboard settings UI")
        presets = re.findall(r"o\.value\('([^']+)',\s*'([^']*)'\)", mixin_js)
        if presets != MOMO_PRESETS:
            err(
                "momo LuCI mixin.js: dashboard preset list changed; expected "
                f"{MOMO_PRESETS}, found {presets}"
            )
        if "Zephyruso/zashboard" in mixin_js or "Zashboard" in mixin_js:
            err("momo LuCI mixin.js: Zashboard preset still present; run patch-momo-dashboard.sh")

        app_js = read_text(os.path.join(luci_app, "htdocs/luci-static/resources/view/momo/app.js"))
        for needle in ("momo.updateDashboard()", "momo.openDashboard()"):
            if needle not in app_js:
                err(f"momo LuCI app.js: dashboard button no longer calls {needle}")
        if "Update Dashboard" not in app_js or "Open Dashboard" not in app_js:
            err("momo LuCI app.js: Update Dashboard/Open Dashboard buttons missing")

        tools_js = read_text(os.path.join(luci_app, "htdocs/luci-static/resources/tools/momo.js"))
        if not re.search(
            r"updateDashboard:\s*function\s*\(\)\s*\{\s*return callMomoAPI\('POST',\s*'/upgrade/ui'\);",
            tools_js,
        ):
            err("momo tools/momo.js: updateDashboard no longer POSTs /upgrade/ui; Update Dashboard contract changed")
        if not re.search(r"openDashboard:\s*async function\s*\(\)", tools_js):
            err("momo tools/momo.js: openDashboard function missing")
        for needle in ("external_controller", "clash_api", "/ui/?${query}"):
            if needle not in tools_js:
                err(f"momo tools/momo.js: Open Dashboard contract missing {needle!r}")

        rpcd_path = os.path.join(luci_app, "root/usr/share/rpcd/ucode/luci.momo")
        rpcd = read_text(rpcd_path)
        import_match = re.search(
            r"import\s*\{([^}]*)\}\s*from\s*'/etc/momo/ucode/include\.uc'", rpcd
        )
        include_uc = read_text(os.path.join(momo_dir, "files/ucode/include.uc"))
        exports = set(re.findall(r"^export\s+function\s+([A-Za-z0-9_]+)", include_uc, re.M))
        if not import_match:
            err("momo rpcd luci.momo: import from /etc/momo/ucode/include.uc changed")
        else:
            imports = {
                name.strip()
                for name in import_match.group(1).split(",")
                if name.strip()
            }
            missing = sorted(imports - exports)
            if missing:
                err(
                    "momo rpcd luci.momo: imports not exported by include.uc: "
                    + ", ".join(missing)
                    + "; review the momo/luci-app-momo version coupling"
                )
        for needle in (
            "--oauth2-bearer",
            "external_controller",
            "secret",
            "api:",
        ):
            if needle not in rpcd:
                err(f"momo rpcd luci.momo: dashboard API contract missing {needle!r}")

        acl = read_text(os.path.join(luci_app, "root/usr/share/rpcd/acl.d/luci-app-momo.json"))
        if '"luci.momo"' not in acl:
            err("momo rpcd ACL: luci.momo method no longer granted")

        # Only the expected files may know the dashboard UCI options; new
        # writers/paths are drift that could override our /rom UI.
        for path in walk_files(momo_feed):
            rel = os.path.relpath(path, momo_feed).replace(os.sep, "/")
            text = read_text(path)
            if re.search(r"external_control_ui_[a-z_]+", text) and rel not in MOMO_ALLOWED_UI_OPTION_FILES:
                err(
                    f"momo: unexpected upstream reference to external_control_ui_* in {rel}; "
                    "review whether a new default writer overrides the baked dashboard"
                )
            for lineno, line in enumerate(text.splitlines(), 1):
                if re.search(r"uci\s+(?:-q\s+)?set\s+momo\.mixin\.external_control_ui_", line):
                    if rel != "momo/files/uci-defaults/migrate.sh":
                        err(
                            f"momo: unexpected UCI writer at {rel}:{lineno}: {line.strip()[:160]}"
                        )

        # Upstream must not start shipping its own /usr/share/momo tree: it would
        # conflict with (or replace) our baked UI path.
        for path in walk_files(momo_feed):
            text = read_text(path)
            if re.search(r"(?<!/rom)/usr/share/momo", text):
                err(
                    "momo: upstream now references /usr/share/momo "
                    f"({os.path.relpath(path, momo_feed)}); our baked path/layout needs review"
                )

    if not any(e.startswith("momo") for e in errors):
        print(
            f"verify-precompile: momo OK ({os.path.relpath(momo_dir, root)}; mixin mapping, "
            "core_only mixin invocation, Yacd-meta defaults/presets, LuCI/rpcd update+open contracts, "
            "no conflicting writer/path)"
        )

# ---------------------------------------------------------------------------
# Baked assets (files/) and repository overlay defaults
# ---------------------------------------------------------------------------
oc_ui_root = os.path.join(files, "usr/share/openclash/ui")
if not os.path.isdir(oc_ui_root):
    err(
        "baked OpenClash dashboard missing: files/usr/share/openclash/ui/metacubexd "
        "(run scripts/bake-openclash-dashboard.sh)"
    )
else:
    entries = sorted(os.listdir(oc_ui_root))
    if entries != [EXPECTED_OC_DEFAULT]:
        err(
            "baked OpenClash UI set is not exactly the expected MetaCubeXD slot "
            f"(expected [{EXPECTED_OC_DEFAULT!r}], found {entries}); zashboard must not be baked"
        )
    mc_dir = os.path.join(oc_ui_root, EXPECTED_OC_DEFAULT)
    mc_index = os.path.join(mc_dir, "index.html")
    mc_config = os.path.join(mc_dir, "config.js")
    mc_nuxt = os.path.join(mc_dir, "_nuxt")
    if not os.path.isfile(mc_index) or os.path.getsize(mc_index) < 100:
        err(f"baked OpenClash dashboard missing/empty: {os.path.relpath(mc_index, files)}")
    elif not os.path.isdir(mc_nuxt):
        err("baked OpenClash dashboard has no _nuxt/ assets (wrong UI/layout)")
    else:
        idx = read_text(mc_index)
        if "<title>MetaCubeXD</title>" not in idx:
            err("baked OpenClash dashboard index.html is not MetaCubeXD")
        ver = re.search(r'appVersion:"([0-9]+(?:\.[0-9]+)+)"', idx)
        if not ver:
            err("baked OpenClash dashboard index.html has no appVersion marker")
        mc_pin = read_pin(os.path.join(root, "metacubexd.pin"))
        if not mc_pin:
            err("baked OpenClash dashboard pin file missing: metacubexd.pin (run bake-openclash-dashboard.sh)")
        else:
            pin_ver = mc_pin.get("version", "")
            pin_sha = mc_pin.get("sha256", "")
            if not re.match(r"^v[0-9][0-9A-Za-z._-]*$", pin_ver):
                err(f"metacubexd.pin: invalid version {pin_ver!r}")
            if not re.match(r"^[0-9a-f]{64}$", pin_sha):
                err(f"metacubexd.pin: invalid sha256 {pin_sha!r}")
            if ver and pin_ver and ver.group(1) != pin_ver.lstrip("v"):
                err(
                    f"baked OpenClash dashboard appVersion {ver.group(1)} != metacubexd.pin version {pin_ver}"
                )
        if not os.path.isfile(mc_config):
            err("baked OpenClash dashboard missing config.js")
        if not re.search(r'(?:src|href)="\./_nuxt/', idx):
            err("baked OpenClash dashboard index.html does not reference ./_nuxt/ assets")
        check_ui_refs(mc_dir, idx, "baked OpenClash dashboard")
        js_count = sum(1 for n in os.listdir(mc_nuxt) if n.endswith(".js") and os.path.isfile(os.path.join(mc_nuxt, n)))
        css_count = sum(1 for n in os.listdir(mc_nuxt) if n.endswith(".css") and os.path.isfile(os.path.join(mc_nuxt, n)))
        fonts = sum(1 for p in walk_files(mc_dir) if p.endswith((".woff", ".woff2", ".ttf")))
        symlinks = [p for p in walk_files(mc_dir) if os.path.islink(p)]
        if js_count < 1 or css_count < 1:
            err(f"baked OpenClash dashboard assets incomplete (_nuxt: {js_count} JS, {css_count} CSS)")
        elif fonts < 1:
            err("baked OpenClash dashboard has no local fonts (expected self-contained UI)")
        elif symlinks:
            err("baked OpenClash dashboard contains symlinks")
        else:
            total = sum(1 for _ in walk_files(mc_dir))
            print(
                f"verify-precompile: baked OpenClash MetaCubeXD OK (index + {js_count} JS/{css_count} CSS, "
                f"{fonts} font files, {total} files, {os.path.getsize(mc_index)}-byte index)"
            )

momo_ui_dir = os.path.join(files, "usr/share/momo/ui")
momo_index = os.path.join(momo_ui_dir, "index.html")
momo_assets = os.path.join(momo_ui_dir, "assets")
if not os.path.isfile(momo_index) or os.path.getsize(momo_index) < 100:
    err(
        "baked momo dashboard missing: files/usr/share/momo/ui/index.html "
        "(run scripts/bake-momo-dashboard.sh)"
    )
else:
    idx = read_text(momo_index)
    if "<title>yacd</title>" not in idx or "Yet Another Clash Dashboard" not in idx:
        err("baked momo dashboard index.html is not Yacd-meta")
    if "zashboard" in idx.lower():
        err("baked momo dashboard appears to be zashboard, not Yacd-meta")
    ym_pin = read_pin(os.path.join(root, "yacd-meta.pin"))
    if not ym_pin:
        err("baked momo dashboard pin file missing: yacd-meta.pin (run bake-momo-dashboard.sh)")
    else:
        pin_ver = ym_pin.get("version", "")
        pin_commit = ym_pin.get("commit", "")
        pin_src = ym_pin.get("source_sha256", "")
        pin_bun = ym_pin.get("bun_version", "")
        pin_bundle = ym_pin.get("bundle_sha256", "")
        if not re.match(r"^v[0-9][0-9A-Za-z._-]*$", pin_ver):
            err(f"yacd-meta.pin: invalid version {pin_ver!r}")
        if not re.match(r"^[0-9a-fA-F]{40}$", pin_commit):
            err(f"yacd-meta.pin: invalid commit {pin_commit!r}")
        if not re.match(r"^[0-9a-f]{64}$", pin_src):
            err(f"yacd-meta.pin: invalid source_sha256 {pin_src!r}")
        if not pin_bun:
            err("yacd-meta.pin: missing bun_version")
        if not re.match(r"^[0-9a-f]{64}$", pin_bundle):
            err(f"yacd-meta.pin: invalid bundle_sha256 {pin_bundle!r}")
        js_text = "\n".join(read_text(p) for p in walk_files(momo_ui_dir) if p.endswith(".js"))
        if pin_ver and f"version:`{pin_ver.lstrip('v')}`" not in js_text:
            err(f"baked momo Yacd-meta JS does not report yacd-meta.pin version {pin_ver!r}")
    check_ui_refs(momo_ui_dir, idx, "baked momo dashboard")
    js_count = 0
    css_count = 0
    if os.path.isdir(momo_assets):
        js_count = sum(
            1
            for n in os.listdir(momo_assets)
            if n.endswith(".js") and os.path.isfile(os.path.join(momo_assets, n))
        )
        css_count = sum(
            1
            for n in os.listdir(momo_assets)
            if n.endswith(".css") and os.path.isfile(os.path.join(momo_assets, n))
        )
    fonts = sum(1 for p in walk_files(momo_ui_dir) if p.endswith((".woff", ".woff2", ".ttf")))
    symlinks = [p for p in walk_files(momo_ui_dir) if os.path.islink(p)]
    if js_count < 1 or css_count < 1:
        err("baked momo Yacd-meta dashboard has no assets/*.js|*.css")
    elif fonts < 1:
        err("baked momo Yacd-meta dashboard has no local fonts (expected self-contained UI)")
    elif symlinks:
        err("baked momo dashboard contains symlinks")
    else:
        total = sum(1 for _ in walk_files(momo_ui_dir))
        print(
            f"verify-precompile: baked momo Yacd-meta OK (index + {js_count} JS/{css_count} CSS, "
            f"{fonts} local font files, {total} files, {os.path.getsize(momo_index)}-byte index)"
        )

# Baked cores: staged in files/ by the bake scripts before this check. The
# staged file is runner-owned at this point (the squashfs becomes root:root
# under fakeroot), so exact ownership is asserted by verify-manifest while
# this gate checks pin fields, regular file, size, ELF magic, exact 0755 mode
# and the uncompressed binary SHA256 recorded in the pin.
check_staged_core(
    "mihomo",
    "mihomo.pin",
    "etc/openclash/core/clash_meta",
    r"v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)",
    lambda ver: f"https://github.com/MetaCubeX/mihomo/releases/download/{ver}/mihomo-linux-arm64-{ver}.gz",
)
check_staged_core(
    "sing-box",
    "sing-box.pin",
    "usr/bin/sing-box",
    r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)",
    lambda ver: (
        f"https://github.com/SagerNet/sing-box/releases/download/v{ver}/"
        f"sing-box-{ver}-linux-arm64-musl.tar.gz"
    ),
    static=True,
)

router_defaults_path = os.path.join(files, "etc/uci-defaults/99-router-defaults")
if not os.path.isfile(router_defaults_path):
    err("repo overlay: files/etc/uci-defaults/99-router-defaults missing")
else:
    rd = read_text(router_defaults_path)
    for needle in (
        "openclash.config.small_flash_memory='0'",
        "root:x:0:0:root:/root:/bin/ash",
        "root:x:0:0:root:/root:/bin/bash",
        "/bin/bash",
    ):
        if needle not in rd:
            err(f"repo overlay: 99-router-defaults missing `{needle}`")
    if "momo.mixin.external_control_ui_path" in rd or "/rom/usr/share/momo/ui" in rd:
        err("repo overlay: 99-router-defaults still sets momo dashboard defaults; move them to zzz-dashboard-defaults")

base_passwd_path = os.path.join(root, "package/base-files/files/etc/passwd")
base_shells_path = os.path.join(root, "package/base-files/files/etc/shells")
if not os.path.isfile(base_passwd_path):
    err("base-files: package/base-files/files/etc/passwd missing")
else:
    bp = read_text(base_passwd_path)
    if not re.search(r"^root:[^:]*:0:0:[^:]*:[^:]*:/bin/bash$", bp, re.M):
        err("base-files passwd: root login shell is not /bin/bash (run patch-default-settings.sh)")
    if re.search(r"^root:[^:]*:0:0:[^:]*:[^:]*:/bin/ash$", bp, re.M):
        err("base-files passwd: old /bin/ash root login shell still present")
if not os.path.isfile(base_shells_path):
    err("base-files: package/base-files/files/etc/shells missing")
elif "/bin/bash" not in [line.strip() for line in read_text(base_shells_path).splitlines()]:
    err("base-files shells: /bin/bash missing (bash login shell would be rejected)")

dashboard_defaults_path = os.path.join(files, "etc/uci-defaults/zzz-dashboard-defaults")
if not os.path.isfile(dashboard_defaults_path):
    err("repo overlay: files/etc/uci-defaults/zzz-dashboard-defaults missing")
else:
    dd = read_text(dashboard_defaults_path)
    for needle in (
        "uci -q get openclash.config >/dev/null 2>&1 || uci -q set openclash.config='openclash'",
        "uci -q set openclash.config.default_dashboard='metacubexd'",
        "/rom/usr/share/openclash/ui/metacubexd/index.html",
        "uci -q get momo.mixin >/dev/null 2>&1 || uci -q set momo.mixin='mixin'",
        f"uci -q set momo.mixin.external_control_ui_path='{EXPECTED_MOMO_UI_PATH}'",
        f"uci -q set momo.mixin.external_control_ui_download_url='{EXPECTED_YACD_URL}'",
        "/rom/usr/share/momo/ui/index.html",
        "rm -rf /etc/momo/run/ui",
    ):
        if needle not in dd:
            err(f"repo overlay: zzz-dashboard-defaults missing `{needle}`")
    # Must run after package defaults (luci-openclash, 99_migrate_momo) so a
    # keep-settings restore or migration cannot overwrite the dashboard values.
    for earlier in ("99_migrate_momo", "luci-openclash", "99-router-defaults"):
        if not ("zzz-dashboard-defaults" > earlier):
            err(f"repo overlay: zzz-dashboard-defaults does not sort after {earlier}")

keep_script_path = os.path.join(files, "etc/uci-defaults/zzz-openclash-keep")
if not os.path.isfile(keep_script_path):
    err("repo overlay: files/etc/uci-defaults/zzz-openclash-keep missing")
else:
    ks = read_text(keep_script_path)
    for needle in (
        "/etc/openclash/config/",
        "/etc/openclash/custom/",
        "/etc/openclash/overwrite/",
    ):
        if needle not in ks:
            err(
                f"repo overlay: zzz-openclash-keep missing `{needle}` "
                "(keep-settings would back up the baked core/geodata)"
            )
    if re.search(r'(?m)^/etc/openclash/\s*$', ks):
        err("repo overlay: zzz-openclash-keep keeps all of /etc/openclash/ (includes the baked core/geodata)")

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

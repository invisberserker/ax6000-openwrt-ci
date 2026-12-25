#!/usr/bin/env bash
# Fail-fast pre-compile verification for the baked OpenClash dashboard and core.
#
# Runs after feeds are installed/patched and the mihomo core/dashboard are
# baked, but BEFORE make download/compile. It asserts the upstream contracts our
# dashboard and core patches rely on (so a feed/Makefile/logic change fails here
# instead of producing a flashable image with a silently broken/duplicated/wrong
# dashboard), and checks the patched scripts and baked assets. The post-build
# image contents are additionally checked by scripts/verify-manifest.sh.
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
EXPECTED_OC_UI_PATH = "/rom/usr/share/openclash/ui"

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

# Baked mihomo core: staged in files/ by bake-mihomo-core.sh before this check.
# The staged file is runner-owned at this point (the squashfs becomes
# root:root under fakeroot), so exact ownership is asserted by verify-manifest
# while this gate checks pin fields, regular file, size, exact 0755 mode,
# AArch64/static ELF and the uncompressed binary SHA256 recorded in the pin.
check_staged_core(
    "mihomo",
    "mihomo.pin",
    "etc/openclash/core/clash_meta",
    r"v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)",
    lambda ver: f"https://github.com/MetaCubeX/mihomo/releases/download/{ver}/mihomo-linux-arm64-{ver}.gz",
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
        "uci -q commit openclash",
    ):
        if needle not in dd:
            err(f"repo overlay: zzz-dashboard-defaults missing `{needle}`")
    # Must run after package defaults (luci-openclash) so a keep-settings restore
    # cannot overwrite the dashboard value.
    for earlier in ("luci-openclash", "99-router-defaults"):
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

#!/usr/bin/env bash
# Make OpenClash serve only the pinned, baked MetaCubeXD build read-only from /rom,
# and remove the feed-bundled dashboard snapshots (including zashboard).
#
# OpenClash's mihomo serves the Clash-API dashboard from `external-ui`. Upstream
# sets that to /usr/share/openclash/ui (the writable merged overlay view), bundles
# old metacubexd + zashboard snapshots in the feed source tree, and its Update
# Dashboard button writes new frontend files to the same path. Since our image
# bakes a pinned MetaCubeXD in the squashfs instead, upstream's bundled copies are
# removed so only the pinned build is present. This patch makes that copy the only
# copy:
#   - root/usr/share/openclash/ui: remove the feed-bundled snapshots
#   - yml_change.sh: external-ui -> /rom/usr/share/openclash/ui (read-only lower)
#   - init.d/openclash: SAFE_PATHS includes /rom/usr/share/openclash so mihomo
#     accepts the external-ui path outside its working directory
#   - openclash_download_dashboard.sh: update button is a read-only no-op (paths
#     also point under /rom as a second line of defence)
#   - luci controller / uci-defaults: dashboard existence checks and delete /
#     restore paths use /rom, so no operation can create overlay whiteouts or
#     copy-ups under /usr/share/openclash/ui
#   - guide.js: recommend MetaCubeXD instead of the archived zashboard
#   - status.js: Copy Address fallback -> /ui/metacubexd/
#   - settings.lua: drop the "Update Zashboard Version" row
#
# Dashboard updates are image rebuilds (the pinned dashboard version/SHA256 are
# in the workflow env and recorded in sources.lock). Revert this commit to restore
# upstream behaviour.
#
# Idempotent; fails fast if the feed files' structure changes.
# Usage: scripts/patch-openclash-dashboard.sh [path-to-openwrt-tree]
set -euo pipefail

ROOT="${1:-.}"
FEEDS="$ROOT/feeds"
[ -d "$FEEDS" ] || { echo "patch-openclash-dashboard: $FEEDS not found" >&2; exit 1; }

python3 - "$FEEDS" <<'PY'
import os
import re
import shutil
import sys

feeds = sys.argv[1]

# Relative tails (after the feed directory) that identify each file. The LuCI
# controller lives in luasrc/ in the OpenClash package and is installed into
# /usr/lib/lua/luci/controller; accept either layout.
TARGETS = {
    "yml_change": ("/root/usr/share/openclash/yml_change.sh",),
    "download": ("/root/usr/share/openclash/openclash_download_dashboard.sh",),
    "init": ("/root/etc/init.d/openclash",),
    "controller": (
        "/luasrc/controller/openclash.lua",
        "/root/usr/lib/lua/luci/controller/openclash.lua",
    ),
    "uci_defaults": ("/root/etc/uci-defaults/luci-openclash",),
    "guide": ("/root/www/luci-static/resources/openclash/js/guide.js",),
    "status": ("/root/www/luci-static/resources/openclash/js/status.js",),
    "settings": (
        "/luasrc/model/cbi/openclash/settings.lua",
        "/root/usr/lib/lua/luci/model/cbi/openclash/settings.lua",
    ),
}

found = {key: [] for key in TARGETS}
for dirpath, _dirnames, filenames in os.walk(feeds):
    for name in filenames:
        path = os.path.join(dirpath, name).replace(os.sep, "/")
        low = path.lower()
        if "openclash" not in low:
            continue
        for key, tails in TARGETS.items():
            if any(path.endswith(tail) for tail in tails):
                found[key].append(path)

for key, paths in found.items():
    if len(paths) != 1:
        raise SystemExit(
            f"patch-openclash-dashboard: expected exactly one {key} file under {feeds}, found {len(paths)}: {paths}"
        )

paths = {key: paths[0] for key, paths in found.items()}
oc_pkg = paths["yml_change"][: -len("/root/usr/share/openclash/yml_change.sh")]
changed = []


def read(path):
    with open(path, "r", encoding="utf-8") as fh:
        return fh.read()


def write(path, text):
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)
    changed.append(path)


# 0. Remove the feed-bundled dashboard snapshots. Our pinned MetaCubeXD is baked
#    into files/usr/share/openclash/ui/metacubexd by bake-openclash-dashboard.sh.
ui_dir = os.path.join(oc_pkg, "root/usr/share/openclash/ui")
ui_existed = os.path.isdir(ui_dir)
if ui_existed:
    shutil.rmtree(ui_dir)
    changed.append(ui_dir)
if os.path.exists(ui_dir):
    raise SystemExit(f"patch-openclash-dashboard: failed to remove bundled UI tree {ui_dir}")

# 1. mihomo external-ui -> /rom lower.
path = paths["yml_change"]
text = read(path)
old = "Value['external-ui'] = '/usr/share/openclash/ui'"
new = "Value['external-ui'] = '/rom/usr/share/openclash/ui'"
if new not in text:
    if text.count(old) != 1:
        raise SystemExit(f"patch-openclash-dashboard: expected one {old!r} in {path}, found {text.count(old)}")
    text = text.replace(old, new, 1)
    write(path, text)
if old in text or new not in text:
    raise SystemExit(f"patch-openclash-dashboard: verification failed for yml_change external-ui in {path}")

# 2. mihomo SAFE_PATHS must include /rom/usr/share/openclash.
path = paths["init"]
text = read(path)
old = "SAFE_PATHS=/usr/share/openclash:/etc/ssl"
new = "SAFE_PATHS=/usr/share/openclash:/rom/usr/share/openclash:/etc/ssl"
if new not in text:
    if text.count(old) != 1:
        raise SystemExit(f"patch-openclash-dashboard: expected one {old!r} in {path}, found {text.count(old)}")
    text = text.replace(old, new, 1)
    write(path, text)
if old in text or new not in text:
    raise SystemExit(f"patch-openclash-dashboard: verification failed for SAFE_PATHS in {path}")

# 3. Update Dashboard button: read-only no-op + /rom targets.
path = paths["download"]
text = read(path)
marker = "baked dashboards: read-only /rom"
if marker not in text:
    anchor = ". /usr/share/openclash/uci.sh\n"
    if text.count(anchor) != 1:
        raise SystemExit(f"patch-openclash-dashboard: anchor not found once in {path}")
    guard = (
        "\n# " + marker + "\n"
        "# The dashboards are baked in the read-only squashfs and mihomo serves them from\n"
        "# /rom/usr/share/openclash/ui. A runtime update would copy a second multi-MiB\n"
        "# dashboard into the overlay; rebuild the image (bump the MetaCubeXD pin in the\n"
        "# workflow) to update dashboards instead.\n"
        'LOG_OUT "Control Panel【${1:-?} - ${2:-?}】is baked read-only in this image; rebuild the firmware to update."\n'
        "exit 1\n"
    )
    text = text.replace(anchor, anchor + guard, 1)
    write(path, text)
old_path = 'UNPACK_FILE_DIR="/usr/share/openclash/ui/'
new_path = 'UNPACK_FILE_DIR="/rom/usr/share/openclash/ui/'
if old_path in text:
    text = text.replace(old_path, new_path)
    write(path, text)
if marker not in text or old_path in text or text.count(new_path) < 4:
    raise SystemExit(f"patch-openclash-dashboard: verification failed for download/update script in {path}")

# 4. LuCI controller: existence checks, delete path and panels use /rom.
path = paths["controller"]
text = read(path)
bare = re.compile(r"(?<!/rom)/usr/share/openclash/ui")
if bare.search(text):
    text = bare.sub("/rom/usr/share/openclash/ui", text)
    write(path, text)
if bare.search(text) or "/rom/usr/share/openclash/ui" not in text:
    raise SystemExit(f"patch-openclash-dashboard: verification failed for controller paths in {path}")

# 5. First-boot restore of a dashboard archive must not copy into the overlay.
path = paths["uci_defaults"]
text = read(path)
if bare.search(text):
    text = bare.sub("/rom/usr/share/openclash/ui", text)
    write(path, text)
if bare.search(text):
    raise SystemExit(f"patch-openclash-dashboard: verification failed for uci-defaults paths in {path}")

# 6. Onboarding tip: the archived zashboard is no longer baked/recommended.
path = paths["guide"]
text = read(path)
old = "<%:Zashboard is the recommended one%>"
new = "<%:MetaCubeXD is the recommended one%>"
if old in text:
    if text.count(old) != 1:
        raise SystemExit(f"patch-openclash-dashboard: expected one {old!r} in {path}, found {text.count(old)}")
    text = text.replace(old, new, 1)
    write(path, text)
if old in text or new not in text:
    raise SystemExit(f"patch-openclash-dashboard: verification failed for guide recommendation in {path}")

# 7. Copy Address fallback must point at the baked MetaCubeXD slot.
path = paths["status"]
text = read(path)
old = "/ui/zashboard/#/"
new = "/ui/metacubexd/#/"
if old in text:
    if text.count(old) != 2:
        raise SystemExit(f"patch-openclash-dashboard: expected two {old!r} in {path}, found {text.count(old)}")
    text = text.replace(old, new)
    write(path, text)
if old in text or new not in text:
    raise SystemExit(f"patch-openclash-dashboard: verification failed for Copy Address fallback in {path}")

# 8. Remove the "Update Zashboard Version" settings row; only MetaCubeXD is baked.
path = paths["settings"]
text = read(path)
block = re.compile(
    r'o = s:taboption\("dashboard", DummyValue, "Zashboard", translate\("Update Zashboard Version"\)\)\n'
    r'o\.template="openclash/switch_dashboard"\n'
    r'o\.rawhtml = true\n\n?'
)
if block.search(text):
    block_matches = block.findall(text)
    if len(block_matches) != 1:
        raise SystemExit(f"patch-openclash-dashboard: expected one Zashboard settings block in {path}")
    text = block.sub("", text, count=1)
    write(path, text)
if "Update Zashboard Version" in text or 'DummyValue, "Zashboard"' in text:
    raise SystemExit(f"patch-openclash-dashboard: Zashboard settings row still present in {path}")
if 'DummyValue, "Metacubexd"' not in text:
    raise SystemExit(f"patch-openclash-dashboard: Metacubexd settings row missing in {path}")

for key in ("yml_change", "download", "init", "controller", "uci_defaults", "guide", "status", "settings"):
    print(f"patch-openclash-dashboard: {key}: {paths[key]}")
if ui_existed:
    print(f"patch-openclash-dashboard: removed bundled UI tree: {ui_dir}")
else:
    print(f"patch-openclash-dashboard: bundled UI tree already absent: {ui_dir}")

if changed:
    print(f"patch-openclash-dashboard: patched {len(set(changed))} path(s)")
else:
    print("patch-openclash-dashboard: already patched")
PY

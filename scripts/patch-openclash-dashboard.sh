#!/usr/bin/env bash
# Make OpenClash's baked dashboards read-only (served from /rom/usr/share/openclash/ui).
#
# OpenClash's mihomo serves the Clash-API dashboard from `external-ui`. Upstream
# sets that to /usr/share/openclash/ui (the writable merged overlay view) and
# its Update Dashboard button writes new frontend files to the same path. Since
# the dashboards are already baked in the squashfs, that write is an overlayfs
# copy-up: the baked files remain hidden in /rom and a second 3.4-4.5 MiB copy
# lands in /overlay/upper.
#
# This patch makes the baked copy the only copy:
#   - yml_change.sh: external-ui -> /rom/usr/share/openclash/ui (read-only lower)
#   - init.d/openclash: SAFE_PATHS includes /rom/usr/share/openclash so mihomo
#     accepts the external-ui path outside its working directory
#   - openclash_download_dashboard.sh: update button is a read-only no-op (paths
#     also point under /rom as a second line of defence)
#   - luci controller / uci-defaults: dashboard existence checks and delete /
#     restore paths use /rom, so no operation can create overlay whiteouts or
#     copy-ups under /usr/share/openclash/ui
#
# Dashboard updates are image rebuilds (the luci-app-openclash feed revision is
# recorded in sources.lock). Revert this commit to restore upstream behaviour.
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
changed = []


def read(path):
    with open(path, "r", encoding="utf-8") as fh:
        return fh.read()


def write(path, text):
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)
    changed.append(path)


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
        "# /rom/usr/share/openclash/ui. A runtime update would copy a second 3-5 MiB\n"
        "# dashboard into the overlay; rebuild the image (bump the luci-app-openclash feed)\n"
        "# to update dashboards instead.\n"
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

for key in ("yml_change", "download", "init", "controller", "uci_defaults"):
    print(f"patch-openclash-dashboard: {key}: {paths[key]}")

if changed:
    print(f"patch-openclash-dashboard: patched {len(set(changed))} file(s)")
else:
    print("patch-openclash-dashboard: already patched")
PY

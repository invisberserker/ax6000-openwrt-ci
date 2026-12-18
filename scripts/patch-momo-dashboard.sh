#!/usr/bin/env bash
# Point momo's dashboard defaults at the baked, pinned Yacd-meta UI.
#
# momo ships defaults for zashboard (external_control_ui_path='ui',
# external_control_ui_download_url=.../Zephyruso/zashboard/...). This image
# bakes Yacd-meta read-only at /rom/usr/share/momo/ui
# (scripts/bake-momo-dashboard.sh), so upstream defaults must not send a fresh
# install or a keep-settings config at the archived zashboard URL:
#   - momo/files/momo.conf: default UI path -> /rom/usr/share/momo/ui,
#     default update URL -> Yacd-meta gh-pages zip
#   - momo/files/uci-defaults/migrate.sh: same values for the legacy
#     `mixin`-section migration block
#   - luci-app-momo/.../view/momo/mixin.js: drop the archived Zashboard presets
#     from the dashboard download dropdown (keep MetaCubeXD/YACD/Razord)
#
# The pre-patch defaults are asserted exactly so an upstream default-UI switch
# fails here with a clear message instead of silently changing the image.
# Existing keep-settings configs are migrated at first boot by
# files/etc/uci-defaults/zzz-dashboard-defaults.
#
# Idempotent; fails fast if the upstream files change.
# Usage: scripts/patch-momo-dashboard.sh [path-to-openwrt-tree]
set -euo pipefail

ROOT="${1:-.}"
FEEDS="$ROOT/feeds"
[ -d "$FEEDS" ] || { echo "patch-momo-dashboard: $FEEDS not found" >&2; exit 1; }

python3 - "$FEEDS" <<'PY'
import os
import re
import sys

feeds = sys.argv[1]

EXPECTED_PATH = "/rom/usr/share/momo/ui"
EXPECTED_URL = "https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip"
UPSTREAM_PATH = "ui"
UPSTREAM_URL = "https://github.com/Zephyruso/zashboard/releases/latest/download/dist-cdn-fonts.zip"
TARGETS = {
    "conf": ("/momo/files/momo.conf",),
    "migrate": ("/momo/files/uci-defaults/migrate.sh",),
    "mixin_js": ("/luci-app-momo/htdocs/luci-static/resources/view/momo/mixin.js",),
}

found = {key: [] for key in TARGETS}
for dirpath, _dirnames, filenames in os.walk(feeds):
    for name in filenames:
        path = os.path.join(dirpath, name).replace(os.sep, "/")
        if "/momo/" not in path and "/luci-app-momo/" not in path:
            continue
        for key, tails in TARGETS.items():
            if any(path.endswith(tail) for tail in tails):
                found[key].append(path)

for key, paths in found.items():
    if len(paths) != 1:
        raise SystemExit(
            f"patch-momo-dashboard: expected exactly one {key} file under {feeds}, found {len(paths)}: {paths}"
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


def patch_conf_line(text, path, option, expected, upstream, label):
    pat = re.compile(
        r"^(\s*option\s+['\"]?" + re.escape(option) + r"['\"]?\s+['\"]?)([^'\"\s]+)(['\"]?\s*)$",
        re.M,
    )
    matches = pat.findall(text)
    if len(matches) != 1:
        raise SystemExit(
            f"patch-momo-dashboard: expected exactly one `option {option}` in {path}, found {len(matches)}"
        )
    value = matches[0][1]
    if value == expected:
        return text
    if value != upstream:
        raise SystemExit(
            f"patch-momo-dashboard: upstream momo {label} changed in {path} "
            f"(got {value!r}, expected {upstream!r}); review the baked dashboard/update URL"
        )
    return pat.sub(lambda m: m.group(1) + expected + m.group(3), text, count=1)


# 1. momo.conf defaults.
path = paths["conf"]
text = read(path)
before = text
text = patch_conf_line(text, path, "external_control_ui_path", EXPECTED_PATH, UPSTREAM_PATH, "default UI path")
text = patch_conf_line(text, path, "external_control_ui_download_url", EXPECTED_URL, UPSTREAM_URL, "default UI download URL")
if text != before:
    write(path, text)

# 2. Legacy mixin migration defaults.
path = paths["migrate"]
text = read(path)
before = text
for option, expected, upstream, label in (
    ("external_control_ui_path", EXPECTED_PATH, UPSTREAM_PATH, "migration UI path"),
    ("external_control_ui_download_url", EXPECTED_URL, UPSTREAM_URL, "migration UI download URL"),
):
    pat = re.compile(
        r"^(.*?uci\s+set\s+momo\.mixin\." + re.escape(option) + r"=)(['\"]?)([^'\"\s]*)(\2\s*)$",
        re.M,
    )
    matches = pat.findall(text)
    if len(matches) != 1:
        raise SystemExit(
            f"patch-momo-dashboard: expected exactly one `uci set momo.mixin.{option}` line in {path}, "
            f"found {len(matches)}"
        )
    value = matches[0][2]
    if value == expected:
        continue
    if value != upstream:
        raise SystemExit(
            f"patch-momo-dashboard: upstream momo {label} changed in {path} "
            f"(got {value!r}, expected {upstream!r}); review the baked dashboard/update URL"
        )
    text = pat.sub(lambda m: m.group(1) + m.group(2) + expected + m.group(4), text, count=1)
if text != before:
    write(path, text)

# 3. LuCI presets: remove the archived Zashboard downloads, keep the maintained ones.
path = paths["mixin_js"]
text = read(path)
before = text
lines = text.splitlines(keepends=True)
kept = [line for line in lines if "Zephyruso/zashboard" not in line]
if len(kept) != len(lines):
    text = "".join(kept)
    write(path, text)
for url in (
    "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip",
    EXPECTED_URL,
    "https://github.com/MetaCubeX/Razord-meta/archive/refs/heads/gh-pages.zip",
):
    if f"o.value('{url}'" not in text:
        raise SystemExit(
            f"patch-momo-dashboard: expected LuCI dashboard preset {url!r} is missing in {path}; "
            "upstream preset list changed, review the baked dashboard"
        )
if "Zephyruso/zashboard" in text or "Zashboard" in text:
    raise SystemExit(f"patch-momo-dashboard: Zashboard preset still present in {path}")

for key in ("conf", "migrate", "mixin_js"):
    print(f"patch-momo-dashboard: {key}: {paths[key]}")

if changed:
    print(f"patch-momo-dashboard: patched {len(set(changed))} file(s)")
else:
    print("patch-momo-dashboard: already patched")
PY

#!/usr/bin/env bash
# Patch lede's first-boot generators and default-settings metadata so a clean
# flash and a factory reset come up with this build's defaults:
#  - guard the default-settings root-password seed with an empty-field check
#    so a changed password always survives sysupgrade;
#  - skip lede's opkg feed/conf rewrites on APK images, where /etc/opkg/* is
#    not shipped and sed would log errors on every first boot;
#  - keep LuCI English-only by dropping default-settings' language-pack
#    dependencies and zh-cn catalog (default-settings would otherwise select
#    LUCI_LANG_zh_Hans and make every app's zh-cn translation package default y);
#  - make bash root's login shell in the base-files defaults (bash is baked
#    explicitly); /bin/sh and /bin/ash stay busybox ash for system scripts;
#  - hostname, timezone, Wi-Fi SSID and LAN subnet (opinionated; edit the
#    replacements in the python block below to change them).
# Generators are patched rather than a runtime script, so both a clean boot and
# a factory reset use them; "Keep settings" keeps user config.
#
# Usage: scripts/patch-default-settings.sh [path-to-openwrt-tree]
set -euo pipefail

ROOT="${1:-openwrt}"
FILE="$ROOT/package/lean/default-settings/files/zzz-default-settings"
MAKEFILE="$ROOT/package/lean/default-settings/Makefile"

[ -f "$FILE" ] || {
	echo "patch-default-settings: missing $FILE" >&2
	exit 1
}
[ -f "$MAKEFILE" ] || {
	echo "patch-default-settings: missing $MAKEFILE" >&2
	exit 1
}

if grep -q 'AX6000_PASSWORD_GUARD' "$FILE"; then
	echo "patch-default-settings: password guard already patched"
else
python3 - "$FILE" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    text = fh.read()

old1 = "sed -i 's/root::0:0:99999:7:::/root:$1$V4UetPzk$CYXluq4wUazHjmCDBCqXF.:0:0:99999:7:::/g' /etc/shadow"
old2 = "sed -i 's/root:::0:99999:7:::/root:$1$V4UetPzk$CYXluq4wUazHjmCDBCqXF.:0:0:99999:7:::/g' /etc/shadow"
old = old1 + "\n" + old2

if old not in text:
    raise SystemExit("patch-default-settings: expected root-password lines not found")

new = (
    "# AX6000_PASSWORD_GUARD: only seed the default password on first boot.\n"
    "if grep -q '^root::' /etc/shadow; then\n"
    + old1 + "\n"
    + old2 + "\n"
    "fi"
)

text = text.replace(old, new, 1)
with open(path, "w", encoding="utf-8") as fh:
    fh.write(text)
PY

grep -n -A4 'AX6000_PASSWORD_GUARD' "$FILE"
fi

# ---------------------------------------------------------------------------
# APK images have no /etc/opkg/*. lede's first-boot script still rewrites the
# opkg feeds/signature config with sed, which logs errors on every APK first
# boot. Wrap those commands in existence checks so opkg images are unchanged
# and APK images skip them.
python3 - "$FILE" <<'PY'
import re
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    lines = fh.readlines()

MARKER = "# AX6000_OPKG_GUARD: /etc/opkg/* is opkg-only; skip on APK images."
if any(MARKER in line for line in lines):
    print("patch-default-settings: opkg guards already applied")
    sys.exit(0)

opkg_sed = re.compile(r"^sed -i\b.*?(/etc/opkg(?:/distfeeds\.conf|\.conf))(?:\s|$)")
if not any(opkg_sed.match(line) for line in lines):
    print("patch-default-settings: no unguarded opkg commands left; nothing to do")
    sys.exit(0)

out = []
marker_added = False
i = 0
while i < len(lines):
    match = opkg_sed.match(lines[i])
    if not match:
        out.append(lines[i])
        i += 1
        continue
    target = match.group(1)
    if not marker_added:
        out.append(MARKER + "\n")
        marker_added = True
    out.append(f"if [ -f {target} ]; then\n")
    while i < len(lines):
        m = opkg_sed.match(lines[i])
        if not m or m.group(1) != target:
            break
        out.append("\t" + lines[i])
        i += 1
    out.append("fi\n")

with open(path, "w", encoding="utf-8") as fh:
    fh.writelines(out)

with open(path, "r", encoding="utf-8") as fh:
    patched = fh.readlines()
before = sorted(line.strip() for line in lines if "sed -i" in line and "/etc/opkg" in line)
after = sorted(line.strip() for line in patched if "sed -i" in line and "/etc/opkg" in line)
if before != after or any(opkg_sed.match(line) for line in patched):
    raise SystemExit("patch-default-settings: opkg guard failed")
print("patch-default-settings: first-boot opkg edits guarded")
PY

# ---------------------------------------------------------------------------
# English-only LuCI. default-settings normally selects LUCI_LANG_zh_Hans via
# its dependencies, which makes every selected app's zh-cn translation package
# default to y. Drop the language dependencies and default-settings' own zh-cn
# catalog; verify-config and the first-boot language pin enforce English-only.
python3 - "$MAKEFILE" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    text = fh.read()

old_dep = "  DEPENDS:= +luci-compat +@LUCI_LANG_zh-cn +@LUCI_LANG_zh_Hans +@LUCI_LANG_en\n"
new_dep = "  DEPENDS:= +luci-compat\n"
old_po = (
    "\t$(INSTALL_DIR) $(1)/usr/lib/lua/luci/i18n\n"
    "\tpo2lmo ./po/zh-cn/default.po $(1)/usr/lib/lua/luci/i18n/default.zh-cn.lmo\n"
)

changed = False
if old_dep in text:
    text = text.replace(old_dep, new_dep, 1)
    changed = True
elif "@LUCI_LANG" in text:
    raise SystemExit("patch-default-settings: unexpected default-settings language dependencies")

if old_po in text:
    text = text.replace(old_po, "", 1)
    changed = True
elif "default.zh-cn.lmo" in text:
    raise SystemExit("patch-default-settings: unexpected default-settings zh-cn catalog install")

if changed:
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)

with open(path, "r", encoding="utf-8") as fh:
    patched = fh.read()
if "@LUCI_LANG" in patched or "default.zh-cn.lmo" in patched:
    raise SystemExit("patch-default-settings: English-only LuCI patch verification failed")
print("patch-default-settings: default-settings is English-only")
PY

# ---------------------------------------------------------------------------
# First-boot identity defaults (hostname, timezone, SSID, LAN subnet).
# Strict patterns: if lede renames or reformats these lines the build fails
# here instead of silently shipping the old defaults.
python3 - "$ROOT" <<'PY'
import os
import sys

root = sys.argv[1]

edits = [
    (
        "package/base-files/files/bin/config_generate",
        [
            ("\t\tset system.@system[-1].hostname='LEDE'",
             "\t\tset system.@system[-1].hostname='bananawrt'"),
            ("\t\tset system.@system[-1].timezone='GMT0'",
             "\t\tset system.@system[-1].timezone='JST-9'"),
            ("\t\tset system.@system[-1].zonename='UTC'",
             "\t\tset system.@system[-1].zonename='Asia/Tokyo'"),
            ('lan) ipad=${ipaddr:-"192.168.1.1"} ;;',
             'lan) ipad=${ipaddr:-"192.168.111.1"} ;;'),
        ],
    ),
    (
        "package/lean/default-settings/files/zzz-default-settings",
        [
            ("\tset system.@system[0].timezone='CST-8'",
             "\tset system.@system[0].timezone='JST-9'"),
            ("\tset system.@system[0].zonename='Asia/Shanghai'",
             "\tset system.@system[0].zonename='Asia/Tokyo'"),
        ],
    ),
    (
        "package/kernel/mac80211/files/lib/wifi/mac80211.sh",
        [
            ('[ -n "$ssid" ] || ssid="LEDE"',
             '[ -n "$ssid" ] || ssid="bananawrt"'),
        ],
    ),
]

errors = []
for rel, pairs in edits:
    path = os.path.join(root, rel)
    if not os.path.isfile(path):
        errors.append(f"missing file: {rel}")
        continue
    with open(path, "r", encoding="utf-8") as fh:
        text = fh.read()
    changed = 0
    for old, new in pairs:
        if new in text:
            continue  # already patched
        if old not in text:
            errors.append(f"pattern not found in {rel}: {old!r}")
            continue
        text = text.replace(old, new, 1)
        changed += 1
    if changed:
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)

if errors:
    for err in errors:
        print(f"patch-default-settings: {err}", file=sys.stderr)
    raise SystemExit(1)

print("patch-default-settings: lede first-boot defaults patched")
PY

# ---------------------------------------------------------------------------
# Root login shell: bash. The image bakes bash explicitly (CONFIG_PACKAGE_bash=y
# in configs/ax6000.seed); /bin/sh and /bin/ash remain busybox ash so init,
# sysupgrade and package post-install scripts run through their shebangs
# unchanged. Only root's login/interactive shell is switched here; fresh images
# get this from base-files, and 99-router-defaults normalizes a preserved old
# /etc/passwd on keep-settings upgrades.
python3 - "$ROOT" <<'PY'
import os
import sys

root = sys.argv[1]
errors = []

passwd_path = os.path.join(root, "package/base-files/files/etc/passwd")
if not os.path.isfile(passwd_path):
    errors.append(f"missing base-files passwd: {passwd_path}")
else:
    with open(passwd_path, "r", encoding="utf-8") as fh:
        lines = fh.read().splitlines()
    found = False
    changed = False
    for i, line in enumerate(lines):
        fields = line.split(":")
        if len(fields) >= 7 and fields[0] == "root":
            found = True
            if fields[6] == "/bin/bash":
                pass
            elif fields[6] == "/bin/ash":
                fields[6] = "/bin/bash"
                lines[i] = ":".join(fields)
                changed = True
            else:
                errors.append(
                    f"unexpected root login shell in base-files passwd: {fields[6]!r}"
                )
            break
    if not found:
        errors.append("root entry not found in base-files passwd")
    if changed:
        with open(passwd_path, "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + "\n")

shells_path = os.path.join(root, "package/base-files/files/etc/shells")
if not os.path.isfile(shells_path):
    errors.append(f"missing base-files shells: {shells_path}")
else:
    with open(shells_path, "r", encoding="utf-8") as fh:
        lines = fh.read().splitlines()
    if "/bin/bash" not in [line.strip() for line in lines]:
        lines.append("/bin/bash")
        with open(shells_path, "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + "\n")

if errors:
    for err in errors:
        print(f"patch-default-settings: {err}", file=sys.stderr)
    raise SystemExit(1)

print("patch-default-settings: root login shell is /bin/bash and /etc/shells lists it")
PY

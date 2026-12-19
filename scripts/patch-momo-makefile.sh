#!/usr/bin/env bash
# Drop the +sing-box runtime dependency from OpenWrt-momo's Makefile.
#
# The sing-box binary is baked directly into files/usr/bin/sing-box by the CI
# workflow, avoiding building Go/sing-box from source. Leaving +sing-box in
# momo/Makefile causes `make defconfig` and APK rootfs assembly to pull in the
# feeds/packages sing-box package (and fail or duplicate the binary).
#
# Idempotent; fails fast if the upstream Makefile structure changes.
# Usage: scripts/patch-momo-makefile.sh [path-to-openwrt-tree]
set -euo pipefail

ROOT="${1:-.}"
MAKEFILE="$ROOT/feeds/momo/momo/Makefile"

[ -f "$MAKEFILE" ] || {
	echo "patch-momo-makefile: $MAKEFILE not found" >&2
	exit 1
}

python3 - "$MAKEFILE" <<'PY'
import re
import sys

path = sys.argv[1]
MARKER = "# sing-box binary is baked into files/usr/bin/sing-box"

with open(path, "r", encoding="utf-8") as fh:
    lines = fh.readlines()

depends_indices = [
    i for i, line in enumerate(lines)
    if re.match(r"^\s*DEPENDS\s*:=", line)
]

if len(depends_indices) != 1:
    raise SystemExit(
        f"patch-momo-makefile: expected exactly one DEPENDS:= line in {path}, found {len(depends_indices)}"
    )

idx = depends_indices[0]
dep_line = lines[idx]
has_marker = any(MARKER in line for line in lines)
has_sing_box = bool(re.search(r"(?:^|\s)\+sing-box(?:\s|$)", dep_line))

if has_marker and not has_sing_box:
    print(f"patch-momo-makefile: already patched: {path}")
    sys.exit(0)

if not has_sing_box:
    raise SystemExit(
        f"patch-momo-makefile: expected +sing-box in DEPENDS:= line of {path}, got: {dep_line.strip()!r}"
    )

# Remove the +sing-box token cleanly while preserving indentation and newline.
indent = dep_line[: len(dep_line) - len(dep_line.lstrip())]
body = dep_line.lstrip().rstrip("\r\n")
new_body = re.sub(r"\s+\+sing-box(?=\s|$)", "", body)
if new_body == body:
    new_body = re.sub(r"\+sing-box\s+", "", body)
if new_body == body:
    raise SystemExit(f"patch-momo-makefile: failed to strip +sing-box from {body!r}")

new_lines = list(lines)
new_lines[idx] = f"{indent}{new_body}\n"
if not has_marker:
    new_lines.insert(idx, f"{indent}{MARKER}\n")

with open(path, "w", encoding="utf-8") as fh:
    fh.writelines(new_lines)

# Re-read and verify.
with open(path, "r", encoding="utf-8") as fh:
    patched_text = fh.read()
    patched_lines = patched_text.splitlines()

patched_deps = [l for l in patched_lines if re.match(r"^\s*DEPENDS\s*:=", l)]
if len(patched_deps) != 1:
    raise SystemExit("patch-momo-makefile: verification failed (DEPENDS count)")
if re.search(r"(?:^|\s)\+sing-box(?:\s|$)", patched_deps[0]):
    raise SystemExit("patch-momo-makefile: verification failed (+sing-box still present)")
if "kmod-dummy" not in patched_deps[0] or "firewall4" not in patched_deps[0]:
    raise SystemExit(
        f"patch-momo-makefile: verification failed (expected kmod-dummy and firewall4 in {patched_deps[0]!r})"
    )
if MARKER not in patched_text:
    raise SystemExit("patch-momo-makefile: verification failed (marker missing)")

print(f"patch-momo-makefile: patched {path}")
print(f"  {patched_deps[0].strip()}")
PY

#!/usr/bin/env bash
# Add the missing build-order dependency for the CMake-based dwarves host tool.
#
# lede's tools/Makefile makes dwarves depend on elfutils but not on cmake, so a
# clean parallel build can configure dwarves while tools/cmake is still
# installing its modules directory. cmake then aborts with
#   CMake Error: Could not find CMAKE_ROOT !!!
# and the build fails with "ERROR: tools/dwarves failed to build". This is an
# upstream bug; every other CMake host tool has the prerequisite.
# Idempotent, and skips with a warning if upstream restructures the block.
#
# Usage: scripts/patch-lede-tools.sh [path-to-openwrt-tree]
set -euo pipefail

ROOT="${1:-openwrt}"
FILE="$ROOT/tools/Makefile"

[ -f "$FILE" ] || {
	echo "patch-lede-tools: missing $FILE" >&2
	exit 1
}

python3 - "$FILE" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    lines = fh.readlines()

dwarves = [i for i, line in enumerate(lines) if "$(curdir)/dwarves/compile" in line]
if not dwarves:
    print("patch-lede-tools: no $(curdir)/dwarves/compile line found; upstream "
          "changed, skipping (check tools/dwarves ordering manually)",
          file=sys.stderr)
    sys.exit(0)

if any("$(curdir)/cmake/compile" in lines[i] for i in dwarves):
    print("patch-lede-tools: dwarves already depends on cmake/compile")
    sys.exit(0)

idx = dwarves[0]
line = lines[idx]
if "$(curdir)/elfutils/compile" in line:
    lines[idx] = line.replace(
        "$(curdir)/elfutils/compile",
        "$(curdir)/elfutils/compile $(curdir)/cmake/compile",
        1,
    )
else:
    indent = line[:len(line) - len(line.lstrip())]
    lines.insert(idx + 1, indent + "$(curdir)/dwarves/compile += $(curdir)/cmake/compile\n")

with open(path, "w", encoding="utf-8") as fh:
    fh.writelines(lines)

# Re-read and verify.
with open(path, "r", encoding="utf-8") as fh:
    patched = fh.readlines()
dwarves = [i for i, l in enumerate(patched) if "$(curdir)/dwarves/compile" in l]
if not any("$(curdir)/cmake/compile" in patched[i] for i in dwarves):
    print("patch-lede-tools: failed to add the cmake/compile dependency", file=sys.stderr)
    sys.exit(1)
print("patch-lede-tools: dwarves now depends on cmake/compile")
PY

grep -n '$(curdir)/dwarves/compile' "$FILE" || {
	echo "patch-lede-tools: no dwarves dependency line found (upstream changed); nothing to patch" >&2
}

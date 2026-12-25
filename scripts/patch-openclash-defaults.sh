#!/usr/bin/env bash
# Preserve coolsnowwolf's `option china_ip_route '1'` default after migrating
# OpenClash to the explicit upstream feed.
#
# Upstream vernesong/OpenClash defaults china_ip_route to 0/disabled
# (yml_change.sh falls back to 0). coolsnowwolf/luci's copy carried
# `option china_ip_route '1'` at the top of `config openclash 'config'`; the
# migration to upstream master would silently lose that default unless we
# re-apply it to the package config. verify-precompile.sh and
# verify-manifest.sh assert the result.
#
# The script locates exactly one OpenClash package config under feeds, and
# ensures exactly one `option china_ip_route '1'` under `config openclash
# 'config'`:
#   - absent: insert it right after the section header;
#   - present with another value/unquoted: normalize it to `'1'`;
#   - already exactly `option china_ip_route '1'`: no-op ("already patched");
#   - duplicate options, no/ambiguous config section, or an option outside the
#     section: fail fast without modifying the file.
#
# Idempotent. Usage: scripts/patch-openclash-defaults.sh [path-to-openwrt-tree]
set -euo pipefail

root="${1:-.}"
feeds="$root/feeds"
[ -d "$feeds" ] || {
	echo "patch-openclash-defaults: $feeds not found (run after feeds install)" >&2
	exit 1
}

mapfile -t configs < <(
	find "$feeds" -path '*/luci-app-openclash/root/etc/config/openclash' -type f \
		-not -path '*/.git/*' 2>/dev/null | sort
)
if [ "${#configs[@]}" -ne 1 ]; then
	echo "patch-openclash-defaults: expected exactly one OpenClash package config (root/etc/config/openclash) under $feeds, found ${#configs[@]}:" >&2
	printf '  %s\n' "${configs[@]}" >&2
	echo "patch-openclash-defaults: clean up duplicate feed copies (scripts/prepare-feeds.sh) before patching" >&2
	exit 1
fi
CONFIG="${configs[0]}"

python3 - "$CONFIG" <<'PY'
import os
import re
import stat
import sys
import tempfile

path = sys.argv[1]
CANONICAL = "\toption china_ip_route '1'"

SECTION_RE = re.compile(r"^\s*config\s+openclash\s+['\"]?config['\"]?\s*$")
ANY_SECTION_RE = re.compile(r"^\s*config\s+\S+")
OPTION_RE = re.compile(r"^(\s*)option\s+china_ip_route(?:\s+(.*?))?\s*$")


def fail(msg):
    print(f"patch-openclash-defaults: {msg}", file=sys.stderr)
    raise SystemExit(1)


with open(path, "r", encoding="utf-8", newline="") as fh:
    raw = fh.read()
crlf = "\r\n" in raw
had_trailing_nl = raw.endswith(("\n", "\r"))
lines = raw.splitlines()


def inspect(lines):
    """Return (errors, section_range, in_opts, out_opts)."""
    sections = []
    for i, line in enumerate(lines):
        if SECTION_RE.match(line):
            end = len(lines)
            for j in range(i + 1, len(lines)):
                if ANY_SECTION_RE.match(lines[j]):
                    end = j
                    break
            sections.append((i, end))

    errors = []
    if len(sections) != 1:
        errors.append(
            f"expected exactly one `config openclash 'config'` section, found {len(sections)}"
        )
    section = sections[0] if len(sections) == 1 else None

    in_opts = []
    out_opts = []
    for i, line in enumerate(lines):
        m = OPTION_RE.match(line)
        if not m:
            continue
        raw_value = (m.group(2) or "").strip()
        value = raw_value.strip("'\"")
        inside = section is not None and section[0] < i < section[1]
        (in_opts if inside else out_opts).append((i, raw_value, value))
    return errors, section, in_opts, out_opts


errors, section, in_opts, out_opts = inspect(lines)
if errors:
    fail("; ".join(errors) + f" in {path}; refusing to patch")
for i, raw_value, _value in out_opts:
    fail(
        f"unexpected `option china_ip_route` outside `config openclash 'config'` "
        f"at line {i + 1} ({raw_value!r}) in {path}; refusing to patch"
    )
if len(in_opts) > 1:
    where = ", ".join(f"line {i + 1} ({raw!r})" for i, raw, _ in in_opts)
    fail(
        "duplicate `option china_ip_route` under `config openclash 'config'` "
        f"in {path}: {where}; refusing to patch"
    )

start, end = section
if len(in_opts) == 0:
    new_lines = list(lines)
    new_lines.insert(start + 1, CANONICAL)
    action = "inserted"
    detail = "option china_ip_route '1'"
elif lines[in_opts[0][0]] == CANONICAL:
    print(
        f"patch-openclash-defaults: already patched: {path} "
        "(option china_ip_route '1' under config openclash 'config')"
    )
    raise SystemExit(0)
else:
    i, raw_value, _value = in_opts[0]
    new_lines = list(lines)
    new_lines[i] = CANONICAL
    action = "updated"
    detail = f"option china_ip_route {raw_value} -> '1'"

new_text = ("\r\n" if crlf else "\n").join(new_lines)
if had_trailing_nl:
    new_text += "\r\n" if crlf else "\n"

# Verify the in-memory result before writing anything.
v_errors, _section, v_in, v_out = inspect(new_lines)
if v_errors or len(v_in) != 1 or v_in[0][2] != "1" or new_lines[v_in[0][0]] != CANONICAL or v_out:
    fail(f"post-patch verification failed for {path}: errors={v_errors} in={v_in} out={v_out}")

st = os.stat(path)
fd, tmp = tempfile.mkstemp(prefix=".openclash.", dir=os.path.dirname(path) or ".")
try:
    with os.fdopen(fd, "w", encoding="utf-8", newline="") as fh:
        fh.write(new_text)
    os.chmod(tmp, stat.S_IMODE(st.st_mode))
    try:
        os.chown(tmp, st.st_uid, st.st_gid)
    except PermissionError:
        pass
    os.replace(tmp, path)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise

# Re-read from disk and verify the persisted result.
with open(path, "r", encoding="utf-8", newline="") as fh:
    reread = fh.read().splitlines()
r_errors, _section, r_in, r_out = inspect(reread)
if r_errors or len(r_in) != 1 or r_in[0][2] != "1" or reread[r_in[0][0]] != CANONICAL or r_out:
    fail(f"persisted verification failed for {path}: errors={r_errors} in={r_in} out={r_out}")

print(
    f"patch-openclash-defaults: patched {path} ({action} {detail} under config openclash 'config')"
)
PY

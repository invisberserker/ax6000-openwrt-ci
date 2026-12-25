#!/usr/bin/env python3
"""Exact drift guards for OpenClash's managed mihomo core.

Shared by scripts/verify-precompile.sh (pre-compile) and
scripts/verify-manifest.sh (post-build squashfs extraction) on both the master
and classic-flavor branches.

Why this exists
---------------
The multi-ten-MiB mihomo core is baked into the read-only squashfs lower layer at
/etc/openclash/core/clash_meta. Any chown/chmod (or other write/metadata
operation) on that lower inode triggers overlayfs copy-up of the entire file,
which can consume most of the overlay. OpenClash's init script legitimately
contains a small, fixed set of core-touching operations:

  * the small_flash_memory branch moves of /tmp/etc/openclash/core and
    /etc/openclash/core (guarded by `small_flash_memory != "1"`);
  * creation of the /etc/openclash/clash symlink (after removing any old one);
  * the guarded `! -x` chmod/chown block and the guarded inline chmod;
  * our patched no-op marker line replacing the unguarded start_run_core chown.

Two upstream shapes are accepted:

  legacy ($CLASH symlink form, raw upstream master):
    if [ -f "$CLASH" ] && [ ! -x "$CLASH" ]; then
       chmod 4755 "$CLASH"
       chown root:root "$CLASH"
    fi
    [ ! -x "$meta_core_path" ] && chmod 4755 "$meta_core_path"
    ln -s "$meta_core_path" /etc/openclash/clash

  new ($meta_core_path form, coolsnowwolf/luci):
    if [ -f "$meta_core_path" ] && [ ! -L "$meta_core_path" ] && [ ! -x "$meta_core_path" ]; then
       chmod 4755 "$meta_core_path"
       chown root:root "$meta_core_path"
    fi
    [ -f "$meta_core_path" ] && [ ! -L "$meta_core_path" ] && [ ! -x "$meta_core_path" ] && chmod 4755 "$meta_core_path"
    ln -s "$run_core" "$CLASH"

Any other chown/chmod/cp/mv/rm/ln/install/dd/tar/touch/truncate/tee or
redirection involving $CLASH, $meta_core_path, $run_core, openclash_core_path,
/etc/openclash/core or /etc/openclash/clash fails closed: a weakened guard
(e.g. dropping `! -x`), unguarded chmod, alternate quoting/indentation, extra
core write, or path/fallback drift must fail here rather than silently
reintroducing the copy-up while CI stays green.

This file also checks:
  * `option china_ip_route '1'` under `config openclash 'config'` (the
    coolsnowwolf default we preserve after migrating to the upstream feed);
  * the squashfs layout: only /etc/openclash/core/clash_meta under
    /etc/openclash/core (0755 root:root, regular file) and no baked
    /etc/openclash/clash entry.

CLI:
  check-openclash-guard.py check-init <init-file> [--label LABEL]
  check-openclash-guard.py check-config <config-file> [--label LABEL]
  check-openclash-guard.py check-core-list <unsquashfs-ll-file> [--label LABEL]
"""

import argparse
import re
import sys

# --- Expected upstream/patched init text (exact, including indentation) -----

CLASH_ASSIGN = 'CLASH="/etc/openclash/clash"'
META_ETC_ASSIGN = '      meta_core_path="/etc/openclash/core/clash_meta"'
META_TMP_ASSIGN = '      meta_core_path="/tmp/etc/openclash/core/clash_meta"'
SMALL_FLASH_IF = '   if [ "$small_flash_memory" != "1" ]; then'
MARKER = '   : # core is root-owned in squashfs; chown would copy it into the overlay'

# The small_flash_memory move block is part of both vendor shapes. It only
# moves /tmp/etc/openclash/core into place when small_flash_memory != 1; with
# the shipped default (0) and no runtime small-flash tree these are no-ops.
MV_TMP_CORE_TO_ETC = '      mv "/tmp/etc/openclash/core/" "/etc/openclash"'
MV_ETC_CORE_TO_TMP = '      mv "/etc/openclash/core/" "/tmp/etc/openclash"'

COMMON_MV_LINES = (MV_TMP_CORE_TO_ETC, MV_ETC_CORE_TO_TMP)
COMMON_ANCHORS = (
    CLASH_ASSIGN,
    META_ETC_ASSIGN,
    META_TMP_ASSIGN,
    SMALL_FLASH_IF,
    MARKER,
)

SHAPES = {
    "legacy-$CLASH": {
        "name": "legacy-$CLASH",
        "anchors": COMMON_ANCHORS,
        "guarded_block": (
            '   if [ -f "$CLASH" ] && [ ! -x "$CLASH" ]; then',
            '      chmod 4755 "$CLASH"',
            '      chown root:root "$CLASH"',
            '   fi',
        ),
        "inline_chmod": '   [ ! -x "$meta_core_path" ] && chmod 4755 "$meta_core_path"',
        "rm_line": '   rm -rf "/etc/openclash/clash"',
        "ln_line": '   ln -s "$meta_core_path" /etc/openclash/clash',
        "run_core_block": (),
    },
    "new-$meta_core_path": {
        "name": "new-$meta_core_path",
        "anchors": COMMON_ANCHORS,
        "guarded_block": (
            '   if [ -f "$meta_core_path" ] && [ ! -L "$meta_core_path" ] && [ ! -x "$meta_core_path" ]; then',
            '      chmod 4755 "$meta_core_path"',
            '      chown root:root "$meta_core_path"',
            '   fi',
        ),
        "inline_chmod": '   [ -f "$meta_core_path" ] && [ ! -L "$meta_core_path" ] && [ ! -x "$meta_core_path" ] && chmod 4755 "$meta_core_path"',
        "rm_line": '   rm -f "$CLASH"',
        "ln_line": '   ln -s "$run_core" "$CLASH"',
        "run_core_block": (
            '   local run_core="$meta_core_path"',
            '   if [ "$core_type" = "Meta" ] && [ ! -f "$meta_core_path" ]; then',
            '      run_core=$(openclash_core_path) || run_core="$meta_core_path"',
            '   fi',
        ),
    },
}

# --- Line classifiers -------------------------------------------------------

# Operation words that can write or change metadata on the core. Tests like
# `[ -f "$CLASH" ]`, reads and `exec` are intentionally not in this list.
OP_TOKEN_RE = re.compile(
    r"(?<![A-Za-z0-9_])"
    r"(chown|chmod|cp|mv|rm|ln|install|dd|tar|touch|truncate|tee)"
    r"(?![A-Za-z0-9_])"
)
CORE_TOKEN_RE = re.compile(
    r"(?:\$\{?CLASH\b|\bCLASH\b"
    r"|\$\{?meta_core_path\b|\bmeta_core_path\b"
    r"|\$\{?run_core\b|\brun_core\b"
    r"|openclash_core_path\b"
    r"|/etc/openclash/core\b"
    r"|/etc/openclash/clash\b)"
)
REDIRECT_RE = re.compile(
    r"(?:>>?|\btee\b)\s*[\"']?"
    r"(?:\$\{?(?:CLASH|meta_core_path|run_core)\b|/etc/openclash/(?:core|clash)\b)"
)

IF_THEN_RE = re.compile(r"^\s*if\b.*;\s*then\s*$")
FI_RE = re.compile(r"^\s*fi\s*$")
ELSE_RE = re.compile(r"^\s*else\s*$")

# Path/fallback assignment drift checks.
META_ASSIGN_RE = re.compile(r"(?<![A-Za-z0-9_])meta_core_path\s*=")
CLASH_ASSIGN_RE = re.compile(r"(?<![A-Za-z0-9_])CLASH\s*=")
RUN_CORE_ASSIGN_RE = re.compile(r"(?<![A-Za-z0-9_])run_core\s*=")


def _find_exact(lines, text):
    return [i for i, line in enumerate(lines) if line == text]


def _find_block(lines, block):
    if not block:
        return []
    n = len(block)
    return [
        i
        for i in range(0, len(lines) - n + 1)
        if tuple(lines[i : i + n]) == tuple(block)
    ]


def _small_flash_branches(lines, if_index):
    """Return (else_index, fi_index) for the small_flash_memory != 1 block."""
    depth = 1
    else_idx = None
    for j in range(if_index + 1, len(lines)):
        line = lines[j]
        if IF_THEN_RE.match(line):
            depth += 1
        elif FI_RE.match(line):
            depth -= 1
            if depth == 0:
                return else_idx, j
        elif ELSE_RE.match(line) and depth == 1:
            else_idx = j
    return else_idx, None


def _detect_shape(lines, errors):
    legacy_ln = _find_exact(lines, SHAPES["legacy-$CLASH"]["ln_line"])
    new_ln = _find_exact(lines, SHAPES["new-$meta_core_path"]["ln_line"])
    if len(legacy_ln) == 1 and not new_ln:
        return SHAPES["legacy-$CLASH"]
    if len(new_ln) == 1 and not legacy_ln:
        return SHAPES["new-$meta_core_path"]
    if not legacy_ln and not new_ln:
        errors.append(
            "cannot determine init shape: expected exactly one known core symlink line, "
            f"`{SHAPES['legacy-$CLASH']['ln_line']}` (legacy) or "
            f"`{SHAPES['new-$meta_core_path']['ln_line']}` (new); found neither"
        )
    else:
        errors.append(
            "cannot determine init shape: ambiguous core symlink lines "
            f"(legacy={len(legacy_ln)}, new={len(new_ln)}); "
            f"expected exactly one `{SHAPES['legacy-$CLASH']['ln_line']}` or "
            f"`{SHAPES['new-$meta_core_path']['ln_line']}`"
        )
    return None


def _validate_shape(lines, shape):
    """Validate structural guards, paths and the exact metadata/op allowlist."""
    errors = []
    name = shape["name"]

    def err(msg):
        errors.append(msg)

    # 1. Required exact anchor lines (one each).
    anchor_idx = {}
    for anchor in shape["anchors"]:
        idxs = _find_exact(lines, anchor)
        if len(idxs) != 1:
            err(f"expected exactly one line {anchor!r}, found {len(idxs)}")
            anchor_idx[anchor] = idxs[0] if idxs else None
        else:
            anchor_idx[anchor] = idxs[0]

    # 2. Exact guarded metadata block (if + chmod + chown + fi) exactly once.
    block_idxs = _find_block(lines, shape["guarded_block"])
    block_start = None
    if len(block_idxs) != 1:
        err(
            "expected exactly one exact guarded core metadata block "
            f"(found {len(block_idxs)}): "
            + " | ".join(repr(x) for x in shape["guarded_block"])
        )
        if block_idxs:
            block_start = block_idxs[0]
    else:
        block_start = block_idxs[0]

    # 3. Exact inline guarded chmod, rm and ln lines (one each).
    inline_idxs = _find_exact(lines, shape["inline_chmod"])
    if len(inline_idxs) != 1:
        err(
            f"expected exactly one exact inline guarded chmod {shape['inline_chmod']!r}, "
            f"found {len(inline_idxs)}"
        )
    inline_idx = inline_idxs[0] if len(inline_idxs) == 1 else None

    rm_idxs = _find_exact(lines, shape["rm_line"])
    if len(rm_idxs) != 1:
        err(f"expected exactly one exact symlink cleanup line {shape['rm_line']!r}, found {len(rm_idxs)}")
    rm_idx = rm_idxs[0] if len(rm_idxs) == 1 else None

    ln_idxs = _find_exact(lines, shape["ln_line"])
    if len(ln_idxs) != 1:
        err(f"expected exactly one exact core symlink line {shape['ln_line']!r}, found {len(ln_idxs)}")
    ln_idx = ln_idxs[0] if len(ln_idxs) == 1 else None

    # 4. small_flash_memory branch moves (one each, inside the right branch).
    mv_idxs = {}
    for text in COMMON_MV_LINES:
        idxs = _find_exact(lines, text)
        if len(idxs) != 1:
            err(f"expected exactly one exact small-flash core move {text!r}, found {len(idxs)}")
            mv_idxs[text] = idxs[0] if len(idxs) == 1 else None
        else:
            mv_idxs[text] = idxs[0]

    # 5. New shape: run_core fallback must be guarded by core_type=Meta and
    #    `! -f "$meta_core_path"`. Legacy shape has no run_core block.
    rb_idxs = _find_block(lines, shape["run_core_block"]) if shape["run_core_block"] else []
    run_block_start = None
    if shape["run_core_block"]:
        if len(rb_idxs) != 1:
            err(
                "expected exactly one exact run_core fallback block "
                f"(found {len(rb_idxs)}): "
                + " | ".join(repr(x) for x in shape["run_core_block"])
            )
        if rb_idxs:
            run_block_start = rb_idxs[0]
        # Exact duplicates of the two assignment lines outside the block would
        # otherwise slip past the path assignment check below.
        for text in (shape["run_core_block"][0], shape["run_core_block"][2]):
            c = len(_find_exact(lines, text))
            if c != 1:
                err(f"expected exactly one line {text!r}, found {c}")

    # 6. small_flash_memory branch placement of meta_core_path and core moves.
    sf_idx = anchor_idx.get(SMALL_FLASH_IF)
    else_idx = end_idx = None
    if sf_idx is not None:
        else_idx, end_idx = _small_flash_branches(lines, sf_idx)
        if else_idx is None:
            err("small_flash_memory != 1 branch has no matching top-level `else`")
        if end_idx is None:
            err("small_flash_memory != 1 branch has no matching `fi`")
    if sf_idx is not None and else_idx is not None and end_idx is not None:
        etc_assign = anchor_idx.get(META_ETC_ASSIGN)
        tmp_assign = anchor_idx.get(META_TMP_ASSIGN)
        if etc_assign is not None and not (sf_idx < etc_assign < else_idx):
            err(
                "meta_core_path=/etc/... is not inside the `small_flash_memory != 1` "
                f"branch (line {etc_assign + 1})"
            )
        if tmp_assign is not None and not (else_idx < tmp_assign < end_idx):
            err(
                "meta_core_path=/tmp/... is not inside the small_flash_memory == 1 "
                f"`else` branch (line {tmp_assign + 1})"
            )
        mv_to_etc = mv_idxs.get(MV_TMP_CORE_TO_ETC)
        mv_to_tmp = mv_idxs.get(MV_ETC_CORE_TO_TMP)
        if mv_to_etc is not None and not (sf_idx < mv_to_etc < else_idx):
            err(
                "mv /tmp/etc/openclash/core -> /etc/openclash is not inside the "
                f"`small_flash_memory != 1` branch (line {mv_to_etc + 1})"
            )
        if mv_to_tmp is not None and not (else_idx < mv_to_tmp < end_idx):
            err(
                "mv /etc/openclash/core -> /tmp/etc/openclash is not inside the "
                f"small_flash_memory == 1 `else` branch (line {mv_to_tmp + 1})"
            )

    # 7. Ordering invariants: remove old link -> create link -> guarded block ->
    #    inline chmod -> marker (and run_core fallback before link creation).
    marker_idx = anchor_idx.get(MARKER)
    if rm_idx is not None and ln_idx is not None and not (rm_idx < ln_idx):
        err("core symlink cleanup must precede `ln -s` creation of /etc/openclash/clash")
    if run_block_start is not None and ln_idx is not None and not (run_block_start < ln_idx):
        err("run_core fallback block must precede the /etc/openclash/clash symlink creation")
    if ln_idx is not None and block_start is not None and not (ln_idx < block_start):
        err("guarded chmod/chown block must come after the /etc/openclash/clash symlink is created")
    if block_start is not None and inline_idx is not None and not (block_start < inline_idx):
        err("inline guarded chmod must come after the guarded chmod/chown block")
    if inline_idx is not None and marker_idx is not None and not (inline_idx < marker_idx):
        err("patched no-op marker must come after the guarded chmod/chown block")
    if marker_idx is not None and sf_idx is not None and end_idx is not None and sf_idx < marker_idx < end_idx:
        err("patched no-op marker must not be inside the small_flash_memory branch block")

    # 8. Path/fallback assignment drift: only the exact expected assignments
    #    may set these variables.
    allowed_meta = {META_ETC_ASSIGN, META_TMP_ASSIGN}
    for i, line in enumerate(lines):
        if line.lstrip().startswith("#"):
            continue
        if META_ASSIGN_RE.search(line) and line not in allowed_meta:
            err(f"unexpected meta_core_path assignment at line {i + 1}: {line!r}")
        if CLASH_ASSIGN_RE.search(line) and line != CLASH_ASSIGN:
            err(f"unexpected CLASH assignment at line {i + 1}: {line!r}")
        if RUN_CORE_ASSIGN_RE.search(line):
            allowed_run = set(shape["run_core_block"][0::2]) if shape["run_core_block"] else set()
            if line not in allowed_run:
                err(f"unexpected run_core assignment at line {i + 1}: {line!r}")

    # 9. Exact allowlist for every core-touching operation in the init.
    allowed_op_texts = {
        shape["inline_chmod"],
        shape["rm_line"],
        shape["ln_line"],
        *COMMON_MV_LINES,
        *shape["guarded_block"],
    }
    allowed_body_idxs = set()
    if block_start is not None and len(block_idxs) == 1:
        allowed_body_idxs = {block_start + 1, block_start + 2}
    guarded_body_texts = set(shape["guarded_block"][1:3])

    for i, line in enumerate(lines):
        if line.lstrip().startswith("#"):
            continue
        flagged = (OP_TOKEN_RE.search(line) and CORE_TOKEN_RE.search(line)) or REDIRECT_RE.search(line)
        if not flagged:
            continue
        if line not in allowed_op_texts:
            err(f"disallowed core-touching operation at line {i + 1}: {line!r}")
            continue
        if line in guarded_body_texts and i not in allowed_body_idxs:
            err(
                "core metadata operation is outside the exact guarded block "
                f"at line {i + 1}: {line!r}"
            )

    return errors, name


def check_init_text(text, label="OpenClash init"):
    """Return a list of error strings (empty means the init guard is valid)."""
    lines = text.splitlines()
    errors = []
    shape = _detect_shape(lines, errors)
    if shape is not None:
        shape_errors, _shape_name = _validate_shape(lines, shape)
        errors.extend(shape_errors)
    return [f"{label}: {e}" for e in errors]


def describe_init_text(text):
    """Return a short description of a validated init's shape and marker line."""
    lines = text.splitlines()
    legacy = bool(_find_exact(lines, SHAPES["legacy-$CLASH"]["ln_line"]))
    shape_name = "legacy-$CLASH" if legacy else "new-$meta_core_path"
    marker = _find_exact(lines, MARKER)
    if marker:
        return f"{shape_name} shape, marker at line {marker[0] + 1}"
    return shape_name


# --- china_ip_route default config check ------------------------------------

SECTION_OPENCLASH_RE = re.compile(r"^\s*config\s+openclash\s+['\"]?config['\"]?\s*$")
SECTION_ANY_RE = re.compile(r"^\s*config\s+\S+")
OPTION_CHINA_IP_ROUTE_RE = re.compile(r"^\s*option\s+china_ip_route(?:\s+(.*?))?\s*$")


def check_config_text(text, label="OpenClash package config"):
    """Require exactly one `option china_ip_route '1'` under `config openclash 'config'`."""
    lines = text.splitlines()
    errors = []

    sections = []
    for i, line in enumerate(lines):
        if SECTION_OPENCLASH_RE.match(line):
            end = len(lines)
            for j in range(i + 1, len(lines)):
                if SECTION_ANY_RE.match(lines[j]):
                    end = j
                    break
            sections.append((i, end))

    if len(sections) != 1:
        errors.append(
            f"expected exactly one `config openclash 'config'` section, found {len(sections)}"
        )

    section = sections[0] if len(sections) == 1 else None
    in_opts = []
    out_opts = []
    for i, line in enumerate(lines):
        m = OPTION_CHINA_IP_ROUTE_RE.match(line)
        if not m:
            continue
        raw_value = (m.group(1) or "").strip()
        value = raw_value.strip("'\"")
        inside = section is not None and section[0] < i < section[1]
        (in_opts if inside else out_opts).append((i + 1, raw_value, value))

    if section is not None:
        if len(in_opts) == 0:
            errors.append(
                "expected exactly one `option china_ip_route '1'` under "
                "`config openclash 'config'`, found none"
            )
        elif len(in_opts) > 1:
            where = ", ".join(
                f"line {lineno} ({raw!r})" for lineno, raw, _ in in_opts
            )
            errors.append(
                "expected exactly one `option china_ip_route '1'` under "
                f"`config openclash 'config'`, found {len(in_opts)}: {where}"
            )
        else:
            lineno, raw, value = in_opts[0]
            if value != "1":
                errors.append(
                    "expected `option china_ip_route '1'` under `config openclash 'config'`, "
                    f"found {raw!r} at line {lineno}"
                )

    for lineno, raw, _ in out_opts:
        errors.append(
            "unexpected `option china_ip_route` outside `config openclash 'config'` "
            f"at line {lineno}: {raw!r}"
        )

    return [f"{label}: {e}" for e in errors]


# --- squashfs core layout check ---------------------------------------------

SQFS_CORE_DIR = "squashfs-root/etc/openclash/core"
SQFS_CORE_FILE = SQFS_CORE_DIR + "/clash_meta"
SQFS_CLASH_ENTRY = "squashfs-root/etc/openclash/clash"
CORE_MODE = "-rwxr-xr-x"
CORE_OWNER = "root/root"


def check_core_list_text(text, label="OpenClash core layout"):
    """Check `unsquashfs -ll` output for the baked core layout."""
    errors = []
    core_entries = []
    for lineno, line in enumerate(text.splitlines(), 1):
        tokens = line.split()
        if len(tokens) < 2:
            continue
        path = next((t for t in tokens if t.startswith("squashfs-root")), None)
        if path is None:
            continue
        path = path.rstrip("/") or path
        perms = tokens[0]
        owner = tokens[1]
        if path == SQFS_CORE_DIR:
            if not perms.startswith("d"):
                errors.append(
                    f"line {lineno}: /etc/openclash/core is not a directory: "
                    f"{perms} {owner}"
                )
            continue
        if path == SQFS_CORE_FILE:
            core_entries.append((lineno, perms, owner, line))
            continue
        if path.startswith("squashfs-root/etc/openclash/core"):
            errors.append(
                f"line {lineno}: unexpected entry under /etc/openclash/core: {path} "
                "(only /etc/openclash/core/clash_meta is allowed)"
            )
            continue
        if path == SQFS_CLASH_ENTRY or path.startswith(SQFS_CLASH_ENTRY + "/"):
            errors.append(
                f"line {lineno}: baked /etc/openclash/clash entry must not exist: {path}"
            )

    if len(core_entries) == 0:
        errors.append("missing /etc/openclash/core/clash_meta in squashfs")
    elif len(core_entries) > 1:
        errors.append(
            f"expected exactly one /etc/openclash/core/clash_meta, found {len(core_entries)}"
        )
    else:
        lineno, perms, owner, _line = core_entries[0]
        if not perms.startswith("-"):
            errors.append(
                f"line {lineno}: /etc/openclash/core/clash_meta must be a regular file, "
                f"found {perms} {owner}"
            )
        if perms != CORE_MODE or owner != CORE_OWNER:
            errors.append(
                f"line {lineno}: bad mode/owner for /etc/openclash/core/clash_meta: "
                f"{perms} {owner} (want {CORE_MODE} {CORE_OWNER})"
            )

    return [f"{label}: {e}" for e in errors]


# --- CLI --------------------------------------------------------------------


def _read(path):
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        return fh.read()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    for name, help_text in (
        ("check-init", "verify root/etc/init.d/openclash guard"),
        ("check-config", "verify option china_ip_route '1' default"),
        ("check-core-list", "verify unsquashfs -ll core layout"),
    ):
        p = sub.add_parser(name, help=help_text)
        p.add_argument("file")
        p.add_argument("--label", default=None)
    args = parser.parse_args(argv)

    try:
        text = _read(args.file)
    except OSError as exc:
        print(f"check-openclash-guard: cannot read {args.file}: {exc}", file=sys.stderr)
        return 1

    if args.command == "check-init":
        label = args.label or "OpenClash init"
        errors = check_init_text(text, label)
        if errors:
            for msg in errors:
                print(msg, file=sys.stderr)
            return 1
        print(f"{label}: guard OK ({describe_init_text(text)})")
        return 0

    if args.command == "check-config":
        label = args.label or "OpenClash package config"
        errors = check_config_text(text, label)
        if errors:
            for msg in errors:
                print(msg, file=sys.stderr)
            return 1
        print(f"{label}: china_ip_route '1' OK (under config openclash 'config')")
        return 0

    if args.command == "check-core-list":
        label = args.label or "OpenClash core layout"
        errors = check_core_list_text(text, label)
        if errors:
            for msg in errors:
                print(msg, file=sys.stderr)
            return 1
        print(f"{label}: layout OK (only /etc/openclash/core/clash_meta, 0755 root:root; no /etc/openclash/clash entry)")
        return 0

    return 2


if __name__ == "__main__":
    sys.exit(main())

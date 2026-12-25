#!/usr/bin/env bash
# Bake the latest stable mihomo (Clash.Meta) release into the image as OpenClash's core.
#
# The core version is not pinned by hand: at build time this script resolves the
# latest stable upstream GitHub release (unless an explicit version is passed for
# a local replay), downloads the exact arm64 release asset, verifies it against
# the release metadata (asset size and SHA256 digest when GitHub provides them),
# gunzips it to files/etc/openclash/core/clash_meta, and records the resolved
# tag, archive SHA256, uncompressed binary SHA256 and download URL in mihomo.pin
# for sources.lock. The binary is an arm64 ELF, so it is validated with gzip/file
# on any host and is never executed at build time.
#
# Resolution and integrity:
#   - Default: GitHub REST API releases/latest. Draft and prerelease releases are
#     rejected, the tag must be a strict stable vX.Y.Z tag, and the release must
#     contain exactly one mihomo-linux-arm64-<tag>.gz asset with a positive size
#     and (when present) a sha256:<64 hex> digest. The downloaded archive must
#     match that size and digest.
#   - If the API fails or is rate-limited, the script falls back to the
#     releases/latest redirect plus the same strict stable vX.Y.Z validation. It
#     then makes a best-effort tags API call for the resolved tag and verifies
#     size/digest if that succeeds; otherwise it proceeds with a loud warning and
#     records the locally computed archive SHA256. Set GH_TOKEN or GITHUB_TOKEN to
#     raise the GitHub API rate limit (the workflow passes github.token).
#   - MIHOMO_VERSION or the second argument selects a tag (e.g. vX.Y.Z) for
#     replay/rollback without resolving releases/latest. Release tag metadata is
#     still fetched on a best-effort basis so size/digest are verified whenever
#     the API is available; a 404 for the tag fails cleanly.
#
# Usage:
#   scripts/bake-mihomo-core.sh [openwrt-tree] [version]
#   MIHOMO_VERSION=vX.Y.Z scripts/bake-mihomo-core.sh [openwrt-tree]
#
# With no version, the latest stable GitHub release is resolved at build time.
set -euo pipefail

ROOT="${1:-.}"
VERSION="${2:-${MIHOMO_VERSION:-}}"

LABEL="bake-mihomo-core"
REPO="MetaCubeX/mihomo"
ASSET_TEMPLATE="mihomo-linux-arm64-{tag}.gz"
API_BASE="${GITHUB_API_URL:-https://api.github.com}"
API_BASE="${API_BASE%/}"
SERVER_BASE="${GITHUB_SERVER_URL:-https://github.com}"
SERVER_BASE="${SERVER_BASE%/}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
DEST="$ROOT/files/etc/openclash/core/clash_meta"
PIN_FILE="$ROOT/mihomo.pin"

[ -d "$ROOT" ] || { echo "${LABEL}: openwrt tree '$ROOT' not found" >&2; exit 1; }

REQUESTED=0
if [ -n "$VERSION" ]; then
	REQUESTED=1
	case "$VERSION" in
		v[0-9]*) ;;
		*) echo "${LABEL}: mihomo version must be a release tag like vX.Y.Z, got '$VERSION'" >&2; exit 1 ;;
	esac
	if ! printf '%s' "$VERSION" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'; then
		echo "${LABEL}: mihomo version must be a stable vX.Y.Z release tag, got '$VERSION'" >&2
		exit 1
	fi
fi

TMP="$(mktemp -d)"
STAGE="$DEST.tmp.$$"
PIN_TMP="$PIN_FILE.tmp.$$"
trap 'rm -rf "$TMP"; rm -f "$STAGE" "$PIN_TMP"' EXIT

# Globals filled in by parse_release; empty when tag metadata was unavailable.
TAG=""
PARSED_TAG=""
EXPECTED_SIZE=""
EXPECTED_DIGEST=""
ASSET=""

api_get() {
	# api_get <api-path> <response-file>: prints the HTTP status code (000 on
	# transport failure). The response body is written to <response-file>.
	local path="$1" out="$2" code
	local -a headers=(
		-H 'Accept: application/vnd.github+json'
		-H 'X-GitHub-Api-Version: 2022-11-28'
	)
	if [ -n "$TOKEN" ]; then
		headers+=( -H "Authorization: Bearer ${TOKEN}" )
	fi
	code="$(curl --retry 5 --retry-delay 5 --connect-timeout 20 --max-time 60 \
		-sS "${headers[@]}" -o "$out" -w '%{http_code}' \
		"${API_BASE}${path}" 2>"$TMP/api.err" || true)"
	printf '%s\n' "$code" | tail -n 1
}

api_detail() {
	# Best-effort short error detail from the saved API response or curl stderr.
	if [ -s "$TMP/release.json" ]; then
		python3 - "$TMP/release.json" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, ValueError):
    raise SystemExit(0)
if isinstance(data, dict):
    message = data.get("message")
    if isinstance(message, str) and message.strip():
        print(" ".join(message.split())[:200])
PY
	fi
}

api_failure() {
	local path="$1" code="$2" detail=""
	detail="$(api_detail)"
	if [ -z "$detail" ] && [ -s "$TMP/api.err" ]; then
		detail="$(tr '\n' ' ' < "$TMP/api.err" | cut -c1-200)"
	fi
	if [ -n "$detail" ]; then
		echo "${LABEL}: GitHub API ${path} failed (HTTP ${code}): ${detail}" >&2
	else
		echo "${LABEL}: GitHub API ${path} failed (HTTP ${code})" >&2
	fi
}

parse_release() {
	# parse_release <expected-tag>: validate $TMP/release.json and fill the
	# metadata globals. An empty expected tag accepts any stable vX.Y.Z tag.
	local expected_tag="$1" meta
	if ! meta="$(python3 - "$TMP/release.json" "$ASSET_TEMPLATE" "$expected_tag" "$LABEL" <<'PY'
import json
import re
import sys

path, asset_template, expected_tag, label = sys.argv[1:5]


def die(message):
    print(f"{label}: {message}", file=sys.stderr)
    sys.exit(1)


try:
    with open(path, "r", encoding="utf-8") as fh:
        release = json.load(fh)
except (OSError, ValueError) as exc:
    die(f"cannot parse GitHub release metadata: {exc}")

if not isinstance(release, dict):
    die("GitHub release metadata is not a JSON object")
if release.get("draft") is not False:
    die("upstream release is marked draft (refusing non-final release)")
if release.get("prerelease") is not False:
    die("upstream release is marked prerelease (refusing non-stable release)")

tag = release.get("tag_name")
if not isinstance(tag, str):
    die("release metadata has no tag_name")
if not re.fullmatch(r"v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", tag):
    die(f"release tag {tag!r} is not a stable vX.Y.Z tag")
if expected_tag and tag != expected_tag:
    die(f"release tag {tag!r} does not match requested tag {expected_tag!r}")

asset_name = asset_template.format(tag=tag, version=tag[1:])
assets = release.get("assets")
if not isinstance(assets, list):
    die("release metadata has no assets list")
matches = [
    asset for asset in assets
    if isinstance(asset, dict) and asset.get("name") == asset_name
]
if len(matches) != 1:
    die(f"release has {len(matches)} assets named {asset_name!r} (expected exactly one)")
asset = matches[0]

size = asset.get("size")
if isinstance(size, bool) or not isinstance(size, int) or size <= 0:
    die(f"asset {asset_name} has invalid size {size!r}")

digest = asset.get("digest")
if digest is None or digest == "":
    digest_hex = ""
elif isinstance(digest, str) and re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digest):
    digest_hex = digest.split(":", 1)[1].lower()
else:
    die(f"asset {asset_name} has unsupported digest {digest!r}")

print(f"tag={tag}")
print(f"size={size}")
print(f"digest={digest_hex}")
PY
)"; then
		exit 1
	fi
	PARSED_TAG="$(printf '%s\n' "$meta" | sed -n 's/^tag=//p')"
	EXPECTED_SIZE="$(printf '%s\n' "$meta" | sed -n 's/^size=//p')"
	EXPECTED_DIGEST="$(printf '%s\n' "$meta" | sed -n 's/^digest=//p')"
}

resolve_latest_tag_redirect() {
	local effective tag
	effective="$(curl --retry 5 --retry-delay 5 --connect-timeout 20 --max-time 60 \
		-fsSL -o /dev/null -w '%{url_effective}' \
		"${SERVER_BASE}/${REPO}/releases/latest" 2>"$TMP/redirect.err" || true)"
	tag="$(printf '%s\n' "$effective" | sed -n 's#.*/releases/tag/##p')"
	if [ -z "$tag" ]; then
		return 1
	fi
	printf '%s\n' "$tag"
}

is_stable_v_tag() {
	printf '%s' "$1" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
}

# ---------------------------------------------------------------------------
# Resolve the tag and (when possible) release asset metadata.
# ---------------------------------------------------------------------------
if [ "$REQUESTED" -eq 1 ]; then
	TAG="$VERSION"
	echo "${LABEL}: using requested mihomo tag ${TAG} (skipping latest resolution)"
	code="$(api_get "/repos/${REPO}/releases/tags/${TAG}" "$TMP/release.json")"
	if [ "$code" = "200" ]; then
		parse_release "$TAG"
		TAG="$PARSED_TAG"
		echo "${LABEL}: fetched release metadata for ${TAG}"
	elif [ "$code" = "404" ]; then
		api_failure "/repos/${REPO}/releases/tags/${TAG}" "$code"
		echo "${LABEL}: no GitHub release for mihomo tag ${TAG} (HTTP 404)" >&2
		exit 1
	else
		api_failure "/repos/${REPO}/releases/tags/${TAG}" "$code"
		echo "${LABEL}: WARNING: release metadata for ${TAG} unavailable; continuing without upstream size/digest verification" >&2
	fi
else
	code="$(api_get "/repos/${REPO}/releases/latest" "$TMP/release.json")"
	if [ "$code" = "200" ]; then
		parse_release ""
		TAG="$PARSED_TAG"
		echo "${LABEL}: resolved latest mihomo release ${TAG} via GitHub API"
	else
		api_failure "/repos/${REPO}/releases/latest" "$code"
		RESOLVED="$(resolve_latest_tag_redirect || true)"
		if [ -z "$RESOLVED" ]; then
			echo "${LABEL}: cannot resolve the latest mihomo release (GitHub API and releases/latest redirect both failed)" >&2
			exit 1
		fi
		if ! is_stable_v_tag "$RESOLVED"; then
			echo "${LABEL}: releases/latest redirect resolved to non-stable tag '${RESOLVED}'; refusing" >&2
			exit 1
		fi
		TAG="$RESOLVED"
		echo "${LABEL}: GitHub API unavailable; fell back to releases/latest redirect -> ${TAG}"
		code="$(api_get "/repos/${REPO}/releases/tags/${TAG}" "$TMP/release.json")"
		if [ "$code" = "200" ]; then
			parse_release "$TAG"
			TAG="$PARSED_TAG"
			echo "${LABEL}: verified release metadata for ${TAG} via tags API"
		else
			api_failure "/repos/${REPO}/releases/tags/${TAG}" "$code"
			echo "${LABEL}: WARNING: release metadata for ${TAG} unavailable; continuing with strict tag validation only (no upstream size/digest verification)" >&2
		fi
	fi
fi

ASSET="mihomo-linux-arm64-${TAG}.gz"
URL="${SERVER_BASE}/${REPO}/releases/download/${TAG}/${ASSET}"

# ---------------------------------------------------------------------------
# Download, verify, decompress and validate.
# ---------------------------------------------------------------------------
ARCHIVE="$TMP/${ASSET}"
echo "${LABEL}: downloading ${URL}"
if ! curl --retry 5 --retry-delay 5 -fsSL -o "$ARCHIVE" "$URL"; then
	echo "${LABEL}: failed to download ${URL}" >&2
	exit 1
fi

ACTUAL_SIZE="$(wc -c < "$ARCHIVE" | tr -d ' ')"
if [ -n "$EXPECTED_SIZE" ] && [ "$ACTUAL_SIZE" != "$EXPECTED_SIZE" ]; then
	echo "${LABEL}: archive size mismatch: GitHub release asset is ${EXPECTED_SIZE} bytes, downloaded ${ACTUAL_SIZE} bytes" >&2
	exit 1
fi

ARCHIVE_SHA256="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
if [ -n "$EXPECTED_DIGEST" ]; then
	if [ "$ARCHIVE_SHA256" != "$EXPECTED_DIGEST" ]; then
		echo "${LABEL}: archive sha256 mismatch: GitHub release asset digest is ${EXPECTED_DIGEST}, downloaded ${ARCHIVE_SHA256}" >&2
		exit 1
	fi
	echo "${LABEL}: verified GitHub release asset size ${ACTUAL_SIZE} bytes and digest sha256 ${ARCHIVE_SHA256}"
elif [ -n "$EXPECTED_SIZE" ]; then
	echo "${LABEL}: WARNING: GitHub release asset has no sha256 digest; verified size ${ACTUAL_SIZE} bytes, recording computed archive sha256 ${ARCHIVE_SHA256} without upstream digest cross-check" >&2
else
	echo "${LABEL}: WARNING: GitHub release metadata unavailable; recording computed archive sha256 ${ARCHIVE_SHA256} without upstream size/digest cross-check" >&2
fi

gzip -t "$ARCHIVE"
BIN="$TMP/clash_meta"
gunzip -c "$ARCHIVE" > "$BIN"
[ -s "$BIN" ] || { echo "${LABEL}: gunzip produced an empty binary" >&2; exit 1; }
chmod 755 "$BIN"

file "$BIN" | tee "$TMP/mihomo.file"
if ! grep -Fq 'ELF 64-bit LSB executable, ARM aarch64' "$TMP/mihomo.file"; then
	echo "${LABEL}: downloaded mihomo binary is not an arm64 ELF executable" >&2
	exit 1
fi
BINARY_SHA256="$(sha256sum "$BIN" | awk '{print $1}')"

# ---------------------------------------------------------------------------
# Stage the validated binary and write the pin file atomically.
# ---------------------------------------------------------------------------
if [ -d "$DEST" ] && [ ! -L "$DEST" ]; then
	echo "${LABEL}: destination ${DEST} is a directory" >&2
	exit 1
fi
mkdir -p "$(dirname "$DEST")"
install -m 0755 "$BIN" "$STAGE"
mv -f "$STAGE" "$DEST"

if [ ! -f "$DEST" ] || [ -L "$DEST" ]; then
	echo "${LABEL}: staged ${DEST} is not a regular file" >&2
	exit 1
fi
STAGED_MODE="$(stat -c '%a' "$DEST")"
if [ "$STAGED_MODE" != "755" ]; then
	echo "${LABEL}: staged ${DEST} has mode ${STAGED_MODE}, want 755" >&2
	exit 1
fi
STAGED_BYTES="$(stat -c '%s' "$DEST")"
STAGED_SHA256="$(sha256sum "$DEST" | awk '{print $1}')"
BIN_BYTES="$(wc -c < "$BIN" | tr -d ' ')"
if [ "$STAGED_BYTES" != "$BIN_BYTES" ] || [ "$STAGED_SHA256" != "$BINARY_SHA256" ]; then
	echo "${LABEL}: staged ${DEST} does not match the validated binary" >&2
	exit 1
fi
rm -f "$STAGE"

cat > "$PIN_TMP" <<EOF
version=${TAG}
sha256=${ARCHIVE_SHA256}
binary_sha256=${BINARY_SHA256}
url=${URL}
EOF
mv -f "$PIN_TMP" "$PIN_FILE"
[ -s "$PIN_FILE" ] || { echo "${LABEL}: failed to write ${PIN_FILE}" >&2; exit 1; }

echo "${LABEL}: mihomo ${TAG} -> ${DEST} (${STAGED_BYTES} bytes, mode ${STAGED_MODE}, ELF arm64)"
echo "${LABEL}: archive sha256 ${ARCHIVE_SHA256}, binary sha256 ${BINARY_SHA256} (recorded in ${PIN_FILE})"

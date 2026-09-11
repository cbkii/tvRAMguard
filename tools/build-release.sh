#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_ARG="${1:-$ROOT/dist}"
mkdir -p "$OUT_ARG"
OUT="$(cd "$OUT_ARG" && pwd)"

prop(){ sed -n "s/^$1=//p" "$ROOT/module.prop" | head -n1 | tr -d '\r'; }
MODULE_ID="$(prop id)"
VERSION="$(prop version)"
VERSION_CODE="$(prop versionCode)"
[[ -n "$MODULE_ID" && -n "$VERSION" && "$VERSION_CODE" =~ ^[0-9]+$ ]] || { echo "ERROR: invalid module.prop" >&2; exit 1; }

PRIMARY="${2:-${MODULE_ID}-${VERSION}.zip}"
STABLE="${3:-${MODULE_ID}.zip}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PAYLOAD=(
  module.prop config.conf sepolicy.rule customize.sh service.sh action.sh uninstall.sh
  a4-ram-guard.sh a4rg-daemon.sh README.md README_AVD.md
)

for f in "${PAYLOAD[@]}"; do
  [[ -f "$ROOT/$f" ]] || { echo "ERROR: missing payload: $f" >&2; exit 1; }
done

# Stage only installable/user-facing files; never package repository tooling.
for f in "${PAYLOAD[@]}"; do cp -p "$ROOT/$f" "$TMP/$f"; done
chmod 0755 "$TMP"/*.sh
chmod 0644 "$TMP/module.prop" "$TMP/sepolicy.rule" "$TMP/README.md" "$TMP/README_AVD.md"
chmod 0600 "$TMP/config.conf"

rm -f "$OUT/$PRIMARY" "$OUT/$STABLE" "$OUT/sha256sum.txt" "$OUT/build-info.txt"
(
  cd "$TMP"
  # -X strips extra file attributes for more stable cross-host output.
  zip -X -9 "$OUT/$PRIMARY" "${PAYLOAD[@]}" >/dev/null
)
cp -f "$OUT/$PRIMARY" "$OUT/$STABLE"
(
  cd "$OUT"
  sha256sum "$PRIMARY" "$STABLE" > sha256sum.txt
)

GIT_REF="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
GIT_BRANCH="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
BUILD_DATE="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
cat > "$OUT/build-info.txt" <<INFO
module_id=$MODULE_ID
version=$VERSION
versionCode=$VERSION_CODE
primary_zip=$PRIMARY
stable_zip=$STABLE
git_ref=$GIT_REF
git_branch=$GIT_BRANCH
build_date=$BUILD_DATE
policy_sha256=$(sha256sum "$ROOT/sepolicy.rule" | awk '{print $1}')
INFO

printf 'Built %s\n' "$OUT/$PRIMARY"
cat "$OUT/sha256sum.txt"

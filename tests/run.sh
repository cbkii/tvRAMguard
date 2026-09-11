#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
python3 tools/sync-version-metadata.py --check
for f in tools/*.sh tests/*.sh; do bash -n "$f"; done
bash tests/test-local.sh
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
tools/build-release.sh "$TMP" >/dev/null
tools/validate-zip.sh "$TMP/a4_media_rm_compat-$(sed -n 's/^version=//p' module.prop).zip"
( cd "$TMP" && sha256sum -c sha256sum.txt )
printf 'ALL REPOSITORY TESTS PASSED\n'

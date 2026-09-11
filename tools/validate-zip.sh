#!/usr/bin/env bash
set -euo pipefail
ZIP="${1:-}"
[[ -f "$ZIP" ]] || { echo "Usage: $0 <module.zip>" >&2; exit 2; }

required=(
  module.prop config.conf sepolicy.rule customize.sh service.sh action.sh uninstall.sh
  a4-ram-guard.sh a4rg-daemon.sh README.md README_AVD.md
)
mapfile -t entries < <(unzip -Z -1 "$ZIP")
err=0
for f in "${required[@]}"; do
  if printf '%s\n' "${entries[@]}" | grep -qxF "$f"; then
    printf '[OK] %s\n' "$f"
  else
    printf '[MISSING] %s\n' "$f" >&2; err=1
  fi
done

# Magisk payload must be at ZIP root and must not include repo/CI tooling.
for junk in '.git/' '.github/' 'tools/' 'tests/' 'docs/' 'dist/' 'AGENTS.md'; do
  if printf '%s\n' "${entries[@]}" | grep -qF "$junk"; then
    echo "ERROR: development artifact in Magisk ZIP: $junk" >&2; err=1
  fi
done

PROP="$(unzip -p "$ZIP" module.prop)"
for key in id name version versionCode; do
  val="$(sed -n "s/^${key}=//p" <<<"$PROP" | head -n1)"
  [[ -n "$val" ]] || { echo "ERROR: module.prop missing $key" >&2; err=1; }
done

CONF="$(unzip -p "$ZIP" config.conf)"
grep -q '^CONFIG_VERSION=170$' <<<"$CONF" || { echo 'ERROR: config schema is not 170' >&2; err=1; }
grep -q '^ZRAM_RESIZE_AT_BOOT_MB=384$' <<<"$CONF" || { echo 'ERROR: default ZRAM boot target is not 384 MiB' >&2; err=1; }
grep -q '^AUTO_TUNE_ZRAM=0$' <<<"$CONF" || { echo 'ERROR: AUTO_TUNE_ZRAM must default off' >&2; err=1; }

POLICY_SHA="$(unzip -p "$ZIP" sepolicy.rule | sha256sum | awk '{print $1}')"
[[ "$POLICY_SHA" == bfc3af208343913b1bf1341bdfa3ae42427d3a84e5787f151f951709492434bb ]] || {
  echo "ERROR: media policy hash changed: $POLICY_SHA" >&2; err=1;
}

unzip -t "$ZIP" >/dev/null || err=1
(( err == 0 )) || exit 1
echo 'VALIDATION PASSED'

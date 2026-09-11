#!/usr/bin/env bash
# Read-only physical A4 verification helper. Runs from an ADB host.
set -euo pipefail

ADB_TIMEOUT="${ADB_TIMEOUT:-20}"
ADB_SERIAL="${ADB_SERIAL:-}"

fail(){ printf 'FAIL: %s\n' "$*" >&2; exit 1; }
for c in adb timeout grep sed tr; do command -v "$c" >/dev/null 2>&1 || fail "$c is required"; done

if [[ -n "$ADB_SERIAL" ]]; then
  [[ "$ADB_SERIAL" == *:* ]] && timeout 10 adb connect "$ADB_SERIAL" >/dev/null 2>&1 || true
  ADB=(adb -s "$ADB_SERIAL")
else
  mapfile -t DEVICES < <(adb devices 2>/dev/null | sed -n '2,$s/[[:space:]]\+device$//p')
  if ((${#DEVICES[@]} == 0)); then
    timeout 10 adb connect 192.168.1.99:5555 >/dev/null 2>&1 || true
    mapfile -t DEVICES < <(adb devices 2>/dev/null | sed -n '2,$s/[[:space:]]\+device$//p')
  fi
  ((${#DEVICES[@]} == 1)) || fail "set ADB_SERIAL or leave only the A4 connected"
  ADB=(adb -s "${DEVICES[0]}")
fi

timeout "$ADB_TIMEOUT" "${ADB[@]}" get-state >/dev/null 2>&1 || fail "ADB unavailable"
root_sh(){ printf '%s\n' "$1" | timeout "$ADB_TIMEOUT" "${ADB[@]}" shell su -c sh; }

root_sh 'id -u' 2>/dev/null | tr -d '\r' | grep -qx 0 || fail "root unavailable"

printf '%s\n' '=== A4 identity ==='
IDENTITY="$(root_sh '
printf "sdk=%s\n" "$(getprop ro.build.version.sdk)"
printf "device=%s\n" "$(getprop ro.product.device)"
printf "product=%s\n" "$(getprop ro.product.name)"
printf "hardware=%s\n" "$(getprop ro.hardware)"
printf "board=%s\n" "$(getprop ro.board.platform)"
printf "selinux=%s\n" "$(getenforce)"
ls -Z /dev/mma 2>/dev/null | head -n 1
' | tr -d '\r')"
printf '%s\n' "$IDENTITY"
grep -q '^sdk=28$' <<<"$IDENTITY" || fail "API mismatch"
grep -q '^device=xiaoyushan$' <<<"$IDENTITY" || fail "device mismatch"
grep -q '^product=xiaoyushan_emT$' <<<"$IDENTITY" || fail "product mismatch"
grep -q '^hardware=m7322$' <<<"$IDENTITY" || fail "hardware mismatch"
grep -q '^board=m7322$' <<<"$IDENTITY" || fail "board mismatch"
grep -q '^selinux=Enforcing$' <<<"$IDENTITY" || fail "SELinux is not Enforcing"
grep -q 'mstar_mma_device' <<<"$IDENTITY" || fail "/dev/mma label mismatch"

printf '\n%s\n' '=== Installed module ==='
root_sh '
cat /data/adb/modules/a4_media_rm_compat/module.prop 2>/dev/null || true
echo "persistent_config:"
grep -E "^(CONFIG_VERSION|AUTO_TUNE_ZRAM|ZRAM_RESIZE_AT_BOOT_MB|ZRAM_SWAPOFF_TIMEOUT_SEC)=" /data/adb/modules/a4_media_rm_compat/config.conf 2>/dev/null || true
'

printf '\n%s\n' '=== Runtime doctor ==='
root_sh '
CLI=/data/adb/a4-ram-guard/a4-ram-guard.sh
if [ -r "$CLI" ]; then sh "$CLI" doctor; else echo "runtime_cli=missing"; exit 2; fi
'

printf '\n%s\n' '=== ZRAM health ==='
root_sh 'sh /data/adb/a4-ram-guard/a4-ram-guard.sh zram-health'

printf '\nPASS: exact A4 identity and v1.7 runtime verification completed.\n'

#!/usr/bin/env bash
# A4 legacy/conflict audit for upgrades. Read-only unless --prepare is supplied.
set -euo pipefail
MODE=audit
case "${1:-}" in
  '') ;;
  --prepare) MODE=prepare ;;
  *) printf 'Usage: %s [--prepare]\n' "$0" >&2; exit 2 ;;
esac

ADB_TIMEOUT="${ADB_TIMEOUT:-20}"
ADB_SERIAL="${ADB_SERIAL:-}"
fail(){ printf 'FAIL: %s\n' "$*" >&2; exit 1; }
for c in adb timeout sed grep tr; do command -v "$c" >/dev/null 2>&1 || fail "$c is required"; done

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
root_sh(){ printf '%s\n' "$1" | timeout "$ADB_TIMEOUT" "${ADB[@]}" shell su -c sh; }
timeout "$ADB_TIMEOUT" "${ADB[@]}" get-state >/dev/null 2>&1 || fail "ADB unavailable"
root_sh 'id -u' 2>/dev/null | tr -d '\r' | grep -qx 0 || fail "root unavailable"

IDENTITY="$(root_sh '
printf "sdk=%s\n" "$(getprop ro.build.version.sdk)"
printf "device=%s\n" "$(getprop ro.product.device)"
printf "product=%s\n" "$(getprop ro.product.name)"
printf "hardware=%s\n" "$(getprop ro.hardware)"
printf "board=%s\n" "$(getprop ro.board.platform)"
printf "selinux=%s\n" "$(getenforce)"
ls -Z /dev/mma 2>/dev/null | head -n1
' | tr -d '\r')"
printf '%s\n' "$IDENTITY"
for p in '^sdk=28$' '^device=xiaoyushan$' '^product=xiaoyushan_emT$' '^hardware=m7322$' '^board=m7322$' '^selinux=Enforcing$' 'mstar_mma_device'; do
  grep -q "$p" <<<"$IDENTITY" || fail "exact A4 qualification failed ($p)"
done

printf '\n=== Upgrade/conflict audit ===\n'
REPORT="$(root_sh '
for id in a4_media_policy_fix a4_media_permissive_fallback; do
  d=/data/adb/modules/$id
  [ -d "$d" ] || continue
  state=active; [ -e "$d/disable" ] && state=disabled; [ -e "$d/remove" ] && state=remove-pending
  v=$(sed -n "s/^version=//p" "$d/module.prop" 2>/dev/null | tail -n1)
  echo "LEGACY_MODULE=$id version=${v:-unknown} state=$state"
done
for id in a4_media_policy_fix a4_media_permissive_fallback; do
  d=/data/adb/modules_update/$id
  [ -d "$d" ] && echo "LEGACY_STAGE=$id"
done
[ -e /data/adb/service.d/99-a4-ram-guard.sh ] && echo "LEGACY_SERVICE=/data/adb/service.d/99-a4-ram-guard.sh"
for d in /data/adb/modules/a4_media_rm_compat /data/adb/modules_update/a4_media_rm_compat; do
  [ -d "$d" ] || continue
  v=$(sed -n "s/^version=//p" "$d/module.prop" 2>/dev/null | tail -n1)
  echo "SAME_ID=$d version=${v:-unknown}"
done
for f in /data/adb/a4-ram-guard/zram-transaction.state /data/adb/a4-ram-guard/zram-baseline.state; do
  [ -e "$f" ] && echo "RECOVERY_STATE=$f"
done
' | tr -d '\r')"
printf '%s\n' "${REPORT:-no known conflicts found}"

if [[ "$MODE" == audit ]]; then
  printf '\nAUDIT ONLY — nothing changed. Use --prepare only if legacy conflicts above need removal.\n'
  exit 0
fi

printf '\nPrepare mode will only mark historical mutually-exclusive modules for Magisk removal, remove their staged copies, and delete the known legacy service.d launcher.\n'
printf 'It will NOT delete the live a4_media_rm_compat module or ZRAM recovery state.\n'
read -r -p 'Proceed? [y/N]: ' ans
case "${ans,,}" in y|yes) ;; *) echo 'Cancelled.'; exit 0 ;; esac

root_sh '
set -e
for id in a4_media_policy_fix a4_media_permissive_fallback; do
  d=/data/adb/modules/$id
  [ -d "$d" ] || continue
  : > "$d/disable"
  : > "$d/remove"
  echo "MARKED_REMOVE=$d"
done
for id in a4_media_policy_fix a4_media_permissive_fallback; do
  d=/data/adb/modules_update/$id
  if [ -d "$d" ]; then rm -rf "$d"; echo "REMOVED_STAGE=$d"; fi
done
rm -f /data/adb/service.d/99-a4-ram-guard.sh
'

POST="$(root_sh '
for id in a4_media_policy_fix a4_media_permissive_fallback; do
  d=/data/adb/modules/$id
  [ -d "$d" ] && [ ! -e "$d/remove" ] && echo "UNRESOLVED=$d"
  [ -d "/data/adb/modules_update/$id" ] && echo "UNRESOLVED=/data/adb/modules_update/$id"
done
[ -e /data/adb/service.d/99-a4-ram-guard.sh ] && echo "UNRESOLVED=/data/adb/service.d/99-a4-ram-guard.sh"
' | tr -d '\r')"
if grep -q '^UNRESOLVED=' <<<"$POST"; then
  printf '%s\n' "$POST" >&2
  fail "legacy conflict remains"
fi
printf '\nPASS: legacy conflicts are absent or safely marked for removal. Reboot if any live legacy module was marked.\n'

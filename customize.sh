ui_print "- A4 Media Reliability + RAM Guard v1.7.0"
ui_print "- Exact-device hardened A4 release"

API_NOW="${API:-$(getprop ro.build.version.sdk 2>/dev/null)}"
MAGISK_CODE="${MAGISK_VER_CODE:-$(magisk -V 2>/dev/null)}"
DEVICE_NOW="$(getprop ro.product.device 2>/dev/null)"
PRODUCT_NOW="$(getprop ro.product.name 2>/dev/null)"
HW_NOW="$(getprop ro.hardware 2>/dev/null)"
BOARD_NOW="$(getprop ro.board.platform 2>/dev/null)"
ABI_NOW="$(getprop ro.product.cpu.abi 2>/dev/null)"

[ "$API_NOW" = 28 ] || abort "! Expected Android API 28; got ${API_NOW:-?}"
[ "$DEVICE_NOW" = xiaoyushan ] || abort "! Device mismatch: ${DEVICE_NOW:-?}"
[ "$PRODUCT_NOW" = xiaoyushan_emT ] || abort "! Product mismatch: ${PRODUCT_NOW:-?}"
[ "$HW_NOW" = m7322 ] || abort "! Hardware mismatch: ${HW_NOW:-?}"
[ "$BOARD_NOW" = m7322 ] || abort "! Board platform mismatch: ${BOARD_NOW:-?}"
ui_print "- ABI: ${ABI_NOW:-unknown} (advisory only; module ships no native ABI payload)"
case "$MAGISK_CODE" in ''|*[!0-9]*) abort "! Invalid Magisk version code" ;; esac
[ "$MAGISK_CODE" -ge 26000 ] || abort "! Magisk 26+ required"

MMA_LINE="$(ls -Z /dev/mma 2>/dev/null)"
case "$MMA_LINE" in *mstar_mma_device*) ;; *) abort "! /dev/mma SELinux label mismatch" ;; esac

for f in sepolicy.rule a4-ram-guard.sh a4rg-daemon.sh service.sh uninstall.sh action.sh config.conf; do
  [ -f "$MODPATH/$f" ] || abort "! Missing module payload: $f"
done

# Refuse coexistence with historical mutually-exclusive media-policy modules.
for old in a4_media_policy_fix a4_media_permissive_fallback; do
  d="/data/adb/modules/$old"
  if [ -d "$d" ] && [ ! -e "$d/disable" ] && [ ! -e "$d/remove" ]; then
    abort "! Conflicting active module $old; run the v1.7.0 cleanup utility first"
  fi
done

set_perm "$MODPATH/sepolicy.rule" 0 0 0644
set_perm "$MODPATH/a4-ram-guard.sh" 0 0 0755
set_perm "$MODPATH/a4rg-daemon.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/config.conf" 0 0 0600

# Integrated module is the sole boot owner for RAM Guard.
LEGACY=/data/adb/service.d/99-a4-ram-guard.sh
rm -f "$LEGACY" 2>/dev/null || abort "! Could not remove legacy RAM Guard service.d launcher"
[ ! -e "$LEGACY" ] || abort "! Legacy RAM Guard service.d launcher still exists"

# Other memory optimisers do not make the monitor unsafe, but v1.7.0 blocks
# its own VM/ZRAM mutations unless the bounded ownership inventory is CLEAR.
A4RG_LIBRARY_ONLY=1
. "$MODPATH/a4-ram-guard.sh" || abort "! Could not load v1.7.0 ownership scanner"
memory_conflicts
if [ "$MEM_OWNERSHIP_STATE" != CLEAR ]; then
  ui_print "! Memory-policy ownership: $MEM_OWNERSHIP_STATE; monitor allowed, A4RG mutations will be blocked"
  printf '%b\n' "$MEM_CONFLICT_REPORT" | while IFS= read -r _mw_line; do [ -n "$_mw_line" ] && ui_print "! $_mw_line"; done
fi
unset A4RG_LIBRARY_ONLY

# v1.7 makes the module-root config the persistent source of truth. Preserve a
# v1.7+ module config on upgrades, but intentionally do not import the old
# runtime-owned v1.6.x config automatically: v1.7 adopts a known A4 profile and
# archives the legacy file for manual reference instead.
ACTIVE_CONFIG=/data/adb/modules/a4_media_rm_compat/config.conf
LEGACY_CONFIG=/data/adb/a4-ram-guard/config.conf
LEGACY_BACKUP=/data/adb/a4-ram-guard/config.pre-v1.7.0.bak
if [ -f "$ACTIVE_CONFIG" ] && [ "$ACTIVE_CONFIG" != "$MODPATH/config.conf" ]; then
  _active_schema=$(sed -n 's/^CONFIG_VERSION=//p' "$ACTIVE_CONFIG" 2>/dev/null | head -n1)
  case "$_active_schema" in
    17[0-9]|1[89][0-9]|[2-9][0-9][0-9])
      cp -f "$ACTIVE_CONFIG" "$MODPATH/config.conf" 2>/dev/null || abort "! Could not preserve existing v1.7+ config"
      set_perm "$MODPATH/config.conf" 0 0 0600
      ui_print "- Preserved existing module config"
      ;;
  esac
fi
if [ -f "$LEGACY_CONFIG" ]; then
  mkdir -p /data/adb/a4-ram-guard 2>/dev/null || true
  cp -f "$LEGACY_CONFIG" "$LEGACY_BACKUP" 2>/dev/null || true
  chmod 600 "$LEGACY_BACKUP" 2>/dev/null || true
  ui_print "- Archived legacy runtime config: $LEGACY_BACKUP"
fi

ui_print "- Persistent config: /data/adb/modules/a4_media_rm_compat/config.conf"
ui_print "- v1.7 default ZRAM boot target: 384 MiB (set 0 for vendor size)"
ui_print "- Automatic VM tuning remains OFF"
ui_print "- Boot ZRAM resize is journalled, verified and rollback-capable"
ui_print "- Media sepolicy remains native; no live magiskpolicy loader"
ui_print "- Global SELinux remains Enforcing"
ui_print "- Reboot required"

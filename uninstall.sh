#!/system/bin/sh
MODDIR=${0%/*}
BASE=/data/adb/a4-ram-guard
CLI="$BASE/a4-ram-guard.sh"
LEGACY=/data/adb/service.d/99-a4-ram-guard.sh

# Stop only this daemon. Never discard an unresolved ZRAM transaction:
# its journal is required for diagnosis/recovery and a reboot restores vendor
# runtime defaults independently. VM baseline restore is best-effort only.
if [ -x "$CLI" ]; then
    "$CLI" stop >/dev/null 2>&1 || true
    "$CLI" restore >/dev/null 2>&1 || true
fi
rm -f "$LEGACY" 2>/dev/null || true
PRESERVE=/data/adb/a4-ram-guard-uninstall-recovery
if [ -r "$MODDIR/config.conf" ]; then
    mkdir -p "$PRESERVE" 2>/dev/null || true
    chmod 700 "$PRESERVE" 2>/dev/null || true
    cp -f "$MODDIR/config.conf" "$PRESERVE/config.conf" 2>/dev/null || true
    chmod 600 "$PRESERVE/config.conf" 2>/dev/null || true
fi
if [ -r "$BASE/zram-transaction.state" ]; then
    mkdir -p "$PRESERVE" 2>/dev/null || exit 0
    chmod 700 "$PRESERVE" 2>/dev/null || true
    cp -f "$BASE/zram-transaction.state" "$PRESERVE/" 2>/dev/null || exit 0
    [ -r "$BASE/zram-baseline.state" ] && cp -f "$BASE/zram-baseline.state" "$PRESERVE/" 2>/dev/null || true
    [ -r "$BASE/zram-transaction.last" ] && cp -f "$BASE/zram-transaction.last" "$PRESERVE/" 2>/dev/null || true
fi
rm -rf "$BASE" 2>/dev/null || true
exit 0

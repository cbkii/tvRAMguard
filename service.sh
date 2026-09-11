#!/system/bin/sh
# v1.7.0 Magisk late_start handoff. This service never modifies SELinux.
# It deploys the current CLI/daemon atomically, records status, forks the
# bounded boot-aware daemon entrypoint, then exits.

MODDIR=${0%/*}
BASE=/data/adb/a4-ram-guard
CLI="$BASE/a4-ram-guard.sh"
DAEMON="$BASE/a4rg-daemon.sh"
SRC_CLI="$MODDIR/a4-ram-guard.sh"
SRC_DAEMON="$MODDIR/a4rg-daemon.sh"
MOD_CONFIG="$MODDIR/config.conf"
RUNTIME_CONFIG="$BASE/config.conf"
LEGACY=/data/adb/service.d/99-a4-ram-guard.sh
STATUS="$BASE/boot-status.state"
BB=/data/adb/magisk/busybox

umask 077

write_status() {
    _stage="$1"; _rc="${2:-0}"; _tmp="$STATUS.tmp.$$"
    mkdir -p "$BASE" 2>/dev/null || return 1
    {
        echo "version=1.7.0"
        echo "stage=$_stage"
        echo "rc=$_rc"
    } > "$_tmp" 2>/dev/null || return 1
    chmod 600 "$_tmp" 2>/dev/null || true
    mv -f "$_tmp" "$STATUS" 2>/dev/null || { rm -f "$_tmp"; return 1; }
}

find_bb() {
    [ -x "$BB" ] && return 0
    _mp="$(magisk --path 2>/dev/null)"
    [ -n "$_mp" ] && [ -x "$_mp/busybox" ] || return 1
    BB="$_mp/busybox"
}

deploy() {
    _src="$1"; _dst="$2"; _tmp="$_dst.new.$$"
    [ -f "$_src" ] || return 1
    _same=0
    if [ -f "$_dst" ] && find_bb; then
        "$BB" cmp -s "$_src" "$_dst" >/dev/null 2>&1 && _same=1
    fi
    if [ "$_same" -eq 1 ]; then
        chmod 700 "$_dst" 2>/dev/null || true
        return 0
    fi
    cp -f "$_src" "$_tmp" 2>/dev/null || return 1
    chmod 700 "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }
    mv -f "$_tmp" "$_dst" 2>/dev/null || { rm -f "$_tmp"; return 1; }
}

sync_config() {
    _tmp="$RUNTIME_CONFIG.new.$$"
    [ -f "$MOD_CONFIG" ] || return 1
    cp -f "$MOD_CONFIG" "$_tmp" 2>/dev/null || return 1
    chmod 600 "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }
    mv -f "$_tmp" "$RUNTIME_CONFIG" 2>/dev/null || { rm -f "$_tmp"; return 1; }
}

mkdir -p "$BASE" "$BASE/logs" 2>/dev/null || { write_status mkdir_failed 10; exit 0; }
chmod 700 "$BASE" "$BASE/logs" 2>/dev/null || true

# A legacy independent boot launcher can race the integrated daemon. It should
# already have been removed by customize.sh; fail closed if it cannot be removed.
rm -f "$LEGACY" 2>/dev/null || true
if [ -e "$LEGACY" ]; then
    write_status legacy_service_conflict 11 >/dev/null 2>&1 || true
    exit 0
fi

deploy "$SRC_CLI" "$CLI" || { write_status deploy_cli_failed 12 >/dev/null 2>&1 || true; exit 0; }
deploy "$SRC_DAEMON" "$DAEMON" || { write_status deploy_daemon_failed 13 >/dev/null 2>&1 || true; exit 0; }
sync_config || { write_status config_sync_failed 14 >/dev/null 2>&1 || true; exit 0; }

# Validate/migrate the private runtime copy. The module-root config remains the
# persistent source of truth and is recopied on every boot. A failure is recorded but does not make the
# monitor disappear: its parser safely falls back to bounded defaults.
_mig_rc=0
"$CLI" migrate-config >/dev/null 2>&1 || _mig_rc=$?
if [ "$_mig_rc" -ne 0 ]; then
    write_status config_migration_warning "$_mig_rc" >/dev/null 2>&1 || true
else
    write_status daemon_handoff 0 >/dev/null 2>&1 || true
fi

"$DAEMON" service-entry >/dev/null 2>&1 &
exit 0

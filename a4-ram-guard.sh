#!/system/bin/sh
# A4 RAM Guard CLI v1.7.0 + A4 ZRAM boot-resize patch p3
# p3: verified swapoff semantics + configurable timeout for slow A4 zram swapoff.
#
# Full on-demand control/diagnostics companion to the tiny v1.6.1 daemon.
# No monitoring loop lives in this file.

VERSION="1.7.0"
CONFIG_SCHEMA=170
BASE="${A4RG_BASE:-/data/adb/a4-ram-guard}"
BIN="$BASE/a4-ram-guard.sh"
DAEMON="$BASE/a4rg-daemon.sh"
CONF="$BASE/config.conf"
STATE="$BASE/baseline.state"
ZSTATE="$BASE/zram-baseline.state"
VM_OWNER="$BASE/vm-owner.state"
VM_SUSPEND="$BASE/vm-mutation-suspended.state"
ZTX="$BASE/zram-transaction.state"
ZTX_LAST="$BASE/zram-transaction.last"
LOCKDIR="$BASE/daemon.lock"
LOCKOWNER="$LOCKDIR/owner"
HEALTH="$BASE/health.state"
LOGDIR="$BASE/logs"
LOG="$LOGDIR/guard.log"
SERVICE_D="/data/adb/service.d/99-a4-ram-guard.sh"
BOOT_STATUS="$BASE/boot-status.state"
ENTRY_STATUS="$BASE/service-entry.state"
MODULES_ROOT="${A4RG_MODULES_ROOT:-/data/adb/modules}"
SERVICE_D_ROOT="${A4RG_SERVICE_D_ROOT:-/data/adb/service.d}"
POST_FS_DATA_D_ROOT="${A4RG_POST_FS_DATA_D_ROOT:-/data/adb/post-fs-data.d}"
VM_SWAPPINESS_PATH="${A4RG_VM_SWAPPINESS_PATH:-/proc/sys/vm/swappiness}"
VM_PAGE_CLUSTER_PATH="${A4RG_VM_PAGE_CLUSTER_PATH:-/proc/sys/vm/page-cluster}"
EXPECTED_POLICY_SHA256="bfc3af208343913b1bf1341bdfa3ae42427d3a84e5787f151f951709492434bb"

MAX_HEAVY_PACKAGES=8
MAX_RECLAIM_PACKAGES=16
MAX_PACKAGE_LEN=128
MEM_SCAN_MAX_DEPTH=4
MEM_SCAN_MAX_FILES=16
MEM_SCAN_MAX_BYTES=65536

EXPECT_SDK=28
EXPECT_DEVICE="xiaoyushan"
EXPECT_PRODUCT="xiaoyushan_emT"
EXPECT_HARDWARE="m7322"
EXPECT_BOARD="m7322"
EXPECT_ABI="armeabi-v7a"

# Monitor defaults.
HEAVY_PACKAGES="com.stremio.one org.xbmc.kodi"
IDLE_SEC=30
HEAVY_SEC=10
PRESSURE_SEC=5
FOREGROUND_CACHE_SEC=20
PLAYBACK_HEARTBEAT_SEC=60
IDLE_HEARTBEAT_SEC=300
DETAIL_PLAYBACK_SEC=300
WARN_AVAILABLE_PERCENT=15
CRITICAL_AVAILABLE_PERCENT=8
EMERGENCY_AVAILABLE_PERCENT=5
PRESSURE_SUSTAIN_SAMPLES=2
SWAP_LOW_FREE_PERCENT=15
SWAP_STARVED_FREE_PERCENT=5
LOG_MAX_KB=2048

# On-demand functionality defaults.
AUTO_TUNE_ZRAM=0
SWAPPINESS_TARGET=100
PAGE_CLUSTER_TARGET=0
RECLAIM_PACKAGES=""
PREPARE_SETTLE_SEC=2
ZRAM_EXPERIMENT_TARGET_MB=384
ZRAM_RESIZE_MAX_USED_KB=8192
ZRAM_BOOT_MAX_USED_KB=32768
ZRAM_RESIZE_MIN_AVAIL_PERCENT=25
ZRAM_SWAPOFF_RESERVE_KB=131072
ZRAM_SWAPOFF_TIMEOUT_SEC=45
ZRAM_RESIZE_AT_BOOT_MB=384

BB=""

say() { printf '%s\n' "$*"; }

validate_base_path() {
    case "$BASE" in
        /data/adb/a4-ram-guard) : ;;
        /tmp/a4rg-test-*|/data/local/tmp/a4rg-test-*) [ "${A4RG_SKIP_IDENTITY:-0}" = 1 ] || { say "ERROR: test A4RG_BASE requires A4RG_SKIP_IDENTITY=1"; return 1; } ;;
        *) say "ERROR: unsafe A4RG_BASE: $BASE"; return 1 ;;
    esac
    if [ "$MODULES_ROOT" != /data/adb/modules ]; then
        case "$MODULES_ROOT" in /tmp/a4rg-test-*|/data/local/tmp/a4rg-test-*) [ "${A4RG_SKIP_IDENTITY:-0}" = 1 ] || return 1 ;; *) return 1 ;; esac
    fi
    if [ "$SERVICE_D_ROOT" != /data/adb/service.d ]; then
        case "$SERVICE_D_ROOT" in /tmp/a4rg-test-*|/data/local/tmp/a4rg-test-*) [ "${A4RG_SKIP_IDENTITY:-0}" = 1 ] || return 1 ;; *) return 1 ;; esac
    fi
    if [ "$POST_FS_DATA_D_ROOT" != /data/adb/post-fs-data.d ]; then
        case "$POST_FS_DATA_D_ROOT" in /tmp/a4rg-test-*|/data/local/tmp/a4rg-test-*) [ "${A4RG_SKIP_IDENTITY:-0}" = 1 ] || return 1 ;; *) return 1 ;; esac
    fi
    if [ "$VM_SWAPPINESS_PATH" != /proc/sys/vm/swappiness ] || [ "$VM_PAGE_CLUSTER_PATH" != /proc/sys/vm/page-cluster ]; then
        [ "${A4RG_SKIP_IDENTITY:-0}" = 1 ] || { say "ERROR: VM path overrides are test-only"; return 1; }
    fi
    return 0
}

identity_values() {
    ID_SDK=$(getprop ro.build.version.sdk 2>/dev/null)
    ID_DEVICE=$(getprop ro.product.device 2>/dev/null)
    ID_PRODUCT=$(getprop ro.product.name 2>/dev/null)
    ID_HARDWARE=$(getprop ro.hardware 2>/dev/null)
    ID_BOARD=$(getprop ro.board.platform 2>/dev/null)
    ID_ABI=$(getprop ro.product.cpu.abi 2>/dev/null)
    ID_BUILD=$(getprop ro.build.fingerprint 2>/dev/null)
    ID_KERNEL=$(uname -r 2>/dev/null)
}

identity_ok() {
    [ "${A4RG_SKIP_IDENTITY:-0}" = 1 ] && return 0
    identity_values
    [ "$ID_SDK" = "$EXPECT_SDK" ] &&
    [ "$ID_DEVICE" = "$EXPECT_DEVICE" ] &&
    [ "$ID_PRODUCT" = "$EXPECT_PRODUCT" ] &&
    [ "$ID_HARDWARE" = "$EXPECT_HARDWARE" ] &&
    [ "$ID_BOARD" = "$EXPECT_BOARD" ]
}

need_a4() {
    identity_ok && return 0
    say "REFUSED: exact A4 identity mismatch"
    identity_values
    say "sdk=${ID_SDK:-?} device=${ID_DEVICE:-?} product=${ID_PRODUCT:-?}"
    say "hardware=${ID_HARDWARE:-?} board=${ID_BOARD:-?} abi=${ID_ABI:-?}"
    return 2
}

is_uint() {
    case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
}
is_int() {
    case "${1:-}" in
        ''|'-'|*[!0-9-]*) return 1 ;;
        -*) is_uint "${1#-}" ;;
        *) is_uint "$1" ;;
    esac
}
valid_range() {
    _v="$1"; _min="$2"; _max="$3"
    is_uint "$_v" || return 1
    [ "$_v" -ge "$_min" ] 2>/dev/null && [ "$_v" -le "$_max" ] 2>/dev/null
}
is_root() { [ "$(id -u 2>/dev/null)" = 0 ]; }
need_root() {
    is_root && return 0
    say "ERROR: root required. Run through adb shell su -c '...'"
    return 1
}

find_busybox() {
    if [ -x /data/adb/magisk/busybox ]; then BB=/data/adb/magisk/busybox; return 0; fi
    _mp=$(magisk --path 2>/dev/null)
    if [ -n "$_mp" ] && [ -x "$_mp/busybox" ]; then BB="$_mp/busybox"; return 0; fi
    BB=""; return 1
}
bounded() {
    _sec="$1"; shift
    find_busybox >/dev/null 2>&1 || true
    if [ -n "$BB" ]; then "$BB" timeout "$_sec" "$@"; return $?; fi
    command -v timeout >/dev/null 2>&1 || return 125
    timeout "$_sec" "$@"
}
tool() {
    _sec="$1"; _name="$2"; shift 2
    if command -v "$_name" >/dev/null 2>&1; then bounded "$_sec" "$_name" "$@"; return $?; fi
    find_busybox >/dev/null 2>&1 || return 127
    [ -n "$BB" ] || return 127
    "$BB" timeout "$_sec" "$BB" "$_name" "$@"
}

sanitize_pkg_list() {
    _in="${1:-}"
    _max="${2:-$MAX_HEAVY_PACKAGES}"
    SANITIZED=""
    _count=0
    valid_range "$_max" 1 32 || _max="$MAX_HEAVY_PACKAGES"

    for _item in $_in; do
        [ "$_count" -ge "$_max" ] && break
        [ "${#_item}" -le "$MAX_PACKAGE_LEN" ] || continue
        case "$_item" in ''|*[!A-Za-z0-9._:-]*|[!A-Za-z0-9]*) continue ;; esac
        _seen=0
        for _old in $SANITIZED; do [ "$_old" = "$_item" ] && { _seen=1; break; }; done
        [ "$_seen" -eq 1 ] && continue
        SANITIZED="${SANITIZED}${SANITIZED:+ }$_item"
        _count=$((_count + 1))
    done
}


ensure_dirs() {
    mkdir -p "$BASE" "$LOGDIR" 2>/dev/null || return 1
    chmod 700 "$BASE" "$LOGDIR" 2>/dev/null || true
}

read_config() {
    [ -r "$CONF" ] || return 0
    while IFS='=' read -r _k _val; do
        case "$_k" in ''|'#'*) continue ;; esac
        case "$_val" in
            \"*\") _val=${_val#\"}; _val=${_val%\"} ;;
            \'*\') _val=${_val#\'}; _val=${_val%\'} ;;
        esac
        case "$_k" in
            HEAVY_PACKAGES) sanitize_pkg_list "$_val" "$MAX_HEAVY_PACKAGES"; [ -n "$SANITIZED" ] && HEAVY_PACKAGES="$SANITIZED" ;;
            IDLE_SEC) valid_range "$_val" 15 300 && IDLE_SEC=$_val ;;
            HEAVY_SEC) valid_range "$_val" 5 60 && HEAVY_SEC=$_val ;;
            PRESSURE_SEC) valid_range "$_val" 5 30 && PRESSURE_SEC=$_val ;;
            FOREGROUND_CACHE_SEC) valid_range "$_val" 10 120 && FOREGROUND_CACHE_SEC=$_val ;;
            PLAYBACK_HEARTBEAT_SEC) valid_range "$_val" 30 600 && PLAYBACK_HEARTBEAT_SEC=$_val ;;
            IDLE_HEARTBEAT_SEC) valid_range "$_val" 60 1800 && IDLE_HEARTBEAT_SEC=$_val ;;
            DETAIL_PLAYBACK_SEC) valid_range "$_val" 120 1800 && DETAIL_PLAYBACK_SEC=$_val ;;
            WARN_AVAILABLE_PERCENT) valid_range "$_val" 5 50 && WARN_AVAILABLE_PERCENT=$_val ;;
            CRITICAL_AVAILABLE_PERCENT) valid_range "$_val" 2 30 && CRITICAL_AVAILABLE_PERCENT=$_val ;;
            EMERGENCY_AVAILABLE_PERCENT) valid_range "$_val" 1 20 && EMERGENCY_AVAILABLE_PERCENT=$_val ;;
            PRESSURE_SUSTAIN_SAMPLES) valid_range "$_val" 1 12 && PRESSURE_SUSTAIN_SAMPLES=$_val ;;
            SWAP_LOW_FREE_PERCENT) valid_range "$_val" 1 50 && SWAP_LOW_FREE_PERCENT=$_val ;;
            SWAP_STARVED_FREE_PERCENT) valid_range "$_val" 1 25 && SWAP_STARVED_FREE_PERCENT=$_val ;;
            LOG_MAX_KB) valid_range "$_val" 512 8192 && LOG_MAX_KB=$_val ;;
            AUTO_TUNE_ZRAM) case "$_val" in 0|1) AUTO_TUNE_ZRAM=$_val ;; esac ;;
            SWAPPINESS_TARGET) valid_range "$_val" 0 200 && SWAPPINESS_TARGET=$_val ;;
            PAGE_CLUSTER_TARGET) valid_range "$_val" 0 31 && PAGE_CLUSTER_TARGET=$_val ;;
            RECLAIM_PACKAGES) sanitize_pkg_list "$_val" "$MAX_RECLAIM_PACKAGES"; RECLAIM_PACKAGES="$SANITIZED" ;;
            PREPARE_SETTLE_SEC) valid_range "$_val" 0 30 && PREPARE_SETTLE_SEC=$_val ;;
            ZRAM_EXPERIMENT_TARGET_MB) valid_range "$_val" 256 1024 && ZRAM_EXPERIMENT_TARGET_MB=$_val ;;
            ZRAM_RESIZE_MAX_USED_KB) valid_range "$_val" 0 65536 && ZRAM_RESIZE_MAX_USED_KB=$_val ;;
            ZRAM_BOOT_MAX_USED_KB) valid_range "$_val" 0 131072 && ZRAM_BOOT_MAX_USED_KB=$_val ;;
            ZRAM_RESIZE_MIN_AVAIL_PERCENT) valid_range "$_val" 10 80 && ZRAM_RESIZE_MIN_AVAIL_PERCENT=$_val ;;
            ZRAM_SWAPOFF_RESERVE_KB) valid_range "$_val" 65536 524288 && ZRAM_SWAPOFF_RESERVE_KB=$_val ;;
            ZRAM_SWAPOFF_TIMEOUT_SEC) valid_range "$_val" 10 120 && ZRAM_SWAPOFF_TIMEOUT_SEC=$_val ;;
            ZRAM_RESIZE_AT_BOOT_MB)
                if [ "$_val" = 0 ]; then ZRAM_RESIZE_AT_BOOT_MB=0
                elif valid_range "$_val" 256 1024; then ZRAM_RESIZE_AT_BOOT_MB=$_val
                fi
                ;;
            *) : ;;
        esac
    done < "$CONF"

    [ "$HEAVY_SEC" -le "$IDLE_SEC" ] 2>/dev/null || { HEAVY_SEC=10; IDLE_SEC=30; }
    [ "$PRESSURE_SEC" -le "$HEAVY_SEC" ] 2>/dev/null || PRESSURE_SEC=5
    [ "$FOREGROUND_CACHE_SEC" -ge "$HEAVY_SEC" ] 2>/dev/null || FOREGROUND_CACHE_SEC="$HEAVY_SEC"
    [ "$PLAYBACK_HEARTBEAT_SEC" -ge "$HEAVY_SEC" ] 2>/dev/null || PLAYBACK_HEARTBEAT_SEC=60
    [ "$IDLE_HEARTBEAT_SEC" -ge "$IDLE_SEC" ] 2>/dev/null || IDLE_HEARTBEAT_SEC=300
    [ "$DETAIL_PLAYBACK_SEC" -ge "$PLAYBACK_HEARTBEAT_SEC" ] 2>/dev/null || DETAIL_PLAYBACK_SEC=300
    if [ "$WARN_AVAILABLE_PERCENT" -le "$CRITICAL_AVAILABLE_PERCENT" ] 2>/dev/null ||
       [ "$CRITICAL_AVAILABLE_PERCENT" -le "$EMERGENCY_AVAILABLE_PERCENT" ] 2>/dev/null; then
        WARN_AVAILABLE_PERCENT=15; CRITICAL_AVAILABLE_PERCENT=8; EMERGENCY_AVAILABLE_PERCENT=5
    fi
    [ "$SWAP_STARVED_FREE_PERCENT" -le "$SWAP_LOW_FREE_PERCENT" ] 2>/dev/null || SWAP_STARVED_FREE_PERCENT=5
}


known_config_key() {
    case "$1" in
        CONFIG_VERSION|HEAVY_PACKAGES|IDLE_SEC|HEAVY_SEC|PRESSURE_SEC|FOREGROUND_CACHE_SEC|PLAYBACK_HEARTBEAT_SEC|IDLE_HEARTBEAT_SEC|DETAIL_PLAYBACK_SEC|WARN_AVAILABLE_PERCENT|CRITICAL_AVAILABLE_PERCENT|EMERGENCY_AVAILABLE_PERCENT|PRESSURE_SUSTAIN_SAMPLES|SWAP_LOW_FREE_PERCENT|SWAP_STARVED_FREE_PERCENT|LOG_MAX_KB|AUTO_TUNE_ZRAM|SWAPPINESS_TARGET|PAGE_CLUSTER_TARGET|RECLAIM_PACKAGES|PREPARE_SETTLE_SEC|ZRAM_EXPERIMENT_TARGET_MB|ZRAM_RESIZE_MAX_USED_KB|ZRAM_BOOT_MAX_USED_KB|ZRAM_RESIZE_MIN_AVAIL_PERCENT|ZRAM_SWAPOFF_RESERVE_KB|ZRAM_SWAPOFF_TIMEOUT_SEC|ZRAM_RESIZE_AT_BOOT_MB) return 0 ;;
        *) return 1 ;;
    esac
}

write_config_atomic() {
    _tmp="$CONF.tmp.$$"
    umask 077
    cat > "$_tmp" <<EOF
# A4 RAM Guard configuration - schema $CONFIG_SCHEMA
CONFIG_VERSION=$CONFIG_SCHEMA

# Continuous monitor.
HEAVY_PACKAGES="$HEAVY_PACKAGES"
IDLE_SEC=$IDLE_SEC
HEAVY_SEC=$HEAVY_SEC
PRESSURE_SEC=$PRESSURE_SEC
FOREGROUND_CACHE_SEC=$FOREGROUND_CACHE_SEC
PLAYBACK_HEARTBEAT_SEC=$PLAYBACK_HEARTBEAT_SEC
IDLE_HEARTBEAT_SEC=$IDLE_HEARTBEAT_SEC
DETAIL_PLAYBACK_SEC=$DETAIL_PLAYBACK_SEC

WARN_AVAILABLE_PERCENT=$WARN_AVAILABLE_PERCENT
CRITICAL_AVAILABLE_PERCENT=$CRITICAL_AVAILABLE_PERCENT
EMERGENCY_AVAILABLE_PERCENT=$EMERGENCY_AVAILABLE_PERCENT
PRESSURE_SUSTAIN_SAMPLES=$PRESSURE_SUSTAIN_SAMPLES
SWAP_LOW_FREE_PERCENT=$SWAP_LOW_FREE_PERCENT
SWAP_STARVED_FREE_PERCENT=$SWAP_STARVED_FREE_PERCENT
LOG_MAX_KB=$LOG_MAX_KB

# Monitor-only by default. Set to 1 only after deliberate evidence-based choice.
AUTO_TUNE_ZRAM=$AUTO_TUNE_ZRAM
SWAPPINESS_TARGET=$SWAPPINESS_TARGET
PAGE_CLUSTER_TARGET=$PAGE_CLUSTER_TARGET

# Explicit pre-playback reclaim only; protected apps are refused.
RECLAIM_PACKAGES="$RECLAIM_PACKAGES"
PREPARE_SETTLE_SEC=$PREPARE_SETTLE_SEC

# Explicit ZRAM A/B experiment controls. Normal daemon never resizes ZRAM.
ZRAM_EXPERIMENT_TARGET_MB=$ZRAM_EXPERIMENT_TARGET_MB
ZRAM_RESIZE_MAX_USED_KB=$ZRAM_RESIZE_MAX_USED_KB
ZRAM_BOOT_MAX_USED_KB=$ZRAM_BOOT_MAX_USED_KB
ZRAM_RESIZE_MIN_AVAIL_PERCENT=$ZRAM_RESIZE_MIN_AVAIL_PERCENT
ZRAM_SWAPOFF_RESERVE_KB=$ZRAM_SWAPOFF_RESERVE_KB
ZRAM_SWAPOFF_TIMEOUT_SEC=$ZRAM_SWAPOFF_TIMEOUT_SEC
ZRAM_RESIZE_AT_BOOT_MB=$ZRAM_RESIZE_AT_BOOT_MB
EOF

    # Preserve syntactically safe unknown keys so a downgrade/forward migration
    # does not silently destroy settings introduced by another compatible build.
    if [ -r "$CONF" ]; then
        _unknown_header=0
        while IFS='=' read -r _uk _uv; do
            case "$_uk" in ''|'#'*|*[!A-Za-z0-9_]*) continue ;; esac
            case "$_uk" in [A-Za-z_]*) : ;; *) continue ;; esac
            known_config_key "$_uk" && continue
            [ "$_unknown_header" -eq 1 ] || { printf '\n# Preserved unknown keys from previous schema.\n' >> "$_tmp"; _unknown_header=1; }
            printf '%s=%s\n' "$_uk" "$_uv" >> "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }
        done < "$CONF"
    fi
    chmod 600 "$_tmp" 2>/dev/null || true
    mv -f "$_tmp" "$CONF" 2>/dev/null || { rm -f "$_tmp"; return 1; }
}

config_version() {
    CONFIG_FOUND_VERSION=""
    [ -r "$CONF" ] || return 0
    while IFS='=' read -r _cv_k _cv_v; do
        [ "$_cv_k" = CONFIG_VERSION ] && { CONFIG_FOUND_VERSION="$_cv_v"; return 0; }
    done < "$CONF"
}

bounded_backup() {
    _bb_src="$1"; _bb_dst="$2"
    [ -f "$_bb_src" ] || return 0
    rm -f "$_bb_dst.prev" 2>/dev/null || true
    [ -f "$_bb_dst" ] && mv -f "$_bb_dst" "$_bb_dst.prev" 2>/dev/null || true
    cp -p "$_bb_src" "$_bb_dst" 2>/dev/null || cp "$_bb_src" "$_bb_dst" 2>/dev/null
}

migrate_config() {
    ensure_dirs || return 1
    if [ ! -f "$CONF" ]; then
        write_config_atomic
        return $?
    fi

    config_version
    [ "$CONFIG_FOUND_VERSION" = "$CONFIG_SCHEMA" ] && return 0
    read_config

    case "$CONFIG_FOUND_VERSION" in
        150|151|160|161) : ;;  # v1.5+ mutation settings were opt-in; preserve deliberate choices.
        *)
            AUTO_TUNE_ZRAM=0
            ZRAM_RESIZE_AT_BOOT_MB=0
            LOG_MAX_KB=2048
            ;;
    esac

    _backup="$CONF.pre-v1.7.0.bak"
    bounded_backup "$CONF" "$_backup" || return 1
    write_config_atomic || return 1
    say "Migrated config schema ${CONFIG_FOUND_VERSION:-unknown} -> $CONFIG_SCHEMA"
    say "Backup: $_backup"
}


proc_start_ticks() {
    _pst_pid="$1"; PROC_START_TICKS=""
    [ -r "/proc/$_pst_pid/stat" ] || return 1
    IFS= read -r _pst_line < "/proc/$_pst_pid/stat" 2>/dev/null || return 1
    _pst_rest=${_pst_line##*) }
    set -- $_pst_rest
    PROC_START_TICKS=${20:-}
    is_uint "$PROC_START_TICKS"
}

owner_values() {
    OWNER_PID=""; OWNER_START=""
    [ -r "$LOCKOWNER" ] || return 1
    while IFS='=' read -r _k _v; do
        case "$_k" in
            pid) OWNER_PID=$_v ;;
            start_ticks) OWNER_START=$_v ;;
        esac
    done < "$LOCKOWNER"
    is_uint "$OWNER_PID" && is_uint "$OWNER_START"
}

daemon_alive() {
    owner_values || return 1
    [ -d "/proc/$OWNER_PID" ] || return 1
    proc_start_ticks "$OWNER_PID" || return 1
    [ "$PROC_START_TICKS" = "$OWNER_START" ]
}

start_daemon() {
    need_root || return 1
    need_a4 || return $?
    migrate_config || return 1
    [ -x "$DAEMON" ] || { say "ERROR: daemon not installed: $DAEMON"; return 1; }
    daemon_alive && { say "Already running: pid $OWNER_PID"; return 0; }
    /system/bin/sh "$DAEMON" run >/dev/null 2>&1 </dev/null &
    _i=0
    while [ "$_i" -lt 6 ]; do
        sleep 1
        daemon_alive && { say "Started A4 RAM Guard pid=$OWNER_PID"; return 0; }
        _i=$((_i + 1))
    done
    say "ERROR: daemon did not become ready"
    return 1
}

stop_daemon() {
    need_root || return 1
    if ! daemon_alive; then
        rm -rf "$LOCKDIR" 2>/dev/null || true
        say "A4 RAM Guard is not running"
        return 0
    fi
    _pid=$OWNER_PID
    kill "$_pid" 2>/dev/null || true
    _i=0
    while [ "$_i" -lt 8 ]; do
        daemon_alive || { say "Stopped A4 RAM Guard"; return 0; }
        sleep 1; _i=$((_i + 1))
    done
    daemon_alive && kill -9 "$_pid" 2>/dev/null || true
    sleep 1
    daemon_alive && { say "ERROR: daemon could not be stopped"; return 1; }
    rm -rf "$LOCKDIR" 2>/dev/null || true
    say "Stopped A4 RAM Guard"
}

mem_snapshot() {
    MEM_TOTAL_KB=0
    MEM_AVAIL_KB=0
    CMA_TOTAL_KB=-1
    CMA_FREE_KB=-1
    MEM_VALID=0
    MEM_TOTAL_SEEN=0
    MEM_AVAIL_SEEN=0
    [ -r /proc/meminfo ] || { AVAIL_PCT=0; return 0; }

    while read -r _k _v _u _r; do
        is_uint "$_v" || continue
        case "$_k" in
            MemTotal:) MEM_TOTAL_KB=$_v; MEM_TOTAL_SEEN=1 ;;
            MemAvailable:) MEM_AVAIL_KB=$_v; MEM_AVAIL_SEEN=1 ;;
            CmaTotal:) CMA_TOTAL_KB=$_v ;;
            CmaFree:) CMA_FREE_KB=$_v ;;
        esac
    done < /proc/meminfo 2>/dev/null

    if [ "$MEM_TOTAL_SEEN" -eq 1 ] 2>/dev/null &&
       [ "$MEM_AVAIL_SEEN" -eq 1 ] 2>/dev/null &&
       [ "$MEM_TOTAL_KB" -gt 0 ] 2>/dev/null; then
        AVAIL_PCT=$((MEM_AVAIL_KB * 100 / MEM_TOTAL_KB))
        MEM_VALID=1
    else
        AVAIL_PCT=0
    fi
}


swap_snapshot() {
    SWAP_TOTAL_KB=0; SWAP_USED_KB=0; SWAP_FREE_PCT=100
    _h=1
    while read -r _dev _type _size _used _prio _rest; do
        if [ "$_h" -eq 1 ]; then _h=0; continue; fi
        is_uint "$_size" || continue
        is_uint "$_used" || _used=0
        SWAP_TOTAL_KB=$((SWAP_TOTAL_KB + _size))
        SWAP_USED_KB=$((SWAP_USED_KB + _used))
    done < /proc/swaps 2>/dev/null
    if [ "$SWAP_TOTAL_KB" -gt 0 ]; then
        _free=$((SWAP_TOTAL_KB - SWAP_USED_KB)); [ "$_free" -lt 0 ] && _free=0
        SWAP_FREE_PCT=$((_free * 100 / SWAP_TOTAL_KB))
    fi
}

discover_active_zram() {
    ZR_DEV=""
    ZR_SYS=""
    ZR_NAME=""
    ZR_SIZE_KB=0
    ZR_USED_KB=0
    ZR_PRIO=-2
    ZR_COUNT=0

    _dz_header=1
    while read -r _dz_dev _dz_type _dz_size _dz_used _dz_prio _dz_rest; do
        if [ "$_dz_header" -eq 1 ]; then _dz_header=0; continue; fi
        case "$_dz_dev" in
            *zram*)
                ZR_COUNT=$((ZR_COUNT + 1))
                if [ "$ZR_COUNT" -eq 1 ]; then
                    ZR_DEV=$_dz_dev
                    ZR_NAME=${_dz_dev##*/}
                    ZR_SYS="/sys/block/$ZR_NAME"
                    ZR_SIZE_KB=${_dz_size:-0}
                    ZR_USED_KB=${_dz_used:-0}
                    ZR_PRIO=${_dz_prio:--2}
                fi
                ;;
        esac
    done < /proc/swaps 2>/dev/null

    [ "$ZR_COUNT" -eq 1 ] || {
        [ "$ZR_COUNT" -eq 0 ] && return 1
        return 2
    }
    is_uint "$ZR_SIZE_KB" || ZR_SIZE_KB=0
    is_uint "$ZR_USED_KB" || ZR_USED_KB=0
    return 0
}

active_zram() {
    discover_active_zram >/dev/null 2>&1
}


vm_identity_ok() {
    [ -r "$STATE" ] || return 1
    state_value "$STATE" VM_KERNEL || return 1; _vi_kernel=$STATE_VALUE
    state_value "$STATE" VM_BUILD || return 1; _vi_build=$STATE_VALUE
    state_value "$STATE" VM_DEVICE || return 1; _vi_device=$STATE_VALUE
    state_value "$STATE" VM_PRODUCT || return 1; _vi_product=$STATE_VALUE

    [ "$_vi_kernel" = "$(uname -r 2>/dev/null)" ] &&
    [ "$_vi_build" = "$(getprop ro.build.fingerprint 2>/dev/null)" ] &&
    [ "$_vi_device" = "$(getprop ro.product.device 2>/dev/null)" ] &&
    [ "$_vi_product" = "$(getprop ro.product.name 2>/dev/null)" ]
}

save_vm_baseline() {
    if [ -f "$STATE" ]; then
        vm_identity_ok && return 0
        rm -f "$STATE.stale" 2>/dev/null || true
        mv -f "$STATE" "$STATE.stale" 2>/dev/null || return 1
    fi

    _sw=""; _pc=""
    [ -r "$VM_SWAPPINESS_PATH" ] && IFS= read -r _sw < "$VM_SWAPPINESS_PATH"
    [ -r "$VM_PAGE_CLUSTER_PATH" ] && IFS= read -r _pc < "$VM_PAGE_CLUSTER_PATH"
    is_uint "$_sw" || return 1
    is_uint "$_pc" || return 1

    identity_values
    _tmp="$STATE.tmp.$$"
    {
        echo "SWAPPINESS_OLD=$_sw"
        echo "PAGE_CLUSTER_OLD=$_pc"
        echo "VM_KERNEL=$ID_KERNEL"
        echo "VM_BUILD=$ID_BUILD"
        echo "VM_DEVICE=$ID_DEVICE"
        echo "VM_PRODUCT=$ID_PRODUCT"
    } > "$_tmp" || return 1
    chmod 600 "$_tmp" 2>/dev/null || true
    mv -f "$_tmp" "$STATE" 2>/dev/null || { rm -f "$_tmp"; return 1; }
}


state_value() {
    _sv_file="$1"; _sv_key="$2"; STATE_VALUE=""
    [ -r "$_sv_file" ] || return 1
    while IFS='=' read -r _sv_k _sv_v; do
        [ "$_sv_k" = "$_sv_key" ] && { STATE_VALUE="$_sv_v"; return 0; }
    done < "$_sv_file"
    return 1
}

atomic_state_write() {
    _as_file="$1"; shift
    _as_tmp="$_as_file.tmp.$$"
    umask 077
    : > "$_as_tmp" 2>/dev/null || return 1
    for _as_line in "$@"; do
        printf '%s\n' "$_as_line" >> "$_as_tmp" 2>/dev/null || { rm -f "$_as_tmp"; return 1; }
    done
    chmod 600 "$_as_tmp" 2>/dev/null || true
    mv -f "$_as_tmp" "$_as_file" 2>/dev/null || { rm -f "$_as_tmp"; return 1; }
}

memory_writer_file() {
    _mwf="$1"
    [ -r "$_mwf" ] || return 1
    # Scan active code, not comments, and require an actual mutation shape.
    # Read-only diagnostics such as plain zramctl/sysctl queries are not owners.
    grep -Ev '^[[:space:]]*(#|$)' "$_mwf" 2>/dev/null | grep -Eiq \
        '(^|[;&|[:space:]])(swapoff|swapon|mkswap)([;&|[:space:]]|$)|(^|[;&|[:space:]])zramctl[[:space:]].*((--reset|--size|--algorithm|--streams|--mem-limit|--find)(=|[[:space:]]|$)|(^|[[:space:]])-[rSafm][^[:space:]]*)|(^|[;&|[:space:]])sysctl[[:space:]].*vm\.(swappiness|page-cluster|vfs_cache_pressure|extra_free_kbytes|watermark_scale_factor)[[:space:]]*=|((>|tee[[:space:]]+(-a[[:space:]]+)?) *[^#]*(/proc/sys/vm/(swappiness|page-cluster|vfs_cache_pressure|extra_free_kbytes|watermark_scale_factor)|/sys/([^[:space:]]*/)?zram[^[:space:]]*))'
}

memory_possible_writer_file() {
    _mpwf="$1"
    [ -r "$_mpwf" ] || return 1
    # Loading an arbitrary sysctl file may mutate owned VM keys even when the
    # referenced file cannot be statically resolved. Treat it as ambiguous.
    grep -Ev '^[[:space:]]*(#|$)' "$_mpwf" 2>/dev/null | grep -Eiq \
        '(^|[;&|[:space:]])sysctl[[:space:]][^#;&|]*(-p([[:space:]]|$)|--load([=[:space:]]|$))'
}

memory_conflict_add() {
    local _mca_class _mca_detail
    _mca_class="$1"; _mca_detail="$2"
    case "$_mca_class" in
        CONFIRMED_WRITER) MEM_CONFIRMED_COUNT=$((MEM_CONFIRMED_COUNT + 1)); MEM_OWNERSHIP_STATE=CONFIRMED_WRITER ;;
        POSSIBLE_WRITER)
            MEM_POSSIBLE_COUNT=$((MEM_POSSIBLE_COUNT + 1))
            [ "$MEM_OWNERSHIP_STATE" = CONFIRMED_WRITER ] || MEM_OWNERSHIP_STATE=POSSIBLE_WRITER
            ;;
        *) return 1 ;;
    esac
    MEM_CONFLICT_COUNT=$((MEM_CONFLICT_COUNT + 1))
    MEM_CONFLICT_REPORT="${MEM_CONFLICT_REPORT}${MEM_CONFLICT_REPORT:+\n}classification=$_mca_class $_mca_detail"
}

memory_helper_refs() {
    local _mhr_file _mhr_line _mhr_trim _mhr_rel
    _mhr_file="$1"
    grep -Ev '^[[:space:]]*(#|$)' "$_mhr_file" 2>/dev/null | while IFS= read -r _mhr_line; do
        case "$_mhr_line" in *'$MODDIR/'*|*'${MODDIR}/'*) : ;; *) continue ;; esac
        _mhr_trim=$(printf '%s\n' "$_mhr_line" | sed 's/^[[:space:]]*//')
        # Follow only simple, statically provable module-local delegation. A
        # mere data/config reference to $MODDIR is not an executable helper.
        case "$_mhr_trim" in
            '. '*|'source '*|'sh '*|'bash '*|'exec '*|'$MODDIR/'*|'"$MODDIR/'*|'${MODDIR}/'*|'"${MODDIR}/'*) : ;;
            *) continue ;;
        esac
        _mhr_rel=$(printf '%s\n' "$_mhr_line" | sed -n \
            -e 's/.*${MODDIR}\/\([A-Za-z0-9._\/-][A-Za-z0-9._\/-]*\).*/\1/p' \
            -e 's/.*$MODDIR\/\([A-Za-z0-9._\/-][A-Za-z0-9._\/-]*\).*/\1/p' | head -n 1)
        [ -n "$_mhr_rel" ] && printf 'C|%s\n' "$_mhr_rel"
    done
}

memory_scan_file() {
    local _msf_file _msf_moddir _msf_id _msf_depth _msf_cert _msf_label _msf_bytes _msf_class _msf_ref _msf_ref_cert _msf_rel _msf_child _msf_child_cert
    _msf_file="$1"; _msf_moddir="$2"; _msf_id="$3"; _msf_depth="$4"; _msf_cert="$5"; _msf_label="$6"
    case "|$MEM_SCAN_VISITED|" in *"|$_msf_file|"*) return 0 ;; esac
    if [ "$MEM_SCAN_FILE_COUNT" -ge "$MEM_SCAN_MAX_FILES" ] 2>/dev/null; then
        memory_conflict_add POSSIBLE_WRITER "module=$_msf_id file=$_msf_label reason=scan_file_limit"
        return 0
    fi
    MEM_SCAN_VISITED="${MEM_SCAN_VISITED}|$_msf_file"
    MEM_SCAN_FILE_COUNT=$((MEM_SCAN_FILE_COUNT + 1))
    if [ ! -r "$_msf_file" ]; then
        memory_conflict_add POSSIBLE_WRITER "module=$_msf_id file=$_msf_label reason=unreadable"
        return 0
    fi
    _msf_bytes=$(wc -c < "$_msf_file" 2>/dev/null)
    is_uint "$_msf_bytes" || _msf_bytes=0
    if [ "$_msf_bytes" -gt "$MEM_SCAN_MAX_BYTES" ] 2>/dev/null; then
        memory_conflict_add POSSIBLE_WRITER "module=$_msf_id file=$_msf_label reason=scan_byte_limit bytes=$_msf_bytes"
        return 0
    fi
    if memory_writer_file "$_msf_file"; then
        if [ "$_msf_cert" = C ]; then _msf_class=CONFIRMED_WRITER; else _msf_class=POSSIBLE_WRITER; fi
        memory_conflict_add "$_msf_class" "module=$_msf_id file=$_msf_label"
    elif memory_possible_writer_file "$_msf_file"; then
        memory_conflict_add POSSIBLE_WRITER "module=$_msf_id file=$_msf_label reason=indirect_sysctl_load"
    fi
    [ -n "$_msf_moddir" ] || return 0
    for _msf_ref in $(memory_helper_refs "$_msf_file"); do
        _msf_ref_cert=${_msf_ref%%'|'*}; _msf_rel=${_msf_ref#*'|'}
        [ -n "$_msf_rel" ] || continue
        case "$_msf_rel" in ..|../*|*/../*|*/..) memory_conflict_add POSSIBLE_WRITER "module=$_msf_id file=$_msf_label helper=$_msf_rel reason=outside_module"; continue ;; esac
        _msf_child="$_msf_moddir/$_msf_rel"
        _msf_child_cert=$_msf_ref_cert
        [ "$_msf_cert" = P ] && _msf_child_cert=P
        if [ "$_msf_depth" -ge "$MEM_SCAN_MAX_DEPTH" ] 2>/dev/null; then
            memory_conflict_add POSSIBLE_WRITER "module=$_msf_id file=$_msf_label helper=$_msf_rel reason=scan_depth_limit"
            continue
        fi
        memory_scan_file "$_msf_child" "$_msf_moddir" "$_msf_id" $((_msf_depth + 1)) "$_msf_child_cert" "$_msf_rel"
    done
}

memory_scan_module() {
    local _msm_dir _msm_id _msm_entry _msm_file
    _msm_dir="$1"; _msm_id=${_msm_dir##*/}
    MEM_SCAN_VISITED=""; MEM_SCAN_FILE_COUNT=0
    for _msm_entry in post-fs-data.sh service.sh; do
        _msm_file="$_msm_dir/$_msm_entry"
        [ -e "$_msm_file" ] || continue
        memory_scan_file "$_msm_file" "$_msm_dir" "$_msm_id" 0 C "$_msm_entry"
    done
}

memory_scan_general_root() {
    local _msgr_root _msgr_name _msgr_file
    _msgr_root="$1"; _msgr_name="$2"
    [ -d "$_msgr_root" ] || return 0
    for _msgr_file in "$_msgr_root"/*; do
        [ -f "$_msgr_file" ] || continue
        [ -x "$_msgr_file" ] || continue
        MEM_SCAN_VISITED=""; MEM_SCAN_FILE_COUNT=0
        memory_scan_file "$_msgr_file" "" "$_msgr_name" 0 C "${_msgr_file##*/}"
    done
}

memory_conflicts() {
    MEM_CONFLICT_COUNT=0
    MEM_CONFIRMED_COUNT=0
    MEM_POSSIBLE_COUNT=0
    MEM_OWNERSHIP_STATE=CLEAR
    MEM_CONFLICT_REPORT=""

    _mc_header=1
    while read -r _mc_dev _mc_type _mc_size _mc_used _mc_prio _mc_rest; do
        if [ "$_mc_header" -eq 1 ]; then _mc_header=0; continue; fi
        [ -n "$_mc_dev" ] || continue
        case "$_mc_dev" in *zram*) : ;; *) memory_conflict_add CONFIRMED_WRITER "type=non_zram_swap device=$_mc_dev" ;; esac
    done < /proc/swaps 2>/dev/null

    if [ -d "$MODULES_ROOT" ]; then
        for _mc_d in "$MODULES_ROOT"/*; do
            [ -d "$_mc_d" ] || continue
            _mc_id=${_mc_d##*/}
            [ "$_mc_id" = a4_media_rm_compat ] && continue
            [ -e "$_mc_d/disable" ] && continue
            [ -e "$_mc_d/remove" ] && continue
            memory_scan_module "$_mc_d"
        done
    fi
    memory_scan_general_root "$SERVICE_D_ROOT" service.d
    memory_scan_general_root "$POST_FS_DATA_D_ROOT" post-fs-data.d
    return 0
}

mutation_conflict_guard() {
    memory_conflicts
    [ "$MEM_OWNERSHIP_STATE" = CLEAR ] && return 0
    say "REFUSED: memory-policy ownership is not clear ($MEM_OWNERSHIP_STATE)"
    printf '%b\n' "$MEM_CONFLICT_REPORT"
    say "RAM Guard monitoring remains safe; disable the competing writer before A4RG mutations."
    return 2
}

vm_owner_write() {
    identity_values
    atomic_state_write "$VM_OWNER" \
        "schema=160" \
        "owner=a4rg" \
        "swappiness=$SWAPPINESS_TARGET" \
        "page_cluster=$PAGE_CLUSTER_TARGET" \
        "kernel=$ID_KERNEL" \
        "build=$ID_BUILD" \
        "device=$ID_DEVICE" \
        "product=$ID_PRODUCT"
}

vm_owner_identity_ok() {
    [ -r "$VM_OWNER" ] || return 1
    [ "${A4RG_SKIP_IDENTITY:-0}" = 1 ] && return 0
    state_value "$VM_OWNER" kernel || return 1; _vo_kernel=$STATE_VALUE
    state_value "$VM_OWNER" build || return 1; _vo_build=$STATE_VALUE
    state_value "$VM_OWNER" device || return 1; _vo_device=$STATE_VALUE
    state_value "$VM_OWNER" product || return 1; _vo_product=$STATE_VALUE
    [ "$_vo_kernel" = "$(uname -r 2>/dev/null)" ] &&
    [ "$_vo_build" = "$(getprop ro.build.fingerprint 2>/dev/null)" ] &&
    [ "$_vo_device" = "$(getprop ro.product.device 2>/dev/null)" ] &&
    [ "$_vo_product" = "$(getprop ro.product.name 2>/dev/null)" ]
}

vm_drift_check() {
    VM_DRIFT=0; VM_DRIFT_REASON=""
    [ -r "$VM_OWNER" ] || return 0
    vm_owner_identity_ok || { VM_DRIFT=1; VM_DRIFT_REASON="owner_identity_mismatch"; return 1; }
    state_value "$VM_OWNER" swappiness || { VM_DRIFT=1; VM_DRIFT_REASON="owner_state_invalid"; return 1; }; _vd_sw_exp=$STATE_VALUE
    state_value "$VM_OWNER" page_cluster || { VM_DRIFT=1; VM_DRIFT_REASON="owner_state_invalid"; return 1; }; _vd_pc_exp=$STATE_VALUE
    _vd_sw=""; _vd_pc=""
    [ -r "$VM_SWAPPINESS_PATH" ] && IFS= read -r _vd_sw < "$VM_SWAPPINESS_PATH"
    [ -r "$VM_PAGE_CLUSTER_PATH" ] && IFS= read -r _vd_pc < "$VM_PAGE_CLUSTER_PATH"
    if [ "$_vd_sw" != "$_vd_sw_exp" ] || [ "$_vd_pc" != "$_vd_pc_exp" ]; then
        VM_DRIFT=1
        VM_DRIFT_REASON="expected_swappiness=$_vd_sw_exp current_swappiness=${_vd_sw:-unreadable} expected_page_cluster=$_vd_pc_exp current_page_cluster=${_vd_pc:-unreadable}"
        return 1
    fi
    return 0
}

vm_suspend_for_drift() {
    [ "$VM_DRIFT" -eq 1 ] || return 0
    [ -f "$VM_SUSPEND" ] && return 0
    atomic_state_write "$VM_SUSPEND" \
        "schema=160" \
        "reason=EXTERNAL_WRITER_SUSPECTED" \
        "detail=$VM_DRIFT_REASON" \
        "time=$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo unknown)"
}

vm_prepare_current_identity() {
    [ -r "$VM_OWNER" ] || return 0
    vm_owner_identity_ok && return 0
    # A firmware/kernel transition implies a reboot, which restores vendor VM
    # defaults. Preserve stale ownership evidence but never apply its baseline.
    rm -f "$VM_OWNER.stale" "$VM_SUSPEND.stale" 2>/dev/null || true
    mv -f "$VM_OWNER" "$VM_OWNER.stale" 2>/dev/null || return 1
    if [ -f "$VM_SUSPEND" ]; then
        mv -f "$VM_SUSPEND" "$VM_SUSPEND.stale" 2>/dev/null || return 1
    fi
    say "Archived stale VM ownership from a previous firmware/kernel identity"
    return 0
}

vm_tune() {
    need_root || return 1
    need_a4 || return $?
    migrate_config || return 1
    read_config
    vm_prepare_current_identity || { say "ERROR: could not archive stale VM ownership state"; return 1; }
    if [ -r "$VM_OWNER" ] && ! vm_drift_check; then
        vm_suspend_for_drift >/dev/null 2>&1 || true
    fi
    [ ! -f "$VM_SUSPEND" ] || { say "REFUSED: VM mutation is suspended after configuration drift; run restore first"; return 2; }
    mutation_conflict_guard || return $?
    active_zram || { say "No active ZRAM; VM tuning skipped"; return 0; }
    save_vm_baseline || { say "ERROR: could not save VM baseline"; return 1; }

    _ok=1
    if [ -w "$VM_SWAPPINESS_PATH" ]; then
        printf '%s\n' "$SWAPPINESS_TARGET" > "$VM_SWAPPINESS_PATH" 2>/dev/null || _ok=0
    else _ok=0; fi
    if [ -w "$VM_PAGE_CLUSTER_PATH" ]; then
        printf '%s\n' "$PAGE_CLUSTER_TARGET" > "$VM_PAGE_CLUSTER_PATH" 2>/dev/null || _ok=0
    else _ok=0; fi

    _sw=NA; _pc=NA
    [ -r "$VM_SWAPPINESS_PATH" ] && IFS= read -r _sw < "$VM_SWAPPINESS_PATH"
    [ -r "$VM_PAGE_CLUSTER_PATH" ] && IFS= read -r _pc < "$VM_PAGE_CLUSTER_PATH"
    say "swappiness=$_sw page-cluster=$_pc"
    [ "$_sw" = "$SWAPPINESS_TARGET" ] || _ok=0
    [ "$_pc" = "$PAGE_CLUSTER_TARGET" ] || _ok=0
    if [ "$_ok" -ne 1 ]; then
        say "ERROR: VM tuning failed read-back verification; restoring saved baseline"
        restore_vm >/dev/null 2>&1 || say "WARN: immediate VM rollback failed; reboot restores vendor VM defaults"
        return 1
    fi
    vm_owner_write || { say "ERROR: tuned VM but could not persist ownership; restoring baseline"; restore_vm >/dev/null 2>&1 || true; return 1; }
    rm -f "$VM_SUSPEND" 2>/dev/null || true
    return 0
}

restore_vm() {
    need_a4 || return $?
    [ -f "$STATE" ] || { rm -f "$VM_OWNER" "$VM_SUSPEND" 2>/dev/null || true; say "No saved VM baseline"; return 0; }
    vm_identity_ok || {
        say "REFUSED: saved VM baseline belongs to another firmware/kernel or is legacy"
        say "A reboot restores vendor VM defaults; stale baseline is not applied."
        return 2
    }

    state_value "$STATE" SWAPPINESS_OLD || return 1; _sw=$STATE_VALUE
    state_value "$STATE" PAGE_CLUSTER_OLD || return 1; _pc=$STATE_VALUE
    _ok=1
    if is_uint "$_sw" && [ -w "$VM_SWAPPINESS_PATH" ]; then printf '%s\n' "$_sw" > "$VM_SWAPPINESS_PATH" 2>/dev/null || _ok=0; else _ok=0; fi
    if is_uint "$_pc" && [ -w "$VM_PAGE_CLUSTER_PATH" ]; then printf '%s\n' "$_pc" > "$VM_PAGE_CLUSTER_PATH" 2>/dev/null || _ok=0; else _ok=0; fi
    _cur_sw=""; _cur_pc=""
    [ -r "$VM_SWAPPINESS_PATH" ] && IFS= read -r _cur_sw < "$VM_SWAPPINESS_PATH"
    [ -r "$VM_PAGE_CLUSTER_PATH" ] && IFS= read -r _cur_pc < "$VM_PAGE_CLUSTER_PATH"
    [ "$_cur_sw" = "$_sw" ] || _ok=0
    [ "$_cur_pc" = "$_pc" ] || _ok=0
    if [ "$_ok" -eq 1 ]; then
        rm -f "$VM_OWNER" "$VM_SUSPEND" 2>/dev/null || true
        say "Restored saved VM baseline"
        return 0
    fi
    say "ERROR: VM baseline restore incomplete"
    return 1
}

protected_pkg() {
    case "$1" in
        com.stremio.one|org.xbmc.kodi|ch.protonvpn.android|com.protonvpn.android|\
        com.android.systemui|com.google.android.gms|com.google.android.gsf|\
        com.android.vending|com.android.settings|com.hisense.tv.ota|\
        com.hisense.remoteupgrade|com.hisense.usbupgrade|com.jamdeo.updateservice|\
        com.hisense.uifac|com.android.providers.media|android|com.android.tv|\
        com.google.android.tvlauncher) return 0 ;;
    esac
    return 1
}

reclaim_configured() {
    _reason="$1"
    [ -n "$RECLAIM_PACKAGES" ] || { say "reclaim: none configured"; return 0; }
    for _p in $RECLAIM_PACKAGES; do
        protected_pkg "$_p" && { say "reclaim refused protected: $_p"; continue; }
        bounded 5 pm path "$_p" >/dev/null 2>&1 || { say "reclaim skipped unavailable: $_p"; continue; }
        if bounded 5 am force-stop "$_p" >/dev/null 2>&1; then
            say "reclaim force-stopped: $_p"
        else
            say "reclaim failed: $_p"
        fi
    done
}

resolve_target() {
    case "${1:-stremio}" in
        stremio|com.stremio.one) TARGET_PKG=com.stremio.one ;;
        kodi|org.xbmc.kodi) TARGET_PKG=org.xbmc.kodi ;;
        *) TARGET_PKG="$1" ;;
    esac
}

prepare() {
    need_root || return 1
    need_a4 || return $?
    migrate_config || return 1
    read_config
    resolve_target "${1:-stremio}"

    _ok=0
    for _p in $HEAVY_PACKAGES; do [ "$TARGET_PKG" = "$_p" ] && _ok=1; done
    [ "$_ok" -eq 1 ] || { say "ERROR: target not in HEAVY_PACKAGES: $TARGET_PKG"; return 2; }

    if [ "$AUTO_TUNE_ZRAM" = 1 ]; then vm_tune || true; fi
    reclaim_configured prepare
    [ "$PREPARE_SETTLE_SEC" -gt 0 ] 2>/dev/null && sleep "$PREPARE_SETTLE_SEC"
    mem_snapshot; swap_snapshot
    say "Prepared for $TARGET_PKG"
    if [ "$MEM_VALID" = 1 ]; then
        say "MemAvailable=${MEM_AVAIL_KB}kB (${AVAIL_PCT}%) swap_free=${SWAP_FREE_PCT}%"
    else
        say "WARNING: MemAvailable unavailable; no pressure inference made"
    fi
}


launch() {
    prepare "${1:-stremio}" || return $?
    bounded 5 pm path "$TARGET_PKG" >/dev/null 2>&1 ||
        { say "ERROR: package not installed: $TARGET_PKG"; return 1; }
    bounded 8 monkey -p "$TARGET_PKG" -c android.intent.category.LEANBACK_LAUNCHER 1 >/dev/null 2>&1 ||
        bounded 8 monkey -p "$TARGET_PKG" 1 >/dev/null 2>&1 ||
        { say "ERROR: launch failed: $TARGET_PKG"; return 1; }
    say "Launched $TARGET_PKG"
}

compat() {
    need_root || return 1
    identity_values

    say "A4 RAM Guard compatibility v$VERSION"
    say "sdk=${ID_SDK:-?} expected=$EXPECT_SDK"
    say "device=${ID_DEVICE:-?} expected=$EXPECT_DEVICE"
    say "product=${ID_PRODUCT:-?} expected=$EXPECT_PRODUCT"
    say "hardware=${ID_HARDWARE:-?} expected=$EXPECT_HARDWARE"
    say "board_platform=${ID_BOARD:-?} expected=$EXPECT_BOARD"
    say "abi=${ID_ABI:-?} advisory_expected=$EXPECT_ABI (shell-only module; not a hard gate)"
    say "kernel=${ID_KERNEL:-?}"
    say "fingerprint=${ID_BUILD:-?}"

    _co_ok=1
    identity_ok || _co_ok=0

    _co_selinux=$(getenforce 2>/dev/null)
    say "global_selinux=${_co_selinux:-unknown}"
    [ "$_co_selinux" = Enforcing ] || _co_ok=0

    _co_mma_label=unknown
    if [ -e /dev/mma ]; then
        _co_mma_line=$(ls -Z /dev/mma 2>/dev/null)
        case "$_co_mma_line" in *mstar_mma_device*) _co_mma_label=mstar_mma_device ;; esac
    fi
    say "mma_label=$_co_mma_label"
    [ "$_co_mma_label" = mstar_mma_device ] || _co_ok=0

    find_busybox >/dev/null 2>&1 || true
    say "magisk_busybox=${BB:-unavailable}"
    [ -n "$BB" ] || _co_ok=0

    _co_magisk=$(magisk -v 2>/dev/null)
    _co_magisk_code=$(magisk -V 2>/dev/null)
    say "magisk=${_co_magisk:-unknown} code=${_co_magisk_code:-unknown}"

    discover_active_zram
    _co_zrc=$?
    case "$_co_zrc" in
        0) say "zram=active device=$ZR_DEV sysfs=$ZR_SYS size_kb=$ZR_SIZE_KB used_kb=$ZR_USED_KB priority=$ZR_PRIO" ;;
        1) say "zram=inactive (supported; monitor remains read-only)" ;;
        *) say "zram=multiple-active (monitor supported; resize deliberately refused)" ;;
    esac

    for _co_f in /proc/meminfo /proc/vmstat /proc/stat /proc/swaps /proc/loadavg; do
        [ -r "$_co_f" ] || { say "required_readable=no path=$_co_f"; _co_ok=0; }
    done

    if [ "$_co_ok" -eq 1 ]; then
        say "compatibility=PASS"
        return 0
    fi
    say "compatibility=FAIL"
    return 2
}

status() {
    need_root || return 1
    need_a4 || return $?
    migrate_config || return 1
    read_config
    mem_snapshot
    swap_snapshot

    _running=no
    if daemon_alive; then _running="yes (pid $OWNER_PID)"; fi
    _sw=NA; _pc=NA
    [ -r "$VM_SWAPPINESS_PATH" ] && IFS= read -r _sw < "$VM_SWAPPINESS_PATH"
    [ -r "$VM_PAGE_CLUSTER_PATH" ] && IFS= read -r _pc < "$VM_PAGE_CLUSTER_PATH"

    say "A4 RAM Guard CLI v$VERSION"
    say "config: persistent=/data/adb/modules/a4_media_rm_compat/config.conf runtime_copy=$CONF"
    say "daemon: $_running"
    if [ "$MEM_VALID" = 1 ]; then
        say "MemAvailable: ${MEM_AVAIL_KB}kB (${AVAIL_PCT}% of ${MEM_TOTAL_KB}kB)"
        say "CMA observation-only: total=${CMA_TOTAL_KB}kB free=${CMA_FREE_KB}kB"
    else
        say "MemAvailable: unavailable"
        say "CMA observation-only: unavailable"
    fi
    say "swap: total=${SWAP_TOTAL_KB}kB used=${SWAP_USED_KB}kB free=${SWAP_FREE_PCT}%"
    say "swappiness=$_sw page-cluster=$_pc AUTO_TUNE_ZRAM=$AUTO_TUNE_ZRAM"
    say "cadence: idle=${IDLE_SEC}s heavy=${HEAVY_SEC}s pressure=${PRESSURE_SEC}s detailed=${DETAIL_PLAYBACK_SEC}s"

    discover_active_zram
    _st_zrc=$?
    case "$_st_zrc" in
        0) say "zram: device=$ZR_DEV size=${ZR_SIZE_KB}kB used=${ZR_USED_KB}kB priority=$ZR_PRIO" ;;
        1) say "zram: not active" ;;
        2) say "zram: multiple active devices (resize disabled)" ;;
    esac

    if [ -r "$HEALTH" ]; then
        _st_pressure=""; _st_fg=""; _st_interval=""; _st_errors=""
        while IFS='=' read -r _st_k _st_v; do
            case "$_st_k" in
                pressure) _st_pressure=$_st_v ;;
                foreground) _st_fg=$_st_v ;;
                current_interval_sec) _st_interval=$_st_v ;;
                metrics_error_count) _st_errors=$_st_v ;;
            esac
        done < "$HEALTH"
        say "monitor: pressure=${_st_pressure:-unknown} foreground=${_st_fg:-unknown} interval=${_st_interval:-unknown}s metric_errors=${_st_errors:-unknown}"
    fi
    say "log cap: ${LOG_MAX_KB}KiB + one rotation"
}

health() {
    need_root || return 1
    need_a4 || return $?
    say "A4 RAM Guard health"
    if ! daemon_alive; then
        say "daemon=not-running"
        return 1
    fi
    say "daemon_pid=$OWNER_PID"

    if [ -r "/proc/$OWNER_PID/status" ]; then
        while read -r _k _v _rest; do
            case "$_k" in
                VmRSS:|VmSize:|Threads:|voluntary_ctxt_switches:|nonvoluntary_ctxt_switches:)
                    say "${_k%:}=$_v"
                    ;;
            esac
        done < "/proc/$OWNER_PID/status"
    fi

    if [ -r "/proc/$OWNER_PID/stat" ]; then
        IFS= read -r _stat < "/proc/$OWNER_PID/stat"
        _rest=${_stat##*) }
        set -- $_rest
        say "cpu_utime_ticks=${12:-NA}"
        say "cpu_stime_ticks=${13:-NA}"
        say "nice=${17:-NA}"
    fi

    if [ -r "$HEALTH" ]; then
        say "--- monitor health.state ---"
        cat "$HEALTH"
    else
        say "health.state=not-yet-written"
    fi

    _bytes=0
    [ -f "$LOG" ] && _bytes=$(wc -c < "$LOG" 2>/dev/null)
    is_uint "$_bytes" || _bytes=0
    say "current_log_bytes=$_bytes"
    say "log_rotation_present=$([ -f "$LOG.1" ] && echo yes || echo no)"
}

snapshot() {
    need_root || return 1
    need_a4 || return $?
    migrate_config || return 1
    read_config
    say "=== A4 RAM Guard v$VERSION snapshot ==="
    say "=== meminfo ==="
    grep -E '^(MemTotal|MemFree|MemAvailable|Buffers|Cached|SwapCached|Active|Inactive|AnonPages|Mapped|Shmem|Slab|SReclaimable|SwapTotal|SwapFree|CmaTotal|CmaFree):' /proc/meminfo 2>/dev/null
    say "=== swaps ==="; cat /proc/swaps 2>/dev/null
    say "=== VM ==="
    for _f in swappiness page-cluster vfs_cache_pressure min_free_kbytes; do
        [ -r "/proc/sys/vm/$_f" ] && say "$_f=$(cat "/proc/sys/vm/$_f")"
    done
    say "=== VM pressure counters ==="
    grep -E '^(pswpin|pswpout|pgmajfault|pgscan_|pgsteal_|allocstall|compact_stall|compact_fail|compact_success)' /proc/vmstat 2>/dev/null || true
    say "=== PSI ==="
    for _r in memory cpu io; do
        [ -r "/proc/pressure/$_r" ] && { say "--- $_r ---"; cat "/proc/pressure/$_r"; }
    done
    say "=== CPU ==="
    head -n 1 /proc/stat 2>/dev/null
    cat /proc/loadavg 2>/dev/null
    say "=== ZRAM ==="
    for _z in /sys/block/zram*; do
        [ -d "$_z" ] || continue
        say "--- ${_z##*/} ---"
        for _f in disksize comp_algorithm mem_used_total orig_data_size compr_data_size mem_limit max_comp_streams mm_stat io_stat; do
            [ -r "$_z/$_f" ] && say "$_f=$(cat "$_z/$_f")"
        done
    done
    say "=== LMK/read-only ==="
    getprop 2>/dev/null | grep -Ei 'ro\.config\.low_ram|ro\.lmk|lmkd|sys\.lmk' || true
    ps -A 2>/dev/null | grep '[l]mkd' || true
    [ -r /sys/module/lowmemorykiller/parameters/minfree ] && cat /sys/module/lowmemorykiller/parameters/minfree
    say "=== media-pool/read-only ==="
    [ -e /dev/mma ] && ls -lZ /dev/mma 2>/dev/null || true
    for _p in /sys/class/mstar/msys/dmem /proc/mi_modules /sys/kernel/debug/ion /d/ion /sys/kernel/dma_buf; do
        [ -e "$_p" ] && ls -ld "$_p" 2>/dev/null || true
    done
    say "=== relevant processes ==="
    bounded 4 ps -A 2>/dev/null | grep -Ei 'stremio|kodi|mediacodec|media\.codec|mtkrm|surfaceflinger' || true
    say "=== daemon health ==="
    health || true
}

selected_algo() {
    _sa_sys="${1:-$ZR_SYS}"
    SELECTED_ALGO=""
    [ -n "$_sa_sys" ] && [ -r "$_sa_sys/comp_algorithm" ] || return 0
    IFS= read -r _line < "$_sa_sys/comp_algorithm" 2>/dev/null || return 0
    for _x in $_line; do
        case "$_x" in
            \[*\]) SELECTED_ALGO=${_x#\[}; SELECTED_ALGO=${SELECTED_ALGO%\]}; return 0 ;;
        esac
    done
}

supported_algos() {
    _sa_sys="${1:-$ZR_SYS}"; SUPPORTED_ALGOS=""
    [ -n "$_sa_sys" ] && [ -r "$_sa_sys/comp_algorithm" ] || return 1
    IFS= read -r _line < "$_sa_sys/comp_algorithm" 2>/dev/null || return 1
    for _x in $_line; do
        _x=${_x#\[}; _x=${_x%\]}
        case "$_x" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
        SUPPORTED_ALGOS="${SUPPORTED_ALGOS}${SUPPORTED_ALGOS:+ }$_x"
    done
    [ -n "$SUPPORTED_ALGOS" ]
}

algo_supported() {
    _as_want="$1"; _as_sys="$2"
    supported_algos "$_as_sys" || return 1
    for _as_a in $SUPPORTED_ALGOS; do [ "$_as_a" = "$_as_want" ] && return 0; done
    return 1
}

zram_read_ahead() {
    _zra_sys="${1:-$ZR_SYS}"; ZRAM_READ_AHEAD_KB=""
    [ -r "$_zra_sys/queue/read_ahead_kb" ] || return 1
    IFS= read -r ZRAM_READ_AHEAD_KB < "$_zra_sys/queue/read_ahead_kb" 2>/dev/null || return 1
    is_uint "$ZRAM_READ_AHEAD_KB"
}

zram_identity_ok() {
    [ -r "$ZSTATE" ] || return 1
    state_value "$ZSTATE" ZRAM_DEV || return 1; _zi_dev=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_SYS || return 1; _zi_sys=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_NAME || return 1; _zi_name=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_KERNEL || return 1; _zi_kernel=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_BUILD || return 1; _zi_build=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_DEVICE_ID || return 1; _zi_device=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_PRODUCT_ID || return 1; _zi_product=$STATE_VALUE
    case "$_zi_dev" in /dev/block/zram0|/dev/zram0) ;; *) return 1 ;; esac
    [ "$_zi_name" = zram0 ] && [ "$_zi_sys" = "/sys/block/zram0" ] &&
    [ "$_zi_kernel" = "$(uname -r 2>/dev/null)" ] &&
    [ "$_zi_build" = "$(getprop ro.build.fingerprint 2>/dev/null)" ] &&
    [ "$_zi_device" = "$(getprop ro.product.device 2>/dev/null)" ] &&
    [ "$_zi_product" = "$(getprop ro.product.name 2>/dev/null)" ]
}

augment_zram_baseline() {
    zram_identity_ok || return 1
    state_value "$ZSTATE" ZRAM_STATE_SCHEMA >/dev/null 2>&1 && [ "$STATE_VALUE" = 160 ] &&
        state_value "$ZSTATE" ZRAM_READ_AHEAD_KB >/dev/null 2>&1 && return 0
    state_value "$ZSTATE" ZRAM_DEV || return 1; _az_dev=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_SYS || return 1; _az_sys=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_NAME || return 1; _az_name=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_SIZE_BYTES || return 1; _az_size=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_PRIORITY || true; _az_prio=${STATE_VALUE:--2}
    state_value "$ZSTATE" ZRAM_ALGORITHM || true; _az_algo=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_KERNEL || return 1; _az_kernel=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_BUILD || return 1; _az_build=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_DEVICE_ID || return 1; _az_device=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_PRODUCT_ID || return 1; _az_product=$STATE_VALUE
    zram_read_ahead "$_az_sys" >/dev/null 2>&1 || ZRAM_READ_AHEAD_KB=""
    atomic_state_write "$ZSTATE" \
        "ZRAM_STATE_SCHEMA=160" "ZRAM_DEV=$_az_dev" "ZRAM_SYS=$_az_sys" "ZRAM_NAME=$_az_name" \
        "ZRAM_SIZE_BYTES=$_az_size" "ZRAM_PRIORITY=$_az_prio" "ZRAM_ALGORITHM=$_az_algo" \
        "ZRAM_READ_AHEAD_KB=$ZRAM_READ_AHEAD_KB" "ZRAM_KERNEL=$_az_kernel" "ZRAM_BUILD=$_az_build" \
        "ZRAM_DEVICE_ID=$_az_device" "ZRAM_PRODUCT_ID=$_az_product"
}

save_zram_baseline() {
    discover_active_zram; _sz_rc=$?; [ "$_sz_rc" -eq 0 ] || return "$_sz_rc"
    [ "$ZR_NAME" = zram0 ] || return 2
    if [ -f "$ZSTATE" ]; then
        if zram_identity_ok; then augment_zram_baseline; return $?; fi
        rm -f "$ZSTATE.stale" 2>/dev/null || true
        mv -f "$ZSTATE" "$ZSTATE.stale" 2>/dev/null || return 1
    fi
    _bytes=0; [ -r "$ZR_SYS/disksize" ] && IFS= read -r _bytes < "$ZR_SYS/disksize" 2>/dev/null
    is_uint "$_bytes" || _bytes=$((ZR_SIZE_KB * 1024))
    selected_algo "$ZR_SYS"; zram_read_ahead "$ZR_SYS" >/dev/null 2>&1 || ZRAM_READ_AHEAD_KB=""
    identity_values
    atomic_state_write "$ZSTATE" \
        "ZRAM_STATE_SCHEMA=160" "ZRAM_DEV=$ZR_DEV" "ZRAM_SYS=$ZR_SYS" "ZRAM_NAME=$ZR_NAME" \
        "ZRAM_SIZE_BYTES=$_bytes" "ZRAM_PRIORITY=$ZR_PRIO" "ZRAM_ALGORITHM=$SELECTED_ALGO" \
        "ZRAM_READ_AHEAD_KB=$ZRAM_READ_AHEAD_KB" "ZRAM_KERNEL=$ID_KERNEL" "ZRAM_BUILD=$ID_BUILD" \
        "ZRAM_DEVICE_ID=$ID_DEVICE" "ZRAM_PRODUCT_ID=$ID_PRODUCT"
}

capture_current_zram() {
    CUR_ZRAM_ACTIVE=0; CUR_ZRAM_DEV=""; CUR_ZRAM_SYS=""; CUR_ZRAM_NAME=""; CUR_ZRAM_SIZE_BYTES=0; CUR_ZRAM_USED_KB=0; CUR_ZRAM_PRIORITY=-2; CUR_ZRAM_ALGORITHM=""; CUR_ZRAM_READ_AHEAD_KB=""
    discover_active_zram; _cc_rc=$?
    [ "$_cc_rc" -eq 0 ] || return "$_cc_rc"
    CUR_ZRAM_ACTIVE=1; CUR_ZRAM_DEV=$ZR_DEV; CUR_ZRAM_SYS=$ZR_SYS; CUR_ZRAM_NAME=$ZR_NAME; CUR_ZRAM_USED_KB=$ZR_USED_KB; CUR_ZRAM_PRIORITY=$ZR_PRIO
    [ -r "$ZR_SYS/disksize" ] && IFS= read -r CUR_ZRAM_SIZE_BYTES < "$ZR_SYS/disksize" 2>/dev/null
    is_uint "$CUR_ZRAM_SIZE_BYTES" || CUR_ZRAM_SIZE_BYTES=$((ZR_SIZE_KB * 1024))
    selected_algo "$ZR_SYS"; CUR_ZRAM_ALGORITHM=$SELECTED_ALGO
    zram_read_ahead "$ZR_SYS" >/dev/null 2>&1 && CUR_ZRAM_READ_AHEAD_KB=$ZRAM_READ_AHEAD_KB
    return 0
}

critical_sync() {
    if command -v sync >/dev/null 2>&1; then sync >/dev/null 2>&1 && return 0; fi
    find_busybox >/dev/null 2>&1 || return 1
    [ -n "$BB" ] && "$BB" sync >/dev/null 2>&1
}

zram_swapoff_headroom_ok() {
    _zsh_used="${1:-0}"
    is_uint "$_zsh_used" || { say "REFUSED: invalid ZRAM usage for swapoff gate"; return 2; }
    mem_snapshot
    [ "$MEM_VALID" = 1 ] || { say "REFUSED: memory state unavailable for swapoff gate"; return 2; }
    _zsh_need=$((_zsh_used + ZRAM_SWAPOFF_RESERVE_KB))
    if [ "$MEM_AVAIL_KB" -lt "$_zsh_need" ] 2>/dev/null; then
        say "REFUSED: swapoff headroom ${MEM_AVAIL_KB}kB < used+reserve ${_zsh_need}kB (${_zsh_used}+${ZRAM_SWAPOFF_RESERVE_KB})"
        return 2
    fi
    return 0
}

# Return success only when the target zram device is no longer an active swap.
# A4's old kernel can let swapoff finish at/after a timeout boundary, so exit
# status alone is not authoritative. This helper verifies the actual kernel state.
zram_swap_is_active() {
    _zsia_dev="$1"
    [ -r /proc/swaps ] || return 0  # fail closed: unknown is treated as active
    while read -r _zsia_path _zsia_rest; do
        case "$_zsia_path" in
            Filename) continue ;;
            "$_zsia_dev"|/dev/zram0|/dev/block/zram0) return 0 ;;
        esac
    done < /proc/swaps
    return 1
}

zram_swapoff_verified() {
    _zsv_dev="$1"
    _zsv_timeout="${ZRAM_SWAPOFF_TIMEOUT_SEC:-45}"
    valid_range "$_zsv_timeout" 10 120 || _zsv_timeout=45

    # Already inactive is a successful no-op (important for recovery paths).
    if ! zram_swap_is_active "$_zsv_dev"; then
        return 0
    fi

    tool "$_zsv_timeout" swapoff "$_zsv_dev" >/dev/null 2>&1
    _zsv_rc=$?

    # The desired state is authoritative. A timeout/non-zero exit can race the
    # kernel finishing swapoff on this A4, so verify before declaring failure.
    if ! zram_swap_is_active "$_zsv_dev"; then
        [ "$_zsv_rc" -eq 0 ] || say "WARN: swapoff rc=$_zsv_rc but $_zsv_dev is inactive; treating deactivation as complete"
        return 0
    fi

    # Small bounded settle window after timeout/TERM, then verify once more.
    _zsv_wait=0
    while [ "$_zsv_wait" -lt 5 ]; do
        sleep 1
        if ! zram_swap_is_active "$_zsv_dev"; then
            say "WARN: swapoff completed during post-timeout settle; deactivation verified"
            return 0
        fi
        _zsv_wait=$((_zsv_wait + 1))
    done

    say "ERROR: swapoff rc=$_zsv_rc and $_zsv_dev is still active after ${_zsv_timeout}s+5s"
    return 1
}

zram_tx_load() {
    [ -r "$ZTX" ] || return 1
    for _zt_key in schema id phase operation dev sys original_active original_size_bytes original_priority original_algorithm original_read_ahead_kb target_size_bytes target_priority target_algorithm target_read_ahead_kb kernel build device product; do
        state_value "$ZTX" "$_zt_key" || STATE_VALUE=""
        case "$_zt_key" in
            schema) TX_SCHEMA=$STATE_VALUE ;; id) TX_ID=$STATE_VALUE ;; phase) TX_PHASE=$STATE_VALUE ;; operation) TX_OPERATION=$STATE_VALUE ;;
            dev) TX_DEV=$STATE_VALUE ;; sys) TX_SYS=$STATE_VALUE ;; original_active) TX_ORIGINAL_ACTIVE=$STATE_VALUE ;;
            original_size_bytes) TX_ORIGINAL_SIZE_BYTES=$STATE_VALUE ;; original_priority) TX_ORIGINAL_PRIORITY=$STATE_VALUE ;;
            original_algorithm) TX_ORIGINAL_ALGORITHM=$STATE_VALUE ;; original_read_ahead_kb) TX_ORIGINAL_READ_AHEAD_KB=$STATE_VALUE ;;
            target_size_bytes) TX_TARGET_SIZE_BYTES=$STATE_VALUE ;; target_priority) TX_TARGET_PRIORITY=$STATE_VALUE ;;
            target_algorithm) TX_TARGET_ALGORITHM=$STATE_VALUE ;; target_read_ahead_kb) TX_TARGET_READ_AHEAD_KB=$STATE_VALUE ;;
            kernel) TX_KERNEL=$STATE_VALUE ;; build) TX_BUILD=$STATE_VALUE ;; device) TX_DEVICE=$STATE_VALUE ;; product) TX_PRODUCT=$STATE_VALUE ;;
        esac
    done
    [ "$TX_SCHEMA" = 160 ] && [ -n "$TX_ID" ] && [ -n "$TX_PHASE" ] && [ -n "$TX_OPERATION" ]
}

zram_tx_write() {
    _ztw_phase="$1"
    atomic_state_write "$ZTX" \
        "schema=160" "id=$TX_ID" "phase=$_ztw_phase" "operation=$TX_OPERATION" "dev=$TX_DEV" "sys=$TX_SYS" \
        "original_active=$TX_ORIGINAL_ACTIVE" "original_size_bytes=$TX_ORIGINAL_SIZE_BYTES" "original_priority=$TX_ORIGINAL_PRIORITY" \
        "original_algorithm=$TX_ORIGINAL_ALGORITHM" "original_read_ahead_kb=$TX_ORIGINAL_READ_AHEAD_KB" \
        "target_size_bytes=$TX_TARGET_SIZE_BYTES" "target_priority=$TX_TARGET_PRIORITY" "target_algorithm=$TX_TARGET_ALGORITHM" \
        "target_read_ahead_kb=$TX_TARGET_READ_AHEAD_KB" "kernel=$TX_KERNEL" "build=$TX_BUILD" "device=$TX_DEVICE" "product=$TX_PRODUCT"
}

zram_tx_begin() {
    _ztb_op="$1"; _ztb_size="$2"; _ztb_prio="$3"; _ztb_algo="$4"; _ztb_ra="$5"
    [ ! -e "$ZTX" ] || { say "REFUSED: incomplete ZRAM transaction exists; run zram-recover"; return 2; }
    capture_current_zram || { say "REFUSED: exactly one active ZRAM device is required"; return 2; }
    identity_values
    TX_SCHEMA=160
    TX_ID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null)"; [ -n "$TX_ID" ] || TX_ID="$(date +%s 2>/dev/null)-$$"
    TX_OPERATION=$_ztb_op; TX_DEV=$CUR_ZRAM_DEV; TX_SYS=$CUR_ZRAM_SYS; TX_ORIGINAL_ACTIVE=$CUR_ZRAM_ACTIVE
    TX_ORIGINAL_SIZE_BYTES=$CUR_ZRAM_SIZE_BYTES; TX_ORIGINAL_PRIORITY=$CUR_ZRAM_PRIORITY; TX_ORIGINAL_ALGORITHM=$CUR_ZRAM_ALGORITHM; TX_ORIGINAL_READ_AHEAD_KB=$CUR_ZRAM_READ_AHEAD_KB
    TX_TARGET_SIZE_BYTES=$_ztb_size; TX_TARGET_PRIORITY=$_ztb_prio; TX_TARGET_ALGORITHM=$_ztb_algo; TX_TARGET_READ_AHEAD_KB=$_ztb_ra
    TX_KERNEL=$ID_KERNEL; TX_BUILD=$ID_BUILD; TX_DEVICE=$ID_DEVICE; TX_PRODUCT=$ID_PRODUCT
    zram_tx_write PREPARED || return 1
    critical_sync || { say "ERROR: could not durably record PREPARED ZRAM transaction; refusing mutation"; return 1; }
}

zram_tx_phase() { zram_tx_load || return 1; zram_tx_write "$1"; }
zram_tx_phase_durable() { zram_tx_phase "$1" || return 1; critical_sync; }
zram_tx_terminal() {
    _ztt_phase="$1"; zram_tx_load || return 1; zram_tx_write "$_ztt_phase" || return 1
    rm -f "$ZTX_LAST" 2>/dev/null || true
    mv -f "$ZTX" "$ZTX_LAST" 2>/dev/null || return 1
}
zram_tx_broken() { zram_tx_load >/dev/null 2>&1 || return 1; zram_tx_write BROKEN; }

zram_tx_identity_ok() {
    zram_tx_load || return 1
    case "$TX_DEV" in /dev/block/zram0|/dev/zram0) ;; *) return 1 ;; esac
    [ "$TX_SYS" = /sys/block/zram0 ] || return 1
    [ "$TX_KERNEL" = "$(uname -r 2>/dev/null)" ] && [ "$TX_BUILD" = "$(getprop ro.build.fingerprint 2>/dev/null)" ] &&
    [ "$TX_DEVICE" = "$(getprop ro.product.device 2>/dev/null)" ] && [ "$TX_PRODUCT" = "$(getprop ro.product.name 2>/dev/null)" ]
}

verify_zram_configuration() {
    _vzc_dev="$1"; _vzc_sys="$2"; _vzc_bytes="$3"; _vzc_prio="$4"; _vzc_algo="$5"; _vzc_ra="$6"
    discover_active_zram || return 1
    [ "$ZR_DEV" = "$_vzc_dev" ] || return 1
    _vzc_expect_kb=$((_vzc_bytes / 1024))
    # /proc/swaps excludes the one-page swap header (e.g. 524284 for a 524288 KiB disksize); disksize itself is
    # read back exactly by configure_zram, so accept at most one 4 KiB page of difference here.
    [ "$ZR_SIZE_KB" -le "$_vzc_expect_kb" ] 2>/dev/null && [ "$ZR_SIZE_KB" -ge $((_vzc_expect_kb - 4)) ] 2>/dev/null || return 1
    if is_int "$_vzc_prio"; then [ "$ZR_PRIO" = "$_vzc_prio" ] || return 1; fi
    if [ -n "$_vzc_algo" ]; then selected_algo "$_vzc_sys"; [ "$SELECTED_ALGO" = "$_vzc_algo" ] || return 1; fi
    if [ -n "$_vzc_ra" ]; then zram_read_ahead "$_vzc_sys" || return 1; [ "$ZRAM_READ_AHEAD_KB" = "$_vzc_ra" ] || return 1; fi
    return 0
}

configure_zram() {
    _cz_dev="$1"; _cz_sys="$2"; _cz_bytes="$3"; _cz_prio="$4"; _cz_algo="$5"; _cz_ra="${6:-}"
    [ -n "$_cz_dev" ] && [ -n "$_cz_sys" ] && is_uint "$_cz_bytes" && [ "$_cz_bytes" -gt 0 ] 2>/dev/null || return 1
    [ -e "$_cz_dev" ] || return 1
    [ -w "$_cz_sys/reset" ] && [ -w "$_cz_sys/disksize" ] || return 1
    # Boot-time openers can briefly hold zram0 so reset returns EBUSY; retry up to 10 s. If it stays busy and the
    # deactivated device already has the wanted size (a rollback after a failed reset), re-enable it unchanged.
    _cz_n=0; _cz_keep=0
    until printf '1\n' > "$_cz_sys/reset" 2>/dev/null; do
        _cz_n=$((_cz_n + 1))
        if [ "$_cz_n" -ge 10 ]; then
            _cz_rb=""; IFS= read -r _cz_rb < "$_cz_sys/disksize" 2>/dev/null || true
            [ "$_cz_rb" = "$_cz_bytes" ] || { say "zram: reset still busy after ${_cz_n} tries" >&2; return 1; }
            say "zram: reset busy; re-enabling unchanged ${_cz_bytes}-byte device" >&2; _cz_keep=1; break
        fi
        sleep 1
    done
    [ "$_cz_n" -eq 0 ] || [ "$_cz_keep" = 1 ] || say "zram: reset succeeded after ${_cz_n} busy retries" >&2
    if [ -n "$_cz_algo" ] && [ "$_cz_keep" != 1 ]; then
        [ -w "$_cz_sys/comp_algorithm" ] || return 1
        algo_supported "$_cz_algo" "$_cz_sys" || return 1
        printf '%s\n' "$_cz_algo" > "$_cz_sys/comp_algorithm" 2>/dev/null || return 1
        selected_algo "$_cz_sys"; [ "$SELECTED_ALGO" = "$_cz_algo" ] || return 1
    fi
    if [ -n "$_cz_ra" ]; then
        valid_range "$_cz_ra" 0 4096 || return 1
        [ -w "$_cz_sys/queue/read_ahead_kb" ] || return 1
        printf '%s\n' "$_cz_ra" > "$_cz_sys/queue/read_ahead_kb" 2>/dev/null || return 1
    fi
    [ "$_cz_keep" = 1 ] || printf '%s\n' "$_cz_bytes" > "$_cz_sys/disksize" 2>/dev/null || return 1
    _cz_rb=""; IFS= read -r _cz_rb < "$_cz_sys/disksize" 2>/dev/null || return 1
    [ "$_cz_rb" = "$_cz_bytes" ] || return 1
    tool 8 mkswap "$_cz_dev" >/dev/null 2>&1 || return 1
    if is_int "$_cz_prio"; then
        tool 8 swapon -p "$_cz_prio" "$_cz_dev" >/dev/null 2>&1 || tool 8 swapon "$_cz_dev" >/dev/null 2>&1 || return 1
    else tool 8 swapon "$_cz_dev" >/dev/null 2>&1 || return 1; fi
    verify_zram_configuration "$_cz_dev" "$_cz_sys" "$_cz_bytes" "$_cz_prio" "$_cz_algo" "$_cz_ra"
}

zram_restore_transaction_original() {
    zram_tx_load || return 1
    [ "$TX_ORIGINAL_ACTIVE" = 1 ] || return 1
    case "$TX_OPERATION" in
        read-ahead-test|restore-read-ahead)
            [ -n "$TX_ORIGINAL_READ_AHEAD_KB" ] || return 1
            [ -w "$TX_SYS/queue/read_ahead_kb" ] || return 1
            printf '%s\n' "$TX_ORIGINAL_READ_AHEAD_KB" > "$TX_SYS/queue/read_ahead_kb" 2>/dev/null || return 1
            zram_read_ahead "$TX_SYS" && [ "$ZRAM_READ_AHEAD_KB" = "$TX_ORIGINAL_READ_AHEAD_KB" ]
            return $?
            ;;
    esac
    discover_active_zram >/dev/null 2>&1
    _zro_rc=$?
    if [ "$_zro_rc" -eq 0 ]; then
        [ "$ZR_DEV" = "$TX_DEV" ] || return 1
        zram_swapoff_verified "$TX_DEV" || return 1
    elif [ "$_zro_rc" -eq 2 ]; then return 1; fi
    configure_zram "$TX_DEV" "$TX_SYS" "$TX_ORIGINAL_SIZE_BYTES" "$TX_ORIGINAL_PRIORITY" "$TX_ORIGINAL_ALGORITHM" "$TX_ORIGINAL_READ_AHEAD_KB"
}

zram_current_matches_tx_target() {
    zram_tx_load || return 1
    capture_current_zram || return 1
    [ "$CUR_ZRAM_DEV" = "$TX_DEV" ] && [ "$CUR_ZRAM_SIZE_BYTES" = "$TX_TARGET_SIZE_BYTES" ] &&
    [ "$CUR_ZRAM_PRIORITY" = "$TX_TARGET_PRIORITY" ] && [ "$CUR_ZRAM_ALGORITHM" = "$TX_TARGET_ALGORITHM" ] || return 1
    [ -z "$TX_TARGET_READ_AHEAD_KB" ] || [ "$CUR_ZRAM_READ_AHEAD_KB" = "$TX_TARGET_READ_AHEAD_KB" ]
}

zram_current_matches_tx_original() {
    zram_tx_load || return 1
    capture_current_zram || return 1
    [ "$CUR_ZRAM_DEV" = "$TX_DEV" ] && [ "$CUR_ZRAM_SIZE_BYTES" = "$TX_ORIGINAL_SIZE_BYTES" ] &&
    [ "$CUR_ZRAM_PRIORITY" = "$TX_ORIGINAL_PRIORITY" ] && [ "$CUR_ZRAM_ALGORITHM" = "$TX_ORIGINAL_ALGORITHM" ] || return 1
    [ -z "$TX_ORIGINAL_READ_AHEAD_KB" ] || [ "$CUR_ZRAM_READ_AHEAD_KB" = "$TX_ORIGINAL_READ_AHEAD_KB" ]
}

zram_health() {
    need_root || return 1; need_a4 || return $?
    migrate_config || return 1; read_config
    say "A4 RAM Guard ZRAM health"
    swap_snapshot
    say "swap_total_kb=$SWAP_TOTAL_KB swap_used_kb=$SWAP_USED_KB swap_free_percent=$SWAP_FREE_PCT"
    memory_conflicts
    say "memory_conflicts=$MEM_CONFLICT_COUNT"
    [ "$MEM_CONFLICT_COUNT" -eq 0 ] || printf '%b\n' "$MEM_CONFLICT_REPORT"
    discover_active_zram; _zh_rc=$?
    if [ "$_zh_rc" -eq 1 ]; then say "zram_active=0"; return 0; fi
    if [ "$_zh_rc" -eq 2 ]; then say "zram_active=multiple"; return 0; fi
    say "zram_active=1 device=$ZR_DEV logical_size_kb=$ZR_SIZE_KB swap_used_kb=$ZR_USED_KB priority=$ZR_PRIO"
    selected_algo "$ZR_SYS"; supported_algos "$ZR_SYS" >/dev/null 2>&1 || SUPPORTED_ALGOS=""
    zram_read_ahead "$ZR_SYS" >/dev/null 2>&1 || ZRAM_READ_AHEAD_KB="unavailable"
    say "algorithm_selected=${SELECTED_ALGO:-unavailable} algorithms_supported=${SUPPORTED_ALGOS:-unavailable} read_ahead_kb=$ZRAM_READ_AHEAD_KB"
    if [ -r "$ZR_SYS/mm_stat" ]; then
        IFS=' ' read -r _zh_orig _zh_compr _zh_mem _zh_limit _zh_max _zh_same _zh_compacted _zh_huge _zh_rest < "$ZR_SYS/mm_stat" 2>/dev/null || true
        say "mm_stat_orig_data_bytes=${_zh_orig:-unavailable} compr_data_bytes=${_zh_compr:-unavailable} mem_used_total_bytes=${_zh_mem:-unavailable} mem_limit_bytes=${_zh_limit:-unavailable} mem_used_max_bytes=${_zh_max:-unavailable} same_pages=${_zh_same:-unavailable} pages_compacted=${_zh_compacted:-unavailable} huge_pages=${_zh_huge:-unavailable}"
        if is_uint "${_zh_orig:-}"; then
            _zh_okb=$((_zh_orig / 1024))
            if is_uint "${_zh_compr:-}" && [ "$_zh_compr" -gt 0 ] 2>/dev/null; then
                _zh_ckb=$((_zh_compr / 1024)); [ "$_zh_ckb" -gt 0 ] && say "compression_ratio_x100=$((_zh_okb * 100 / _zh_ckb))"
            fi
            if is_uint "${_zh_mem:-}" && [ "$_zh_mem" -gt 0 ] 2>/dev/null; then
                _zh_mkb=$((_zh_mem / 1024)); [ "$_zh_mkb" -gt 0 ] && say "storage_efficiency_x100=$((_zh_okb * 100 / _zh_mkb))"
            fi
        fi
    else say "mm_stat=unavailable"; fi
    if [ -e "$ZR_SYS/mem_limit" ]; then [ -w "$ZR_SYS/mem_limit" ] && _zh_ml=rw || _zh_ml=ro; else _zh_ml=absent; fi
    say "mem_limit_control=$_zh_ml"
    [ -r "$ZTX" ] && { zram_tx_load && say "transaction=$TX_PHASE operation=$TX_OPERATION id=$TX_ID"; } || say "transaction=none"
}


any_heavy_running() {
    # A heavy app counts as running unless every process is cached (oom_score_adj >= 900),
    # e.g. Stremio spawned only by its home-channel BootReceiver. Unreadable/negative adj fails safe.
    for _p in $HEAVY_PACKAGES; do
        _ahr_pids=$(pidof "$_p" 2>/dev/null)
        if [ -z "$_ahr_pids" ]; then
            find_busybox >/dev/null 2>&1 || true
            [ -n "$BB" ] && _ahr_pids=$("$BB" pidof "$_p" 2>/dev/null)
        fi
        for _ahr_pid in $_ahr_pids; do
            _ahr_adj=""; read -r _ahr_adj < "/proc/$_ahr_pid/oom_score_adj" 2>/dev/null || true
            is_uint "$_ahr_adj" || return 0
            [ "$_ahr_adj" -ge 900 ] || return 0
        done
    done
    return 1
}

zram_mutation_preflight_common() {
    need_a4 || return $?
    [ ! -e "$ZTX" ] || { say "REFUSED: incomplete ZRAM transaction exists; run zram-recover"; return 2; }
    mutation_conflict_guard || return $?
    daemon_alive && { say "REFUSED: stop RAM Guard before ZRAM mutation"; return 2; }
    any_heavy_running && { say "REFUSED: Kodi/Stremio is running"; return 2; }
    mem_snapshot
    [ "$MEM_VALID" = 1 ] || { say "REFUSED: memory state unavailable"; return 2; }
    [ "$AVAIL_PCT" -ge "$ZRAM_RESIZE_MIN_AVAIL_PERCENT" ] 2>/dev/null || { say "REFUSED: MemAvailable ${AVAIL_PCT}% < ${ZRAM_RESIZE_MIN_AVAIL_PERCENT}%"; return 2; }
    find_busybox >/dev/null 2>&1 || true
    [ -n "$BB" ] || { say "REFUSED: Magisk BusyBox unavailable"; return 2; }
    return 0
}

zram_resize_preflight() {
    _mb="$1"
    _mode="${2:-manual}"
    valid_range "$_mb" 256 1024 || { say "REFUSED: target must be 256..1024 MiB"; return 2; }
    zram_mutation_preflight_common || return $?
    discover_active_zram; _zr_rc=$?
    [ "$_zr_rc" -eq 0 ] || { [ "$_zr_rc" -eq 1 ] && say "REFUSED: no active ZRAM swap" || say "REFUSED: multiple active ZRAM devices are untested"; return 2; }
    [ "$ZR_NAME" = zram0 ] || { say "REFUSED: expected zram0, found $ZR_NAME"; return 2; }
    _limit=$ZRAM_RESIZE_MAX_USED_KB
    [ "$_mode" = boot ] && _limit=$ZRAM_BOOT_MAX_USED_KB
    [ "$ZR_USED_KB" -le "$_limit" ] 2>/dev/null || { say "REFUSED: $ZR_DEV has ${ZR_USED_KB}kB used (${_mode} limit ${_limit}kB)"; return 2; }
    [ -e "$ZR_DEV" ] && [ -w "$ZR_SYS/reset" ] && [ -w "$ZR_SYS/disksize" ] || { say "REFUSED: ZRAM reset/disksize unavailable"; return 2; }
    return 0
}

zram_operation_rollback() {
    say "Operation failed; attempting transaction rollback"
    zram_tx_phase_durable ROLLING_BACK >/dev/null 2>&1 || true
    if zram_restore_transaction_original; then
        zram_tx_terminal ROLLED_BACK >/dev/null 2>&1 || true
        say "Original pre-operation ZRAM state restored"
        return 0
    fi
    zram_tx_broken >/dev/null 2>&1 || true
    say "ERROR: rollback failed; transaction retained as BROKEN. Reboot may restore vendor ZRAM, then run zram-recover."
    return 1
}

zram_resize() {
    need_root || return 1; migrate_config || return 1; read_config
    _mb="${1:-$ZRAM_EXPERIMENT_TARGET_MB}"
    _mode="${2:-manual}"
    zram_resize_preflight "$_mb" "$_mode" || return $?
    save_zram_baseline || { say "ERROR: could not save ZRAM baseline"; return 1; }
    capture_current_zram || return 1
    _target=$((_mb * 1024 * 1024)); _algo=$CUR_ZRAM_ALGORITHM; _ra=$CUR_ZRAM_READ_AHEAD_KB
    [ "$CUR_ZRAM_SIZE_BYTES" = "$_target" ] && { say "ZRAM already ${_mb}MiB; no change"; return 0; }
    zram_swapoff_headroom_ok "$CUR_ZRAM_USED_KB" || return $?
    zram_tx_begin resize "$_target" "$CUR_ZRAM_PRIORITY" "$_algo" "$_ra" || return $?
    zram_swapoff_verified "$TX_DEV" || { say "ERROR: verified swapoff failed; ZRAM remains active and was not reset"; zram_tx_terminal ROLLED_BACK >/dev/null 2>&1 || true; return 1; }
    zram_tx_phase_durable DEACTIVATED || { zram_operation_rollback; return 1; }
    if configure_zram "$TX_DEV" "$TX_SYS" "$_target" "$TX_TARGET_PRIORITY" "$TX_TARGET_ALGORITHM" "$TX_TARGET_READ_AHEAD_KB"; then
        zram_tx_phase TARGET_APPLIED || { zram_operation_rollback; return 1; }
        zram_tx_terminal COMMITTED || { say "ERROR: target applied but transaction commit record failed"; return 1; }
        say "ZRAM resized: device=$TX_DEV target=${_mb}MiB for this boot"
        return 0
    fi
    zram_operation_rollback; return 1
}

zram_restore_preflight() {
    zram_mutation_preflight_common || return $?
    [ -f "$ZSTATE" ] || { say "No saved ZRAM baseline"; return 1; }
    zram_identity_ok || { say "REFUSED: saved ZRAM baseline identity mismatch/legacy"; return 2; }
    augment_zram_baseline || { say "REFUSED: could not safely upgrade saved ZRAM baseline"; return 2; }
    state_value "$ZSTATE" ZRAM_DEV || return 1; RESTORE_DEV=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_SYS || return 1; RESTORE_SYS=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_NAME || return 1; RESTORE_NAME=$STATE_VALUE
    [ "$RESTORE_NAME" = zram0 ] && [ -e "$RESTORE_DEV" ] || { say "REFUSED: saved ZRAM device unavailable"; return 2; }
    return 0
}

zram_restore() {
    need_root || return 1; migrate_config || return 1; read_config
    [ -f "$ZSTATE" ] || { say "No saved ZRAM baseline"; return 0; }
    zram_restore_preflight || return $?
    state_value "$ZSTATE" ZRAM_SIZE_BYTES || return 1; _bytes=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_PRIORITY || true; _prio=${STATE_VALUE:--2}
    state_value "$ZSTATE" ZRAM_ALGORITHM || true; _algo=$STATE_VALUE
    state_value "$ZSTATE" ZRAM_READ_AHEAD_KB || true; _ra=$STATE_VALUE
    is_uint "$_bytes" && [ "$_bytes" -gt 0 ] 2>/dev/null || { say "ERROR: invalid saved ZRAM size"; return 1; }
    capture_current_zram || { say "REFUSED: exactly one active ZRAM is required for normal restore; use zram-recover after interrupted operations"; return 2; }
    if [ "$CUR_ZRAM_SIZE_BYTES" = "$_bytes" ] && [ "$CUR_ZRAM_PRIORITY" = "$_prio" ] && [ "$CUR_ZRAM_ALGORITHM" = "$_algo" ]; then
        if [ -z "$_ra" ] || [ "$CUR_ZRAM_READ_AHEAD_KB" = "$_ra" ]; then say "Saved ZRAM baseline is already active"; return 0; fi
        zram_tx_begin restore-read-ahead "$_bytes" "$_prio" "$_algo" "$_ra" || return $?
        [ -w "$RESTORE_SYS/queue/read_ahead_kb" ] && printf '%s\n' "$_ra" > "$RESTORE_SYS/queue/read_ahead_kb" 2>/dev/null || { zram_operation_rollback; return 1; }
        zram_read_ahead "$RESTORE_SYS" && [ "$ZRAM_READ_AHEAD_KB" = "$_ra" ] || { zram_operation_rollback; return 1; }
        zram_tx_phase TARGET_APPLIED || { zram_operation_rollback; return 1; }
        zram_tx_terminal COMMITTED || { say "ERROR: restored read-ahead but could not archive transaction; run zram-recover"; return 1; }
        say "Restored saved ZRAM read-ahead baseline"
        return 0
    fi
    [ "$CUR_ZRAM_USED_KB" -le "$ZRAM_RESIZE_MAX_USED_KB" ] 2>/dev/null || {
        say "REFUSED: full ZRAM restore would reset $CUR_ZRAM_DEV with ${CUR_ZRAM_USED_KB}kB used (limit ${ZRAM_RESIZE_MAX_USED_KB}kB)"
        say "Stop memory-heavy activity and retry, or reboot to restore the vendor ZRAM topology."
        return 2
    }
    zram_swapoff_headroom_ok "$CUR_ZRAM_USED_KB" || return $?
    zram_tx_begin restore "$_bytes" "$_prio" "$_algo" "$_ra" || return $?
    zram_swapoff_verified "$TX_DEV" || { zram_tx_terminal ROLLED_BACK >/dev/null 2>&1 || true; say "ERROR: verified swapoff failed; ZRAM remains active"; return 1; }
    zram_tx_phase_durable DEACTIVATED || { zram_operation_rollback; return 1; }
    if configure_zram "$TX_DEV" "$TX_SYS" "$_bytes" "$_prio" "$_algo" "$_ra"; then
        zram_tx_phase TARGET_APPLIED || { zram_operation_rollback; return 1; }
        zram_tx_terminal COMMITTED || { say "ERROR: baseline restored but transaction archive failed; run zram-recover"; return 1; }
        say "Restored saved ZRAM baseline: $TX_DEV"
        return 0
    fi
    zram_operation_rollback; return 1
}

zram_algo_test() {
    need_root || return 1; migrate_config || return 1; read_config
    _zat_algo="${1:-}"
    case "$_zat_algo" in ''|*[!A-Za-z0-9_-]*) say "REFUSED: supply a valid advertised compression algorithm"; return 2 ;; esac
    zram_mutation_preflight_common || return $?
    discover_active_zram || { say "REFUSED: exactly one active ZRAM required"; return 2; }
    [ "$ZR_USED_KB" -le "$ZRAM_RESIZE_MAX_USED_KB" ] 2>/dev/null || { say "REFUSED: ZRAM use exceeds safe experiment limit"; return 2; }
    algo_supported "$_zat_algo" "$ZR_SYS" || { supported_algos "$ZR_SYS" >/dev/null 2>&1 || true; say "REFUSED: algorithm not advertised by kernel; supported=${SUPPORTED_ALGOS:-unknown}"; return 2; }
    save_zram_baseline || return 1; capture_current_zram || return 1
    [ "$CUR_ZRAM_ALGORITHM" = "$_zat_algo" ] && { say "Algorithm already selected: $_zat_algo"; return 0; }
    zram_swapoff_headroom_ok "$CUR_ZRAM_USED_KB" || return $?
    zram_tx_begin algorithm-test "$CUR_ZRAM_SIZE_BYTES" "$CUR_ZRAM_PRIORITY" "$_zat_algo" "$CUR_ZRAM_READ_AHEAD_KB" || return $?
    zram_swapoff_verified "$TX_DEV" || { zram_tx_terminal ROLLED_BACK >/dev/null 2>&1 || true; say "ERROR: verified swapoff failed; ZRAM remains active"; return 1; }
    zram_tx_phase_durable DEACTIVATED || { zram_operation_rollback; return 1; }
    if configure_zram "$TX_DEV" "$TX_SYS" "$TX_TARGET_SIZE_BYTES" "$TX_TARGET_PRIORITY" "$_zat_algo" "$TX_TARGET_READ_AHEAD_KB"; then
        zram_tx_phase TARGET_APPLIED || { zram_operation_rollback; return 1; }
        zram_tx_terminal COMMITTED || { say "ERROR: algorithm target active but transaction archive failed; run zram-recover"; return 1; }
        say "EXPERIMENT ACTIVE: ZRAM algorithm=$_zat_algo for this boot. Measure playback, then run zram-restore."
        return 0
    fi
    zram_operation_rollback; return 1
}

zram_read_ahead_test() {
    need_root || return 1; migrate_config || return 1; read_config
    _zrt_kb="${1:-}"
    valid_range "$_zrt_kb" 0 1024 || { say "REFUSED: read-ahead experiment must be 0..1024 KiB"; return 2; }
    zram_mutation_preflight_common || return $?
    discover_active_zram || { say "REFUSED: exactly one active ZRAM required"; return 2; }
    [ -w "$ZR_SYS/queue/read_ahead_kb" ] || { say "REFUSED: ZRAM queue read-ahead control is unavailable"; return 2; }
    save_zram_baseline || return 1; capture_current_zram || return 1
    [ "$CUR_ZRAM_READ_AHEAD_KB" = "$_zrt_kb" ] && { say "Read-ahead already ${_zrt_kb}KiB; no change"; return 0; }
    zram_tx_begin read-ahead-test "$CUR_ZRAM_SIZE_BYTES" "$CUR_ZRAM_PRIORITY" "$CUR_ZRAM_ALGORITHM" "$_zrt_kb" || return $?
    printf '%s\n' "$_zrt_kb" > "$TX_SYS/queue/read_ahead_kb" 2>/dev/null || { zram_operation_rollback; return 1; }
    zram_read_ahead "$TX_SYS" && [ "$ZRAM_READ_AHEAD_KB" = "$_zrt_kb" ] || { zram_operation_rollback; return 1; }
    zram_tx_phase TARGET_APPLIED || { zram_operation_rollback; return 1; }
    zram_tx_terminal COMMITTED || { say "ERROR: read-ahead target active but transaction archive failed; run zram-recover"; return 1; }
    say "EXPERIMENT ACTIVE: ZRAM queue read_ahead_kb=$_zrt_kb. This is a generic block-layer control; no performance benefit is assumed."
    say "Measure before/after, then run zram-restore."
}

zram_recover() {
    need_root || return 1; need_a4 || return $?
    migrate_config || return 1; read_config
    [ -r "$ZTX" ] || { say "No incomplete ZRAM transaction"; return 0; }
    zram_tx_identity_ok || { say "REFUSED: transaction identity mismatch or malformed journal"; return 2; }
    daemon_alive && { say "REFUSED: stop RAM Guard before transaction recovery"; return 2; }
    any_heavy_running && { say "REFUSED: Kodi/Stremio is running"; return 2; }
    mutation_conflict_guard || return $?
    mem_snapshot; [ "$MEM_VALID" = 1 ] && [ "$AVAIL_PCT" -ge "$ZRAM_RESIZE_MIN_AVAIL_PERCENT" ] 2>/dev/null || { say "REFUSED: insufficient verified free memory for recovery"; return 2; }
    zram_tx_load || return 2
    case "$TX_PHASE" in
        TARGET_APPLIED|COMMITTED)
            if zram_current_matches_tx_target; then
                zram_tx_terminal COMMITTED || return 1
                say "Recovered journal: target ZRAM state verified and transaction completed"
                return 0
            fi
            ;;
    esac
    # A reboot or completed rollback may already have restored the exact
    # pre-operation state. Close any non-target terminal/intermediate phase
    # without resetting ZRAM again when the live preimage is already verified.
    if zram_current_matches_tx_original; then
        zram_tx_terminal ROLLED_BACK || return 1
        say "Recovered journal: original pre-operation ZRAM state is already active"
        return 0
    fi
    case "$TX_OPERATION" in
        read-ahead-test|restore-read-ahead) : ;;
        *)
            capture_current_zram >/dev/null 2>&1; _zrec_cur_rc=$?
            if [ "$_zrec_cur_rc" -eq 0 ]; then
                [ "$CUR_ZRAM_DEV" = "$TX_DEV" ] || { say "REFUSED: recovery ZRAM device differs from journal"; return 2; }
                [ "$CUR_ZRAM_USED_KB" -le "$ZRAM_RESIZE_MAX_USED_KB" ] 2>/dev/null || {
                    say "REFUSED: recovery would reset $CUR_ZRAM_DEV with ${CUR_ZRAM_USED_KB}kB used (limit ${ZRAM_RESIZE_MAX_USED_KB}kB)"
                    say "Reduce memory/swap pressure or reboot before recovery; journal retained unchanged."
                    return 2
                }
                zram_swapoff_headroom_ok "$CUR_ZRAM_USED_KB" || return $?
            elif [ "$_zrec_cur_rc" -eq 2 ]; then
                say "REFUSED: multiple active ZRAM devices during recovery"
                return 2
            fi
            ;;
    esac
    zram_tx_phase_durable ROLLING_BACK >/dev/null 2>&1 || true
    if zram_restore_transaction_original; then zram_tx_terminal ROLLED_BACK || return 1; say "Recovered interrupted ZRAM transaction to its pre-operation state"; return 0; fi
    zram_tx_broken >/dev/null 2>&1 || true
    say "ERROR: recovery failed; BROKEN journal retained for diagnosis"
    return 1
}

zram_advice() {
    need_root || return 1; need_a4 || return $?
    migrate_config || return 1; read_config; mem_snapshot; swap_snapshot
    say "A4 RAM Guard ZRAM advice"
    say "swap total=${SWAP_TOTAL_KB}kB used=${SWAP_USED_KB}kB free=${SWAP_FREE_PCT}%"
    [ "$MEM_VALID" = 1 ] && say "MemAvailable=${MEM_AVAIL_KB}kB (${AVAIL_PCT}%)" || say "MemAvailable=unavailable"
    discover_active_zram; _za_rc=$?
    [ "$_za_rc" -eq 1 ] && { say "No active ZRAM; normal runtime will not create it"; return 0; }
    [ "$_za_rc" -eq 2 ] && { say "Multiple active ZRAM devices detected; experiments are disabled"; return 0; }
    say "active ZRAM: device=$ZR_DEV size=${ZR_SIZE_KB}kB used=${ZR_USED_KB}kB priority=$ZR_PRIO"
    [ "$SWAP_FREE_PCT" -le "$SWAP_LOW_FREE_PERCENT" ] 2>/dev/null && { say "Low swap headroom observed; explicit resize A/B target: ${ZRAM_EXPERIMENT_TARGET_MB} MiB"; say "Use only while idle: $BIN stop && $BIN zram-resize $ZRAM_EXPERIMENT_TARGET_MB"; } || say "Swap is not currently low; keep vendor size unless sustained exhaustion is demonstrated"
}

doctor() {
    need_root || return 1
    _doc_fail=0; _doc_warn=0; _doc_monitor_only=0
    read_config
    say "A4 RAM Guard doctor v$VERSION"
    say "config_source=module path=/data/adb/modules/a4_media_rm_compat/config.conf runtime_copy=$CONF"
    if identity_ok; then say "identity=PASS sdk=$ID_SDK device=$ID_DEVICE product=$ID_PRODUCT hardware=$ID_HARDWARE board=$ID_BOARD abi=${ID_ABI:-unknown}"; else say "identity=FAIL"; _doc_fail=1; fi
    _doc_selinux=$(getenforce 2>/dev/null); [ "$_doc_selinux" = Enforcing ] && say "selinux_global=PASS Enforcing" || { say "selinux_global=FAIL ${_doc_selinux:-unknown}"; _doc_fail=1; }
    _doc_mma=$(ls -Z /dev/mma 2>/dev/null | head -n 1); case "$_doc_mma" in *mstar_mma_device*) say "mma_label=PASS" ;; *) say "mma_label=FAIL"; _doc_fail=1 ;; esac
    find_busybox >/dev/null 2>&1 && say "magisk_busybox=PASS $BB" || { say "magisk_busybox=FAIL"; _doc_fail=1; }
    _doc_mod="$MODULES_ROOT/a4_media_rm_compat"
    if [ -r "$_doc_mod/sepolicy.rule" ]; then
        _doc_sha=""; find_busybox >/dev/null 2>&1 && _doc_sha=$("$BB" sha256sum "$_doc_mod/sepolicy.rule" 2>/dev/null | sed 's/[[:space:]].*$//')
        [ "$_doc_sha" = "$EXPECTED_POLICY_SHA256" ] && say "media_policy_payload=PASS sha256=$_doc_sha" || { say "media_policy_payload=FAIL sha256=${_doc_sha:-unavailable}"; _doc_fail=1; }
    else say "media_policy_payload=WARN integrated module policy not readable"; _doc_warn=1; fi
    say "media_policy_runtime=EXTERNAL_VALIDATION_REQUIRED"
    if [ "$AUTO_TUNE_ZRAM" = 0 ] && [ "$ZRAM_RESIZE_AT_BOOT_MB" -eq 0 ] 2>/dev/null; then say "mutation_mode=monitor_only"; else say "mutation_mode=opt_in_boot_mutation_configured"; fi
    say "zram_boot_config=target_mb=$ZRAM_RESIZE_AT_BOOT_MB swapoff_timeout_sec=$ZRAM_SWAPOFF_TIMEOUT_SEC manual_max_used_kb=$ZRAM_RESIZE_MAX_USED_KB boot_max_used_kb=$ZRAM_BOOT_MAX_USED_KB min_avail_pct=$ZRAM_RESIZE_MIN_AVAIL_PERCENT reserve_kb=$ZRAM_SWAPOFF_RESERVE_KB"
    memory_conflicts; if [ "$MEM_OWNERSHIP_STATE" = CLEAR ]; then say "memory_policy_ownership=PASS state=CLEAR no_known_writer_detected"; else say "memory_policy_ownership=WARN state=$MEM_OWNERSHIP_STATE confirmed=$MEM_CONFIRMED_COUNT possible=$MEM_POSSIBLE_COUNT mutations_blocked=1"; printf '%b\n' "$MEM_CONFLICT_REPORT"; _doc_monitor_only=1; [ "$AUTO_TUNE_ZRAM" = 0 ] && [ "$ZRAM_RESIZE_AT_BOOT_MB" -eq 0 ] 2>/dev/null || _doc_warn=1; fi
    vm_drift_check >/dev/null 2>&1
    if [ "$VM_DRIFT" -eq 1 ]; then say "vm_ownership=WARN $VM_DRIFT_REASON"; _doc_warn=1
    elif [ -r "$VM_OWNER" ]; then say "vm_ownership=PASS owned values unchanged"
    else say "vm_ownership=PASS no active A4RG VM ownership"; fi
    [ -r "$VM_SUSPEND" ] && { say "vm_mutation_suspended=WARN reason=EXTERNAL_WRITER_SUSPECTED"; _doc_warn=1; } || say "vm_mutation_suspended=0"
    if [ -r "$ZTX" ]; then zram_tx_load && say "zram_transaction=FAIL phase=$TX_PHASE operation=$TX_OPERATION id=$TX_ID" || say "zram_transaction=FAIL malformed"; _doc_fail=1; else say "zram_transaction=PASS none"; fi
    discover_active_zram; _doc_zrc=$?
    if [ "$_doc_zrc" -eq 0 ]; then selected_algo "$ZR_SYS"; zram_read_ahead "$ZR_SYS" >/dev/null 2>&1 || ZRAM_READ_AHEAD_KB=unavailable; say "zram=PASS device=$ZR_DEV size_kb=$ZR_SIZE_KB used_kb=$ZR_USED_KB algo=${SELECTED_ALGO:-unavailable} read_ahead_kb=$ZRAM_READ_AHEAD_KB"
    elif [ "$_doc_zrc" -eq 1 ]; then say "zram=WARN inactive"; _doc_warn=1
    else say "zram=WARN multiple_active"; _doc_warn=1; fi
    if daemon_alive; then
        _doc_hv=""; [ -r "$HEALTH" ] && { state_value "$HEALTH" version >/dev/null 2>&1 && _doc_hv=$STATE_VALUE; }
        [ "$_doc_hv" = "$VERSION" ] && say "daemon=PASS pid=$OWNER_PID version=$_doc_hv" || { say "daemon=FAIL pid=$OWNER_PID health_version=${_doc_hv:-unavailable}"; _doc_fail=1; }
    else say "daemon=WARN not_running"; _doc_warn=1; fi
    if [ "$_doc_fail" -eq 1 ]; then say "doctor_verdict=FAIL"; return 2; fi
    [ "$_doc_warn" -eq 1 ] && { say "doctor_verdict=WARN"; return 0; }
    [ "$_doc_monitor_only" -eq 1 ] && { say "doctor_verdict=PASS_MONITOR_ONLY"; return 0; }
    say "doctor_verdict=PASS"; return 0
}

boot_actions() {
    need_root || return 1
    need_a4 || return $?
    migrate_config || return 1
    read_config
    _ba_rc=0

    # Never stack a new destructive operation on a stale transaction. Recover
    # once, then defer the configured resize until the next boot.
    if [ -r "$ZTX" ]; then
        say "boot-action: incomplete ZRAM transaction detected; attempting safe recovery"
        if zram_recover; then
            say "boot-action: recovery complete; configured resize deferred until next boot"
            return 0
        fi
        say "boot-action: recovery failed; mutation skipped and journal retained"
        return 1
    fi

    if [ "$AUTO_TUNE_ZRAM" = 1 ]; then
        say "boot-action: explicit AUTO_TUNE_ZRAM=1"
        vm_tune || _ba_rc=1
    fi
    if [ "$ZRAM_RESIZE_AT_BOOT_MB" -ne 0 ] 2>/dev/null; then
        say "boot-action: configured ZRAM resize target=${ZRAM_RESIZE_AT_BOOT_MB}MiB"
        # Heavy apps' boot receivers (e.g. Stremio home channels, adj=100) are briefly non-cached right after
        # boot: retry only heavy-app refusals, bounded to 6 x 5 s, logging what blocked each attempt.
        _ba_try=0
        while :; do
            zram_resize "$ZRAM_RESIZE_AT_BOOT_MB" boot; _ba_zr=$?
            [ "$_ba_zr" -eq 0 ] && break
            if [ "$_ba_zr" -eq 2 ] && [ "$_ba_try" -lt 6 ] && any_heavy_running; then
                _ba_try=$((_ba_try + 1)); _ba_why=""
                for _ba_p in $HEAVY_PACKAGES; do for _ba_pid in $(pidof "$_ba_p" 2>/dev/null); do
                    _ba_why="$_ba_why $_ba_p:$_ba_pid:adj=$(cat "/proc/$_ba_pid/oom_score_adj" 2>/dev/null)"; done; done
                say "boot-action: heavy app active (${_ba_why# }); retry $_ba_try/6 in 5s"
                sleep 5; continue
            fi
            _ba_rc=1; break
        done
    fi
    if [ "$AUTO_TUNE_ZRAM" != 1 ] && [ "$ZRAM_RESIZE_AT_BOOT_MB" -eq 0 ] 2>/dev/null; then
        say "boot-actions: none configured"
    fi
    return "$_ba_rc"
}

install_files() {
    need_root || return 1
    need_a4 || return $?
    ensure_dirs || return 1

    _src="$0"; case "$_src" in /*) ;; *) _src="$(pwd)/$_src" ;; esac
    _dir=${_src%/*}
    _daemon_src="$_dir/a4rg-daemon.sh"
    [ -f "$_daemon_src" ] || { say "ERROR: companion daemon not found: $_daemon_src"; return 1; }

    _tmp_cli="$BIN.new.$$"
    _tmp_daemon="$DAEMON.new.$$"
    cp -f "$_src" "$_tmp_cli" || return 1
    cp -f "$_daemon_src" "$_tmp_daemon" || { rm -f "$_tmp_cli"; return 1; }
    chmod 700 "$_tmp_cli" "$_tmp_daemon" || { rm -f "$_tmp_cli" "$_tmp_daemon"; return 1; }
    mv -f "$_tmp_cli" "$BIN" || { rm -f "$_tmp_cli" "$_tmp_daemon"; return 1; }
    mv -f "$_tmp_daemon" "$DAEMON" || { rm -f "$_tmp_daemon"; return 1; }

    migrate_config || return 1
    say "Installed/updated runtime:"
    say "  $BIN"
    say "  $DAEMON"
}


install_persistent() {
    need_root || return 1
    if [ -f /data/adb/modules/a4_media_rm_compat/module.prop ]; then
        say "REFUSED: integrated Magisk module owns persistence."
        say "Use the module's service.sh; do not create a duplicate service.d launcher."
        return 2
    fi
    install_files || return 1
    mkdir -p /data/adb/service.d || return 1
    _tmp="$SERVICE_D.tmp.$$"
    cat > "$_tmp" <<EOF
#!/system/bin/sh
[ -x "$DAEMON" ] && "$DAEMON" service-entry >/dev/null 2>&1 &
exit 0
EOF
    chmod 700 "$_tmp" || return 1
    mv -f "$_tmp" "$SERVICE_D" || return 1
    say "Standalone persistence enabled: $SERVICE_D"
}

uninstall_runtime() {
    need_root || return 1
    if [ "${A4RG_MODULE_UNINSTALL:-0}" != 1 ] &&
       [ -f /data/adb/modules/a4_media_rm_compat/module.prop ]; then
        say "REFUSED: integrated Magisk module owns this runtime."
        say "Remove/disable the Magisk module instead of deleting live runtime files."
        return 2
    fi

    stop_daemon >/dev/null 2>&1 || {
        say "ERROR: daemon could not be stopped; runtime files preserved"
        return 1
    }
    _ur_restore=0
    restore_vm >/dev/null 2>&1 || _ur_restore=$?
    if [ "$_ur_restore" -eq 1 ]; then
        say "ERROR: VM rollback failed; runtime state preserved. Reboot restores vendor VM defaults."
        return 1
    fi
    if [ -r "$ZTX" ]; then
        say "REFUSED: unresolved ZRAM transaction journal is present; runtime state preserved."
        say "Run zram-recover (or reboot, then zram-recover) before standalone uninstall."
        return 2
    fi
    rm -f "$SERVICE_D" 2>/dev/null || true
    rm -rf "$BASE" 2>/dev/null || return 1
    say "A4 RAM Guard runtime removed"
}


usage() {
    cat <<EOF
A4 RAM Guard CLI v$VERSION

Commands:
  compat                   Exact A4/Magisk/SELinux/ZRAM compatibility report
  migrate-config           Create/migrate strict v1.6.1 config
  boot-actions              Internal: explicit opt-in VM/ZRAM boot actions
  start                    Start tiny low-priority monitor daemon
  stop                     Stop monitor daemon
  status                   Current RAM/swap/CMA + daemon summary
  doctor                   Unified compatibility/ownership/transaction verdict
  health                   Daemon RSS/CPU/loop/sample/log health
  snapshot                 Detailed on-demand system/media snapshot
  prepare [stremio|kodi]   Optional explicit VM tune/reclaim then report state
  launch [stremio|kodi]    Prepare then launch app
  vm-tune                  Explicitly apply configured swappiness/page-cluster
  restore                  Stop daemon + restore saved VM baseline
  zram-advice              Read-only ZRAM assessment
  zram-health              Detailed read-only ZRAM/compression health
  zram-resize [MB]         Explicit guarded 256..1024 MiB A/B resize
  zram-algo-test ALGO      Explicit advertised-algorithm A/B experiment
  zram-read-ahead-test KB  Explicit generic block read-ahead A/B experiment
  zram-recover             Recover/rollback an interrupted ZRAM transaction
  zram-restore             Restore saved vendor ZRAM baseline
  install                  Deploy CLI+daemon runtime pair
  install-persistent       Standalone mode only; refuses if integrated module owns boot
  uninstall                Remove standalone/runtime state
  help

v1.6.1 defaults:
  adaptive monitor: 30s idle / 10s heavy / 5s pressure
  detailed telemetry: app-entry, pressure transition, 5-min playback, snapshot
  daemon priority: nice +10; idle I/O priority best-effort
  logs: 2 MiB + one rotation
  AUTO_TUNE_ZRAM=0
  no normal-runtime ZRAM resize
  competing memory-policy writers block mutations but never monitoring
  every ZRAM mutation is journalled, durability-synced before destructive phases, verified and rollback-capable
  no CPU governor/cpuset/thermal, LMK/minfree, oom_score_adj, disk swap, CMA/MMA or SELinux mutation
  no automatic mid-playback force-stop
EOF
}

main() {
    validate_base_path || exit 2
    _cmd="${1:-status}"
    case "$_cmd" in
        compat) compat ;;
        migrate-config) need_root && need_a4 && migrate_config ;;
        boot-actions) boot_actions ;;
        start) start_daemon ;;
        stop) stop_daemon ;;
        status) status ;;
        doctor) doctor ;;
        health) health ;;
        snapshot) snapshot ;;
        prepare) prepare "${2:-stremio}" ;;
        launch) launch "${2:-stremio}" ;;
        vm-tune) vm_tune ;;
        restore)
            stop_daemon || exit 1
            restore_vm
            ;;
        zram-advice) zram_advice ;;
        zram-health) zram_health ;;
        zram-resize) zram_resize "${2:-$ZRAM_EXPERIMENT_TARGET_MB}" ;;
        zram-algo-test) zram_algo_test "${2:-}" ;;
        zram-read-ahead-test) zram_read_ahead_test "${2:-}" ;;
        zram-read-ahead) [ "${2:-}" = test ] && zram_read_ahead_test "${3:-}" || { say "Usage: zram-read-ahead test KB"; exit 2; } ;;
        zram-recover) zram_recover ;;
        zram-restore) zram_restore ;;
        install) install_files ;;
        install-persistent) install_persistent ;;
        uninstall) uninstall_runtime ;;
        help|-h|--help) usage ;;
        *) say "Unknown command: $_cmd"; usage; exit 2 ;;
    esac
}

[ "${A4RG_LIBRARY_ONLY:-0}" = 1 ] || main "$@"

#!/system/bin/sh
# A4 RAM Guard daemon v1.7.0
#
# Always-running component only. It intentionally excludes installation,
# ZRAM resize, reclaim, snapshot and other on-demand CLI features.
#
# Hot-path design:
# - adaptive 30s idle / 10s heavy-app / 5s pressure cadence
# - /proc and /sys parsing with shell built-ins
# - no ps/dumpsys in an ordinary fast sample
# - heavyweight telemetry only on app entry, pressure transition, or every
#   5 minutes during heavy foreground playback
# - batched bounded logs
# - no automatic VM/ZRAM mutation

VERSION="1.7.0"
BASE="${A4RG_BASE:-/data/adb/a4-ram-guard}"
CONF="$BASE/config.conf"
LOCKDIR="$BASE/daemon.lock"
LOCKOWNER="$LOCKDIR/owner"
HEALTH="$BASE/health.state"
LOGDIR="$BASE/logs"
LOG="$LOGDIR/guard.log"
LOG1="$LOGDIR/guard.log.1"
WINDOW_TMP="$BASE/.window.$$"
ACTIVITY_TMP="$BASE/.activity.$$"
PS_TMP="$BASE/.ps.$$"
ENTRY_STATUS="$BASE/service-entry.state"
VM_OWNER="$BASE/vm-owner.state"
VM_SUSPEND="$BASE/vm-mutation-suspended.state"

# Hard bounds for hostile/corrupt state. These are deliberately small.
MAX_HEAVY_PACKAGES=8
MAX_PACKAGE_LEN=128
MAX_TMP_BYTES=524288
LOG_BATCH_MAX_CHARS=32768

# Exact A4 identity established by diagnostics.
EXPECT_SDK=28
EXPECT_DEVICE="xiaoyushan"
EXPECT_PRODUCT="xiaoyushan_emT"
EXPECT_HARDWARE="m7322"
EXPECT_BOARD="m7322"
EXPECT_ABI="armeabi-v7a"

# Safe monitor defaults. Config can override only whitelisted validated values.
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
LOG_SIZE_CHECK_EVERY=32

# Runtime scalar state only.
PREV_CPU_TOTAL=""
PREV_CPU_IDLE=""
PREV_CPU_IOWAIT=""
PREV_PSWPIN=""
PREV_PSWPOUT=""
PREV_PGMAJFAULT=""
PREV_DIRECT_RECLAIM=""
PREV_KSWAP_SCAN=""
PREV_KSWAP_STEAL=""

FG_HEAVY=""
HEAVY_RUNNING=""
LAST_FG_PROBE_S=0
LAST_DETAIL_S=0
LAST_PLAYBACK_HEARTBEAT_S=0
LAST_IDLE_HEARTBEAT_S=0
LAST_PRESSURE_STATE="UNKNOWN"
LAST_FG_HEAVY=""
CRIT_STREAK=0

LOOP_COUNT=0
DETAIL_COUNT=0
LOG_FLUSH_COUNT=0
MISSED_CYCLES=0
AVG_WINDOW_SUM_CS=0
AVG_WINDOW_N=0
LAST_AVG_CS=0
MAX_SAMPLE_CS=0
LAST_SAMPLE_CS=0
FIRST_SAMPLE=1
SLEEP_PID=""

BB=""
DEC_RESULT=""
CMP_RESULT=0
DELTA_RESULT=0
UPTIME_S=0
UPTIME_CS=0
PSI_RESULT="NA"
MEMINFO_VALID=0
METRICS_ERROR_COUNT=0
BATCH_DROPPED=0
DAEMON_NICE="unknown"
DAEMON_IOPRIO="unknown"
CPUFREQ_CAP="unknown"
ZRAM_SYSFS_CAP="disabled"

validate_base_path() {
    case "$BASE" in
        /data/adb/a4-ram-guard|/tmp/a4rg-test-*|/data/local/tmp/a4rg-test-*) return 0 ;;
        *) printf '%s\n' "ERROR: unsafe A4RG_BASE: $BASE" >&2; return 1 ;;
    esac
}

identity_ok() {
    [ "${A4RG_SKIP_IDENTITY:-0}" = 1 ] && return 0

    _id_sdk=$(getprop ro.build.version.sdk 2>/dev/null)
    _id_device=$(getprop ro.product.device 2>/dev/null)
    _id_product=$(getprop ro.product.name 2>/dev/null)
    _id_hw=$(getprop ro.hardware 2>/dev/null)
    _id_board=$(getprop ro.board.platform 2>/dev/null)
    _id_abi=$(getprop ro.product.cpu.abi 2>/dev/null)

    [ "$_id_sdk" = "$EXPECT_SDK" ] &&
    [ "$_id_device" = "$EXPECT_DEVICE" ] &&
    [ "$_id_product" = "$EXPECT_PRODUCT" ] &&
    [ "$_id_hw" = "$EXPECT_HARDWARE" ] &&
    [ "$_id_board" = "$EXPECT_BOARD" ]
}

is_uint() {
    case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
}

state_value() {
    _sv_file="$1"; _sv_key="$2"; STATE_VALUE=""
    [ -r "$_sv_file" ] || return 1
    while IFS='=' read -r _sv_k _sv_v; do
        [ "$_sv_k" = "$_sv_key" ] && { STATE_VALUE="$_sv_v"; return 0; }
    done < "$_sv_file"
    return 1
}

vm_owner_identity_current() {
    [ -r "$VM_OWNER" ] || return 1
    [ "${A4RG_SKIP_IDENTITY:-0}" = 1 ] && return 0
    state_value "$VM_OWNER" kernel || return 1; _voi_kernel=$STATE_VALUE
    state_value "$VM_OWNER" build || return 1; _voi_build=$STATE_VALUE
    state_value "$VM_OWNER" device || return 1; _voi_device=$STATE_VALUE
    state_value "$VM_OWNER" product || return 1; _voi_product=$STATE_VALUE
    [ "$_voi_kernel" = "$(/system/bin/uname -r 2>/dev/null)" ] &&
    [ "$_voi_build" = "$(/system/bin/getprop ro.build.fingerprint 2>/dev/null)" ] &&
    [ "$_voi_device" = "$(/system/bin/getprop ro.product.device 2>/dev/null)" ] &&
    [ "$_voi_product" = "$(/system/bin/getprop ro.product.name 2>/dev/null)" ]
}

vm_drift_watch() {
    VM_DRIFT_EVENT=""
    [ -r "$VM_OWNER" ] || return 0
    [ ! -e "$VM_SUSPEND" ] || return 0
    # A stale owner after an OTA/reboot is diagnostic state, not evidence that
    # a live external writer changed this boot's VM values.
    vm_owner_identity_current || return 0
    state_value "$VM_OWNER" swappiness || return 0; _vdw_sw_exp=$STATE_VALUE
    state_value "$VM_OWNER" page_cluster || return 0; _vdw_pc_exp=$STATE_VALUE
    _vdw_sw=""; _vdw_pc=""
    [ -r /proc/sys/vm/swappiness ] && IFS= read -r _vdw_sw < /proc/sys/vm/swappiness
    [ -r /proc/sys/vm/page-cluster ] && IFS= read -r _vdw_pc < /proc/sys/vm/page-cluster
    [ "$_vdw_sw" = "$_vdw_sw_exp" ] && [ "$_vdw_pc" = "$_vdw_pc_exp" ] && return 0
    _vdw_tmp="$VM_SUSPEND.tmp.$$"
    umask 077
    {
        echo "schema=160"
        echo "reason=EXTERNAL_WRITER_SUSPECTED"
        echo "expected_swappiness=$_vdw_sw_exp"
        echo "current_swappiness=${_vdw_sw:-unreadable}"
        echo "expected_page_cluster=$_vdw_pc_exp"
        echo "current_page_cluster=${_vdw_pc:-unreadable}"
        echo "time=$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo unknown)"
    } > "$_vdw_tmp" 2>/dev/null || { rm -f "$_vdw_tmp"; return 0; }
    chmod 600 "$_vdw_tmp" 2>/dev/null || true
    if mv -f "$_vdw_tmp" "$VM_SUSPEND" 2>/dev/null; then
        VM_DRIFT_EVENT="expected_swappiness=$_vdw_sw_exp current_swappiness=${_vdw_sw:-unreadable} expected_page_cluster=$_vdw_pc_exp current_page_cluster=${_vdw_pc:-unreadable}"
    else
        rm -f "$_vdw_tmp" 2>/dev/null || true
    fi
    return 0
}

valid_range() {
    _vr_v="$1"; _vr_min="$2"; _vr_max="$3"
    is_uint "$_vr_v" || return 1
    [ "$_vr_v" -ge "$_vr_min" ] 2>/dev/null &&
        [ "$_vr_v" -le "$_vr_max" ] 2>/dev/null
}

strip_zeros_to_dec() {
    _sz_v="${1:-0}"
    case "$_sz_v" in ''|*[!0-9]*) _sz_v=0 ;; esac
    while [ "${#_sz_v}" -gt 1 ] && [ "${_sz_v#0}" != "$_sz_v" ]; do
        _sz_v=${_sz_v#0}
    done
    DEC_RESULT="$_sz_v"
}

dec_cmp() {
    strip_zeros_to_dec "$1"; _dc_a="$DEC_RESULT"
    strip_zeros_to_dec "$2"; _dc_b="$DEC_RESULT"
    if [ "${#_dc_a}" -lt "${#_dc_b}" ]; then CMP_RESULT=-1; return 0; fi
    if [ "${#_dc_a}" -gt "${#_dc_b}" ]; then CMP_RESULT=1; return 0; fi
    while [ -n "$_dc_a" ]; do
        _dc_ar=${_dc_a#?}; _dc_ad=${_dc_a%"$_dc_ar"}
        _dc_br=${_dc_b#?}; _dc_bd=${_dc_b%"$_dc_br"}
        if [ "$_dc_ad" -lt "$_dc_bd" ]; then CMP_RESULT=-1; return 0; fi
        if [ "$_dc_ad" -gt "$_dc_bd" ]; then CMP_RESULT=1; return 0; fi
        _dc_a=$_dc_ar; _dc_b=$_dc_br
    done
    CMP_RESULT=0
}

dec_add() {
    strip_zeros_to_dec "$1"; _da_a="$DEC_RESULT"
    strip_zeros_to_dec "$2"; _da_b="$DEC_RESULT"
    _da_c=0; _da_out=""
    while [ -n "$_da_a" ] || [ -n "$_da_b" ] || [ "$_da_c" -gt 0 ]; do
        _da_ad=0; _da_bd=0
        if [ -n "$_da_a" ]; then
            _da_ap=${_da_a%?}; _da_ad=${_da_a#"$_da_ap"}; _da_a=$_da_ap
        fi
        if [ -n "$_da_b" ]; then
            _da_bp=${_da_b%?}; _da_bd=${_da_b#"$_da_bp"}; _da_b=$_da_bp
        fi
        _da_sum=$((_da_ad + _da_bd + _da_c))
        _da_digit=$((_da_sum % 10))
        _da_c=$((_da_sum / 10))
        _da_out="${_da_digit}${_da_out}"
    done
    strip_zeros_to_dec "${_da_out:-0}"
}

dec_sub() {
    # Non-negative a-b; caller guarantees a>=b.
    strip_zeros_to_dec "$1"; _ds_a="$DEC_RESULT"
    strip_zeros_to_dec "$2"; _ds_b="$DEC_RESULT"
    _ds_borrow=0; _ds_out=""
    while [ -n "$_ds_a" ] || [ -n "$_ds_b" ]; do
        _ds_ad=0; _ds_bd=0
        if [ -n "$_ds_a" ]; then
            _ds_ap=${_ds_a%?}; _ds_ad=${_ds_a#"$_ds_ap"}; _ds_a=$_ds_ap
        fi
        if [ -n "$_ds_b" ]; then
            _ds_bp=${_ds_b%?}; _ds_bd=${_ds_b#"$_ds_bp"}; _ds_b=$_ds_bp
        fi
        _ds_n=$((_ds_ad - _ds_borrow - _ds_bd))
        if [ "$_ds_n" -lt 0 ]; then
            _ds_n=$((_ds_n + 10)); _ds_borrow=1
        else
            _ds_borrow=0
        fi
        _ds_out="${_ds_n}${_ds_out}"
    done
    strip_zeros_to_dec "${_ds_out:-0}"
}

safe_delta() {
    _sd_cur="${1:-0}"; _sd_prev="${2:-}"
    if [ -z "$_sd_prev" ]; then DELTA_RESULT=0; return 0; fi
    dec_cmp "$_sd_cur" "$_sd_prev"
    if [ "$CMP_RESULT" -lt 0 ]; then DELTA_RESULT=0; return 0; fi
    dec_sub "$_sd_cur" "$_sd_prev"
    DELTA_RESULT="$DEC_RESULT"
    # An interval delta should be small; refuse impossible values rather than
    # feeding a huge decimal into Android mksh's 32-bit arithmetic.
    if [ "${#_DELTA_RESULT}" -gt 9 ]; then DELTA_RESULT=0; fi
}

uptime_now() {
    _un_raw=0
    read -r _un_raw _un_rest < /proc/uptime 2>/dev/null || _un_raw=0
    _un_s=${_un_raw%%.*}
    is_uint "$_un_s" || _un_s=0
    _un_f=${_un_raw#*.}
    [ "$_un_f" = "$_un_raw" ] && _un_f=0
    case "$_un_f" in
        '') _un_f=00 ;;
        ?) _un_f="${_un_f}0" ;;
        *)
            _un_tail=${_un_f#??}
            _un_f=${_un_f%"$_un_tail"}
            ;;
    esac
    case "$_un_f" in *[!0-9]*) _un_f=00 ;; esac
    UPTIME_S="$_un_s"
    strip_zeros_to_dec "${_un_s}${_un_f}"
    UPTIME_CS="$DEC_RESULT"
}

find_busybox() {
    if [ -x /data/adb/magisk/busybox ]; then
        BB=/data/adb/magisk/busybox
        return 0
    fi
    _fb_mp=$(magisk --path 2>/dev/null)
    if [ -n "$_fb_mp" ] && [ -x "$_fb_mp/busybox" ]; then
        BB="$_fb_mp/busybox"
        return 0
    fi
    BB=""
    return 1
}

run_bounded() {
    _rb_sec="$1"; shift
    if [ -n "$BB" ]; then
        "$BB" timeout "$_rb_sec" "$@"
        return $?
    fi
    command -v timeout >/dev/null 2>&1 || return 125
    timeout "$_rb_sec" "$@"
}

run_bounded_to_file() {
    _rtf_sec="$1"; _rtf_file="$2"; shift 2
    rm -f "$_rtf_file" 2>/dev/null || true
    run_bounded "$_rtf_sec" "$@" >"$_rtf_file" 2>/dev/null
    _rtf_rc=$?
    [ "$_rtf_rc" -eq 0 ] || { rm -f "$_rtf_file" 2>/dev/null || true; return "$_rtf_rc"; }

    # Reject unexpectedly large service output instead of retaining/parsing it.
    if [ -n "$BB" ]; then
        _rtf_bytes=$("$BB" wc -c < "$_rtf_file" 2>/dev/null)
    else
        _rtf_bytes=$(wc -c < "$_rtf_file" 2>/dev/null)
    fi
    if ! is_uint "$_rtf_bytes" || [ "$_rtf_bytes" -gt "$MAX_TMP_BYTES" ] 2>/dev/null; then
        rm -f "$_rtf_file" 2>/dev/null || true
        return 124
    fi
    return 0
}


sanitize_pkg_list() {
    _sp_in="${1:-}"; _sp_max="${2:-$MAX_HEAVY_PACKAGES}"
    _sp_out=""; _sp_count=0
    valid_range "$_sp_max" 1 32 || _sp_max="$MAX_HEAVY_PACKAGES"

    for _sp_item in $_sp_in; do
        [ "$_sp_count" -ge "$_sp_max" ] && break
        [ "${#_sp_item}" -le "$MAX_PACKAGE_LEN" ] || continue
        case "$_sp_item" in
            ''|*[!A-Za-z0-9._:-]*|[!A-Za-z0-9]*) continue ;;
        esac
        _sp_seen=0
        for _sp_existing in $_sp_out; do
            [ "$_sp_existing" = "$_sp_item" ] && { _sp_seen=1; break; }
        done
        [ "$_sp_seen" -eq 1 ] && continue
        _sp_out="${_sp_out}${_sp_out:+ }$_sp_item"
        _sp_count=$((_sp_count + 1))
    done
    DEC_RESULT="$_sp_out"
}


load_config_once() {
    [ -r "$CONF" ] || return 0
    while IFS='=' read -r _lc_key _lc_val; do
        case "$_lc_key" in ''|'#'*) continue ;; esac
        case "$_lc_val" in
            \"*\") _lc_val=${_lc_val#\"}; _lc_val=${_lc_val%\"} ;;
            \'*\') _lc_val=${_lc_val#\'}; _lc_val=${_lc_val%\'} ;;
        esac
        case "$_lc_key" in
            HEAVY_PACKAGES)
                sanitize_pkg_list "$_lc_val" "$MAX_HEAVY_PACKAGES"
                [ -n "$DEC_RESULT" ] && HEAVY_PACKAGES="$DEC_RESULT"
                ;;
            IDLE_SEC) valid_range "$_lc_val" 15 300 && IDLE_SEC="$_lc_val" ;;
            HEAVY_SEC) valid_range "$_lc_val" 5 60 && HEAVY_SEC="$_lc_val" ;;
            PRESSURE_SEC) valid_range "$_lc_val" 5 30 && PRESSURE_SEC="$_lc_val" ;;
            FOREGROUND_CACHE_SEC) valid_range "$_lc_val" 10 120 && FOREGROUND_CACHE_SEC="$_lc_val" ;;
            PLAYBACK_HEARTBEAT_SEC) valid_range "$_lc_val" 30 600 && PLAYBACK_HEARTBEAT_SEC="$_lc_val" ;;
            IDLE_HEARTBEAT_SEC) valid_range "$_lc_val" 60 1800 && IDLE_HEARTBEAT_SEC="$_lc_val" ;;
            DETAIL_PLAYBACK_SEC) valid_range "$_lc_val" 120 1800 && DETAIL_PLAYBACK_SEC="$_lc_val" ;;
            WARN_AVAILABLE_PERCENT) valid_range "$_lc_val" 5 50 && WARN_AVAILABLE_PERCENT="$_lc_val" ;;
            CRITICAL_AVAILABLE_PERCENT) valid_range "$_lc_val" 2 30 && CRITICAL_AVAILABLE_PERCENT="$_lc_val" ;;
            EMERGENCY_AVAILABLE_PERCENT) valid_range "$_lc_val" 1 20 && EMERGENCY_AVAILABLE_PERCENT="$_lc_val" ;;
            PRESSURE_SUSTAIN_SAMPLES) valid_range "$_lc_val" 1 12 && PRESSURE_SUSTAIN_SAMPLES="$_lc_val" ;;
            SWAP_LOW_FREE_PERCENT) valid_range "$_lc_val" 1 50 && SWAP_LOW_FREE_PERCENT="$_lc_val" ;;
            SWAP_STARVED_FREE_PERCENT) valid_range "$_lc_val" 1 25 && SWAP_STARVED_FREE_PERCENT="$_lc_val" ;;
            LOG_MAX_KB) valid_range "$_lc_val" 512 8192 && LOG_MAX_KB="$_lc_val" ;;
            *) : ;;
        esac
    done < "$CONF"

    # Relationship validation prevents malformed config from producing hot loops.
    [ "$HEAVY_SEC" -le "$IDLE_SEC" ] 2>/dev/null || { HEAVY_SEC=10; IDLE_SEC=30; }
    [ "$PRESSURE_SEC" -le "$HEAVY_SEC" ] 2>/dev/null || PRESSURE_SEC=5
    [ "$FOREGROUND_CACHE_SEC" -ge "$HEAVY_SEC" ] 2>/dev/null || FOREGROUND_CACHE_SEC="$HEAVY_SEC"
    [ "$PLAYBACK_HEARTBEAT_SEC" -ge "$HEAVY_SEC" ] 2>/dev/null || PLAYBACK_HEARTBEAT_SEC=60
    [ "$IDLE_HEARTBEAT_SEC" -ge "$IDLE_SEC" ] 2>/dev/null || IDLE_HEARTBEAT_SEC=300
    [ "$DETAIL_PLAYBACK_SEC" -ge "$PLAYBACK_HEARTBEAT_SEC" ] 2>/dev/null || DETAIL_PLAYBACK_SEC=300

    if [ "$WARN_AVAILABLE_PERCENT" -le "$CRITICAL_AVAILABLE_PERCENT" ] 2>/dev/null ||
       [ "$CRITICAL_AVAILABLE_PERCENT" -le "$EMERGENCY_AVAILABLE_PERCENT" ] 2>/dev/null; then
        WARN_AVAILABLE_PERCENT=15
        CRITICAL_AVAILABLE_PERCENT=8
        EMERGENCY_AVAILABLE_PERCENT=5
    fi
    [ "$SWAP_STARVED_FREE_PERCENT" -le "$SWAP_LOW_FREE_PERCENT" ] 2>/dev/null ||
        SWAP_STARVED_FREE_PERCENT=5
}


ensure_dirs() {
    mkdir -p "$BASE" "$LOGDIR" 2>/dev/null || return 1
    chmod 700 "$BASE" "$LOGDIR" 2>/dev/null || true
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

atomic_write_owner() {
    _awo_tmp="$LOCKOWNER.tmp.$$"
    proc_start_ticks $$ || return 1
    {
        echo "pid=$$"
        echo "start_ticks=$PROC_START_TICKS"
    } >"$_awo_tmp" 2>/dev/null || return 1
    chmod 600 "$_awo_tmp" 2>/dev/null || true
    mv -f "$_awo_tmp" "$LOCKOWNER" 2>/dev/null || return 1
}

owner_values() {
    OWNER_PID=""; OWNER_START=""
    [ -r "$LOCKOWNER" ] || return 1
    while IFS='=' read -r _ov_k _ov_v; do
        case "$_ov_k" in
            pid) OWNER_PID="$_ov_v" ;;
            start_ticks) OWNER_START="$_ov_v" ;;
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

acquire_lock() {
    _al_try=0
    while [ "$_al_try" -lt 3 ]; do
        if mkdir "$LOCKDIR" 2>/dev/null; then
            atomic_write_owner || { rm -rf "$LOCKDIR" 2>/dev/null; return 1; }
            return 0
        fi
        daemon_alive && return 2
        sleep 1
        _al_try=$((_al_try + 1))
    done
    daemon_alive && return 2
    rm -rf "$LOCKDIR" 2>/dev/null || return 1
    mkdir "$LOCKDIR" 2>/dev/null || return 1
    atomic_write_owner || return 1
}

release_lock() {
    owner_values || return 0
    [ "$OWNER_PID" = "$$" ] || return 0
    rm -f "$LOCKOWNER" 2>/dev/null || true
    rmdir "$LOCKDIR" 2>/dev/null || rm -rf "$LOCKDIR" 2>/dev/null || true
}

apply_low_priority() {
    DAEMON_NICE="unchanged"
    DAEMON_IOPRIO="unsupported"

    # Prefer Magisk BusyBox: semantics are stable across this old vendor userspace.
    if [ -n "$BB" ]; then
        "$BB" renice 10 $$ >/dev/null 2>&1 && DAEMON_NICE="requested_10"
        if "$BB" ionice -c 3 -p $$ >/dev/null 2>&1; then
            DAEMON_IOPRIO="idle"
        else
            DAEMON_IOPRIO="unsupported_or_failed"
        fi
    else
        if command -v renice >/dev/null 2>&1; then
            renice 10 $$ >/dev/null 2>&1 && DAEMON_NICE="requested_10"
        fi
        if command -v ionice >/dev/null 2>&1 && ionice -c 3 -p $$ >/dev/null 2>&1; then
            DAEMON_IOPRIO="idle"
        fi
    fi

    # Read the effective nice field (proc stat field 19; split field 17 here).
    if [ -r "/proc/$$/stat" ]; then
        IFS= read -r _alp_line < "/proc/$$/stat" 2>/dev/null || _alp_line=""
        _alp_rest=${_alp_line##*) }
        set -- $_alp_rest
        _alp_nice=${17:-}
        is_uint "${_alp_nice#-}" && DAEMON_NICE="$_alp_nice"
    fi
}


meminfo_snapshot() {
    MEM_TOTAL_KB=0
    MEM_AVAIL_KB=0
    CMA_TOTAL_KB=-1
    CMA_FREE_KB=-1
    MEMINFO_VALID=0
    MEM_TOTAL_SEEN=0
    MEM_AVAIL_SEEN=0

    [ -r /proc/meminfo ] || { AVAIL_PCT=0; return 0; }
    while read -r _mi_key _mi_val _mi_unit _mi_rest; do
        is_uint "$_mi_val" || continue
        case "$_mi_key" in
            MemTotal:) MEM_TOTAL_KB=$_mi_val; MEM_TOTAL_SEEN=1 ;;
            MemAvailable:) MEM_AVAIL_KB=$_mi_val; MEM_AVAIL_SEEN=1 ;;
            CmaTotal:) CMA_TOTAL_KB=$_mi_val ;;
            CmaFree:) CMA_FREE_KB=$_mi_val ;;
        esac
    done < /proc/meminfo 2>/dev/null

    if [ "$MEM_TOTAL_SEEN" -eq 1 ] 2>/dev/null &&
       [ "$MEM_AVAIL_SEEN" -eq 1 ] 2>/dev/null &&
       [ "$MEM_TOTAL_KB" -gt 0 ] 2>/dev/null; then
        AVAIL_PCT=$((MEM_AVAIL_KB * 100 / MEM_TOTAL_KB))
        MEMINFO_VALID=1
    else
        AVAIL_PCT=0
    fi
}


swap_snapshot() {
    SWAP_TOTAL_KB=0; SWAP_USED_KB=0; SWAP_FREE_PCT=100
    _ss_header=1
    while read -r _ss_dev _ss_type _ss_size _ss_used _ss_prio _ss_rest; do
        if [ "$_ss_header" -eq 1 ]; then _ss_header=0; continue; fi
        is_uint "$_ss_size" || continue
        is_uint "$_ss_used" || _ss_used=0
        SWAP_TOTAL_KB=$((SWAP_TOTAL_KB + _ss_size))
        SWAP_USED_KB=$((SWAP_USED_KB + _ss_used))
    done < /proc/swaps 2>/dev/null
    if [ "$SWAP_TOTAL_KB" -gt 0 ]; then
        _ss_free=$((SWAP_TOTAL_KB - SWAP_USED_KB))
        [ "$_ss_free" -lt 0 ] && _ss_free=0
        SWAP_FREE_PCT=$((_ss_free * 100 / SWAP_TOTAL_KB))
    fi
}

vmstat_snapshot() {
    PSWPIN=0; PSWPOUT=0; PGMAJFAULT=0
    DIRECT_RECLAIM=0; KSWAP_SCAN=0; KSWAP_STEAL=0
    while read -r _vs_k _vs_v _vs_rest; do
        is_uint "$_vs_v" || continue
        case "$_vs_k" in
            pswpin) PSWPIN=$_vs_v ;;
            pswpout) PSWPOUT=$_vs_v ;;
            pgmajfault) PGMAJFAULT=$_vs_v ;;
            pgscan_direct*|allocstall*)
                dec_add "$DIRECT_RECLAIM" "$_vs_v"; DIRECT_RECLAIM="$DEC_RESULT"
                ;;
            pgscan_kswapd*)
                dec_add "$KSWAP_SCAN" "$_vs_v"; KSWAP_SCAN="$DEC_RESULT"
                ;;
            pgsteal_kswapd*)
                dec_add "$KSWAP_STEAL" "$_vs_v"; KSWAP_STEAL="$DEC_RESULT"
                ;;
        esac
    done < /proc/vmstat 2>/dev/null
}

cpu_snapshot() {
    CPU_TOTAL=0; CPU_IDLE=0; CPU_IOWAIT=0
    read -r _cs_cpu _cs_user _cs_nice _cs_system _cs_idle _cs_iowait \
        _cs_irq _cs_softirq _cs_steal _cs_guest _cs_guestnice < /proc/stat 2>/dev/null || return 0
    [ "$_cs_cpu" = cpu ] || return 0
    for _cs_n in "${_cs_user:-0}" "${_cs_nice:-0}" "${_cs_system:-0}" "${_cs_idle:-0}" \
        "${_cs_iowait:-0}" "${_cs_irq:-0}" "${_cs_softirq:-0}" "${_cs_steal:-0}"; do
        is_uint "$_cs_n" || _cs_n=0
        dec_add "$CPU_TOTAL" "$_cs_n"; CPU_TOTAL="$DEC_RESULT"
    done
    CPU_IDLE="${_cs_idle:-0}"; is_uint "$CPU_IDLE" || CPU_IDLE=0
    CPU_IOWAIT="${_cs_iowait:-0}"; is_uint "$CPU_IOWAIT" || CPU_IOWAIT=0
}

psi_read() {
    _pr_resource="$1"; _pr_kind="$2"; PSI_RESULT=NA
    _pr_file="/proc/pressure/$_pr_resource"
    [ -r "$_pr_file" ] || return 0
    while read -r _pr_k _pr_rest; do
        [ "$_pr_k" = "$_pr_kind" ] || continue
        for _pr_field in $_pr_rest; do
            case "$_pr_field" in avg10=*) PSI_RESULT=${_pr_field#avg10=}; return 0 ;; esac
        done
    done < "$_pr_file"
}

psi_int() {
    _pi_v="${1:-NA}"
    case "$_pi_v" in NA|'') DEC_RESULT=0 ;; *)
        _pi_v=${_pi_v%%.*}
        is_uint "$_pi_v" && DEC_RESULT="$_pi_v" || DEC_RESULT=0
        ;;
    esac
}

collect_fast_metrics() {
    meminfo_snapshot
    swap_snapshot
    vmstat_snapshot

    safe_delta "$PSWPIN" "$PREV_PSWPIN"; D_PSWPIN=$DELTA_RESULT
    safe_delta "$PSWPOUT" "$PREV_PSWPOUT"; D_PSWPOUT=$DELTA_RESULT
    safe_delta "$PGMAJFAULT" "$PREV_PGMAJFAULT"; D_PGMAJFAULT=$DELTA_RESULT
    safe_delta "$DIRECT_RECLAIM" "$PREV_DIRECT_RECLAIM"; D_DIRECT_RECLAIM=$DELTA_RESULT
    safe_delta "$KSWAP_SCAN" "$PREV_KSWAP_SCAN"; D_KSWAP_SCAN=$DELTA_RESULT
    safe_delta "$KSWAP_STEAL" "$PREV_KSWAP_STEAL"; D_KSWAP_STEAL=$DELTA_RESULT
    PREV_PSWPIN=$PSWPIN; PREV_PSWPOUT=$PSWPOUT; PREV_PGMAJFAULT=$PGMAJFAULT
    PREV_DIRECT_RECLAIM=$DIRECT_RECLAIM; PREV_KSWAP_SCAN=$KSWAP_SCAN; PREV_KSWAP_STEAL=$KSWAP_STEAL

    cpu_snapshot
    safe_delta "$CPU_TOTAL" "$PREV_CPU_TOTAL"; _cf_dtotal=$DELTA_RESULT
    safe_delta "$CPU_IDLE" "$PREV_CPU_IDLE"; _cf_didle=$DELTA_RESULT
    safe_delta "$CPU_IOWAIT" "$PREV_CPU_IOWAIT"; _cf_diowait=$DELTA_RESULT
    PREV_CPU_TOTAL=$CPU_TOTAL; PREV_CPU_IDLE=$CPU_IDLE; PREV_CPU_IOWAIT=$CPU_IOWAIT

    CPU_BUSY_PCT=0; CPU_IOWAIT_PCT=0
    if is_uint "$_cf_dtotal" && [ "$_cf_dtotal" -gt 0 ] 2>/dev/null &&
       [ "${#_cf_dtotal}" -le 9 ]; then
        _cf_nonbusy=$((_cf_didle + _cf_diowait))
        [ "$_cf_nonbusy" -gt "$_cf_dtotal" ] && _cf_nonbusy=$_cf_dtotal
        CPU_BUSY_PCT=$(((_cf_dtotal - _cf_nonbusy) * 100 / _cf_dtotal))
        CPU_IOWAIT_PCT=$((_cf_diowait * 100 / _cf_dtotal))
    fi

    psi_read memory some; PSI_MEM_SOME10=$PSI_RESULT
    psi_read memory full; PSI_MEM_FULL10=$PSI_RESULT

    LOAD1=NA; PROCS_RUNNING=NA
    read -r LOAD1 _cf_l5 _cf_l15 _cf_runq _cf_lastpid < /proc/loadavg 2>/dev/null || LOAD1=NA
    _cf_run=${_cf_runq%%/*}
    is_uint "$_cf_run" && PROCS_RUNNING=$_cf_run
}

classify_pressure() {
    if [ "$MEMINFO_VALID" != 1 ]; then
        PRESSURE_SIGNALS=0
        PRESSURE_STATE=METRICS_INVALID
        SWAP_STATE=UNKNOWN
        CRIT_STREAK=0
        METRICS_ERROR_COUNT=$((METRICS_ERROR_COUNT + 1))
        return 0
    fi

    _cp_signals=0
    [ "$D_PSWPOUT" -gt 0 ] 2>/dev/null && _cp_signals=$((_cp_signals + 1))
    [ "$D_DIRECT_RECLAIM" -gt 0 ] 2>/dev/null && _cp_signals=$((_cp_signals + 2))
    [ "$D_PGMAJFAULT" -ge 4 ] 2>/dev/null && _cp_signals=$((_cp_signals + 1))
    psi_int "$PSI_MEM_SOME10"; _cp_psi_some=$DEC_RESULT
    psi_int "$PSI_MEM_FULL10"; _cp_psi_full=$DEC_RESULT
    [ "$_cp_psi_some" -ge 1 ] 2>/dev/null && _cp_signals=$((_cp_signals + 1))
    [ "$_cp_psi_full" -ge 1 ] 2>/dev/null && _cp_signals=$((_cp_signals + 2))

    SWAP_STATE=NONE
    if [ "$SWAP_TOTAL_KB" -gt 0 ] 2>/dev/null; then
        SWAP_STATE=OK
        if [ "$SWAP_FREE_PCT" -le "$SWAP_STARVED_FREE_PERCENT" ] 2>/dev/null; then
            SWAP_STATE=STARVED; _cp_signals=$((_cp_signals + 1))
        elif [ "$SWAP_FREE_PCT" -le "$SWAP_LOW_FREE_PERCENT" ] 2>/dev/null; then
            SWAP_STATE=LOW; _cp_signals=$((_cp_signals + 1))
        fi
    fi

    PRESSURE_SIGNALS="$_cp_signals"
    PRESSURE_STATE=NORMAL
    if [ "$AVAIL_PCT" -le "$EMERGENCY_AVAILABLE_PERCENT" ] 2>/dev/null &&
       [ "$_cp_signals" -ge 2 ] 2>/dev/null; then
        CRIT_STREAK=$((CRIT_STREAK + 1))
        if [ "$CRIT_STREAK" -ge "$PRESSURE_SUSTAIN_SAMPLES" ] 2>/dev/null; then
            PRESSURE_STATE=EMERGENCY
        else
            PRESSURE_STATE=CRITICAL_PENDING
        fi
    elif [ "$AVAIL_PCT" -le "$CRITICAL_AVAILABLE_PERCENT" ] 2>/dev/null &&
         [ "$_cp_signals" -ge 1 ] 2>/dev/null; then
        CRIT_STREAK=$((CRIT_STREAK + 1))
        if [ "$CRIT_STREAK" -ge "$PRESSURE_SUSTAIN_SAMPLES" ] 2>/dev/null; then
            PRESSURE_STATE=CRITICAL
        else
            PRESSURE_STATE=CRITICAL_PENDING
        fi
    else
        CRIT_STREAK=0
        if [ "$AVAIL_PCT" -le "$WARN_AVAILABLE_PERCENT" ] 2>/dev/null; then
            if [ "$_cp_signals" -ge 1 ] 2>/dev/null; then PRESSURE_STATE=PRESSURED
            else PRESSURE_STATE=LOW_HEADROOM
            fi
        elif [ "$SWAP_STATE" = STARVED ] &&
             { [ "$D_PSWPOUT" -gt 0 ] 2>/dev/null ||
               [ "$D_DIRECT_RECLAIM" -gt 0 ] 2>/dev/null ||
               [ "$_cp_psi_some" -ge 1 ] 2>/dev/null; }; then
            PRESSURE_STATE=PRESSURED_SWAP
        elif [ "$SWAP_STATE" = STARVED ]; then
            PRESSURE_STATE=SWAP_STARVED
        elif [ "$SWAP_STATE" = LOW ]; then
            PRESSURE_STATE=SWAP_LOW
        fi
    fi
}


heavy_presence() {
    HEAVY_RUNNING=""
    for _hp_pkg in $HEAVY_PACKAGES; do
        if pidof "$_hp_pkg" >/dev/null 2>&1; then
            HEAVY_RUNNING="${HEAVY_RUNNING}${HEAVY_RUNNING:+ }$_hp_pkg"
        elif [ -n "$BB" ] && "$BB" pidof "$_hp_pkg" >/dev/null 2>&1; then
            HEAVY_RUNNING="${HEAVY_RUNNING}${HEAVY_RUNNING:+ }$_hp_pkg"
        fi
    done
}

parse_focus_file() {
    _pf_file="$1"
    FOCUS_PKG=""
    [ -r "$_pf_file" ] || return 1

    # We only need to recognise configured watched packages. Matching those
    # directly is both cheaper and more robust than generic ActivityRecord parsing.
    while IFS= read -r _pf_line; do
        case "$_pf_line" in
            *mCurrentFocus*|*mFocusedApp*|*mResumedActivity*|*ResumedActivity*) ;;
            *) continue ;;
        esac
        for _pf_pkg in $HEAVY_PACKAGES; do
            case "$_pf_line" in
                *"$_pf_pkg/"*)
                    FOCUS_PKG="$_pf_pkg"
                    return 0
                    ;;
            esac
        done
    done < "$_pf_file"
    return 1
}


foreground_probe() {
    uptime_now
    _fp_now=$UPTIME_S
    if [ $((_fp_now - LAST_FG_PROBE_S)) -lt "$FOREGROUND_CACHE_SEC" ] 2>/dev/null; then
        return 0
    fi
    LAST_FG_PROBE_S=$_fp_now

    heavy_presence
    if [ -z "$HEAVY_RUNNING" ]; then
        FG_HEAVY=""
        return 0
    fi

    FOCUS_PKG=""
    rm -f "$WINDOW_TMP" "$ACTIVITY_TMP" 2>/dev/null || true
    if run_bounded_to_file 3 "$WINDOW_TMP" /system/bin/dumpsys window windows; then
        parse_focus_file "$WINDOW_TMP" || true
    fi
    if [ -z "$FOCUS_PKG" ]; then
        if run_bounded_to_file 3 "$ACTIVITY_TMP" /system/bin/dumpsys activity activities; then
            parse_focus_file "$ACTIVITY_TMP" || true
        fi
    fi
    rm -f "$WINDOW_TMP" "$ACTIVITY_TMP" 2>/dev/null || true

    FG_HEAVY=""
    for _fp_pkg in $HEAVY_PACKAGES; do
        [ "$FOCUS_PKG" = "$_fp_pkg" ] && { FG_HEAVY="$_fp_pkg"; break; }
    done
}

batch_begin() { LOG_BATCH=""; BATCH_DROPPED=0; }

batch_add() {
    _ba_line="$*"
    [ "$BATCH_DROPPED" -eq 0 ] 2>/dev/null || return 0

    _ba_new_len=$((${#LOG_BATCH} + ${#_ba_line} + 1))
    if [ "$_ba_new_len" -gt "$LOG_BATCH_MAX_CHARS" ] 2>/dev/null; then
        BATCH_DROPPED=1
        return 0
    fi

    if [ -n "$LOG_BATCH" ]; then
        LOG_BATCH="${LOG_BATCH}
${_ba_line}"
    else
        LOG_BATCH="$_ba_line"
    fi
}


rotate_log_if_needed() {
    LOG_FLUSH_COUNT=$((LOG_FLUSH_COUNT + 1))
    if [ "$LOG_FLUSH_COUNT" -ne 1 ] &&
       [ $((LOG_FLUSH_COUNT % LOG_SIZE_CHECK_EVERY)) -ne 0 ]; then
        return 0
    fi
    [ -f "$LOG" ] || return 0
    _rl_bytes=$(wc -c < "$LOG" 2>/dev/null)
    is_uint "$_rl_bytes" || return 0
    _rl_max=$((LOG_MAX_KB * 1024))
    [ "$_rl_bytes" -gt "$_rl_max" ] || return 0
    rm -f "$LOG1" 2>/dev/null || true
    mv -f "$LOG" "$LOG1" 2>/dev/null || true
}

batch_flush() {
    [ -n "$LOG_BATCH" ] || return 0
    [ "$BATCH_DROPPED" -eq 0 ] 2>/dev/null ||
        LOG_BATCH="${LOG_BATCH}
A4RG_EVENT event=batch_truncated max_chars=$LOG_BATCH_MAX_CHARS"
    rotate_log_if_needed

    _bf_wall=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
    [ -n "$_bf_wall" ] || _bf_wall=unknown
    uptime_now
    {
        printf '%s wall="%s" mono_s=%s %s\n' "A4RG_BATCH" "$_bf_wall" "$UPTIME_S" "begin"
        printf '%s\n' "$LOG_BATCH"
        printf '%s wall="%s" mono_s=%s %s\n' "A4RG_BATCH" "$_bf_wall" "$UPTIME_S" "end"
    } >> "$LOG" 2>/dev/null || true
    LOG_BATCH=""
    BATCH_DROPPED=0
}


cpu_freq_detail() {
    CPU_FREQ_DETAIL=""

    if [ "$CPUFREQ_CAP" = unknown ]; then
        _cf_probe=/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq
        if [ -r "$_cf_probe" ] && IFS= read -r _cf_probe_v < "$_cf_probe" 2>/dev/null; then
            CPUFREQ_CAP=available
        else
            CPUFREQ_CAP=unavailable
        fi
    fi

    [ "$CPUFREQ_CAP" = available ] || { CPU_FREQ_DETAIL=unavailable; return 0; }

    for _cf_cpu in /sys/devices/system/cpu/cpu[0-9]*; do
        [ -d "$_cf_cpu" ] || continue
        _cf_cur=NA; _cf_max=NA; _cf_gov=NA
        [ -r "$_cf_cpu/cpufreq/scaling_cur_freq" ] &&
            IFS= read -r _cf_cur < "$_cf_cpu/cpufreq/scaling_cur_freq" 2>/dev/null
        [ -r "$_cf_cpu/cpufreq/scaling_max_freq" ] &&
            IFS= read -r _cf_max < "$_cf_cpu/cpufreq/scaling_max_freq" 2>/dev/null
        [ -r "$_cf_cpu/cpufreq/scaling_governor" ] &&
            IFS= read -r _cf_gov < "$_cf_cpu/cpufreq/scaling_governor" 2>/dev/null
        _cf_name=${_cf_cpu##*/}
        CPU_FREQ_DETAIL="${CPU_FREQ_DETAIL}${CPU_FREQ_DETAIL:+,}${_cf_name}:${_cf_cur}/${_cf_max}:${_cf_gov}"
    done
    [ -n "$CPU_FREQ_DETAIL" ] || CPU_FREQ_DETAIL=unavailable
}


zram_detail() {
    ZRAM_DETAIL=""
    _zd_header=1
    while read -r _zd_dev _zd_type _zd_size _zd_used _zd_prio _zd_rest; do
        if [ "$_zd_header" -eq 1 ]; then _zd_header=0; continue; fi
        case "$_zd_dev" in
            *zram*)
                ZRAM_DETAIL="${ZRAM_DETAIL}${ZRAM_DETAIL:+;}${_zd_dev}:size_kb=${_zd_size:-NA}:used_kb=${_zd_used:-NA}:prio=${_zd_prio:-NA}"
                ;;
        esac
    done < /proc/swaps 2>/dev/null
    [ -n "$ZRAM_DETAIL" ] || ZRAM_DETAIL=none
}


proc_status_detail() {
    _psd_pid="$1"; _psd_name="$2"; _psd_role="$3"
    _psd_rss=NA; _psd_anon=NA; _psd_threads=NA
    if [ -r "/proc/$_psd_pid/status" ]; then
        while read -r _psd_k _psd_v _psd_rest; do
            case "$_psd_k" in
                VmRSS:) _psd_rss=$_psd_v ;;
                RssAnon:) _psd_anon=$_psd_v ;;
                Threads:) _psd_threads=$_psd_v ;;
            esac
        done < "/proc/$_psd_pid/status"
    fi
    _psd_oom=NA; [ -r "/proc/$_psd_pid/oom_score_adj" ] &&
        IFS= read -r _psd_oom < "/proc/$_psd_pid/oom_score_adj"
    _psd_cpuset=NA; [ -r "/proc/$_psd_pid/cpuset" ] &&
        IFS= read -r _psd_cpuset < "/proc/$_psd_pid/cpuset"
    batch_add "A4RG_PROC role=$_psd_role name=$_psd_name pid=$_psd_pid rss_kb=$_psd_rss anon_kb=$_psd_anon threads=$_psd_threads oom_adj=$_psd_oom cpuset=$_psd_cpuset"
}

detailed_telemetry() {
    _dt_reason="$1"
    DETAIL_COUNT=$((DETAIL_COUNT + 1))
    vm_drift_watch
    [ -n "$VM_DRIFT_EVENT" ] && batch_add "A4RG_EVENT event=EXTERNAL_WRITER_SUSPECTED $VM_DRIFT_EVENT action=suspend_future_vm_mutation"
    psi_read cpu some; _dt_psi_cpu=$PSI_RESULT
    psi_read io some; _dt_psi_io=$PSI_RESULT
    cpu_freq_detail
    zram_detail

    batch_add "A4RG_DETAIL reason=$_dt_reason fg=${FG_HEAVY:-none} pressure=$PRESSURE_STATE avail_kb=$MEM_AVAIL_KB avail_pct=$AVAIL_PCT cma_total_kb=$CMA_TOTAL_KB cma_free_kb=$CMA_FREE_KB swap_used_kb=$SWAP_USED_KB swap_free_pct=$SWAP_FREE_PCT cpu_busy_pct=$CPU_BUSY_PCT iowait_pct=$CPU_IOWAIT_PCT psi_mem_some10=$PSI_MEM_SOME10 psi_mem_full10=$PSI_MEM_FULL10 psi_cpu_some10=$_dt_psi_cpu psi_io_some10=$_dt_psi_io"
    batch_add "A4RG_CPU_DETAIL reason=$_dt_reason freq=$CPU_FREQ_DETAIL"
    batch_add "A4RG_ZRAM_DETAIL reason=$_dt_reason stats=$ZRAM_DETAIL"

    # Exactly one ps snapshot for this detailed cycle.
    rm -f "$PS_TMP" 2>/dev/null || true
    if run_bounded_to_file 3 "$PS_TMP" /system/bin/ps -A; then
        _dt_header=1
        while IFS= read -r _dt_line; do
            [ "$_dt_header" -eq 1 ] && { _dt_header=0; continue; }
            set -- $_dt_line
            [ "$#" -ge 2 ] || continue
            _dt_pid=$2
            is_uint "$_dt_pid" || continue
            _dt_name=""
            for _dt_field in "$@"; do _dt_name=$_dt_field; done
            case "$_dt_name" in
                com.stremio.one|com.stremio.one:*|org.xbmc.kodi|org.xbmc.kodi:*|\
                *mediacodec*|*media.codec*|*MtkRm*|*mtkrm*|*SurfaceFlinger*|*surfaceflinger*)
                    proc_status_detail "$_dt_pid" "$_dt_name" detail
                    ;;
            esac
        done < "$PS_TMP"
    fi
    rm -f "$PS_TMP" 2>/dev/null || true
}

write_health_atomic() {
    _wh_tmp="$HEALTH.tmp.$$"
    _wh_pid=$$
    _wh_rss=NA; _wh_threads=NA
    if [ -r "/proc/$$/status" ]; then
        while read -r _wh_k _wh_v _wh_rest; do
            case "$_wh_k" in
                VmRSS:) _wh_rss=$_wh_v ;;
                Threads:) _wh_threads=$_wh_v ;;
            esac
        done < "/proc/$$/status"
    fi

    _wh_avg=$LAST_AVG_CS
    if [ "$AVG_WINDOW_N" -gt 0 ] 2>/dev/null; then
        _wh_avg=$((AVG_WINDOW_SUM_CS / AVG_WINDOW_N))
    fi
    uptime_now

    {
        echo "version=$VERSION"
        echo "pid=$_wh_pid"
        echo "mono_s=$UPTIME_S"
        echo "loop_count=$LOOP_COUNT"
        echo "detail_count=$DETAIL_COUNT"
        echo "log_flush_count=$LOG_FLUSH_COUNT"
        echo "missed_cycles=$MISSED_CYCLES"
        echo "metrics_error_count=$METRICS_ERROR_COUNT"
        echo "last_sample_cs=$LAST_SAMPLE_CS"
        echo "avg_sample_cs=$_wh_avg"
        echo "max_sample_cs=$MAX_SAMPLE_CS"
        echo "daemon_rss_kb=$_wh_rss"
        echo "daemon_threads=$_wh_threads"
        echo "effective_nice=$DAEMON_NICE"
        echo "io_priority=$DAEMON_IOPRIO"
        echo "foreground=${FG_HEAVY:-none}"
        echo "pressure=$PRESSURE_STATE"
        echo "meminfo_valid=$MEMINFO_VALID"
        echo "current_interval_sec=$CURRENT_INTERVAL"
    } > "$_wh_tmp" 2>/dev/null || return 1
    chmod 600 "$_wh_tmp" 2>/dev/null || true
    mv -f "$_wh_tmp" "$HEALTH" 2>/dev/null || return 1
}


choose_interval() {
    case "$PRESSURE_STATE" in
        CRITICAL*|EMERGENCY|PRESSURED|PRESSURED_SWAP) CURRENT_INTERVAL=$PRESSURE_SEC ;;
        *) if [ -n "$FG_HEAVY" ]; then CURRENT_INTERVAL=$HEAVY_SEC
           else CURRENT_INTERVAL=$IDLE_SEC
           fi ;;
    esac
}

update_sample_health() {
    _ush_start_cs="$1"
    uptime_now
    safe_delta "$UPTIME_CS" "$_ush_start_cs"; LAST_SAMPLE_CS=$DELTA_RESULT
    is_uint "$LAST_SAMPLE_CS" || LAST_SAMPLE_CS=0
    # Bound arithmetic state even if storage/service calls stall pathologically.
    [ "$LAST_SAMPLE_CS" -le 60000 ] 2>/dev/null || LAST_SAMPLE_CS=60000

    LOOP_COUNT=$((LOOP_COUNT + 1))
    AVG_WINDOW_SUM_CS=$((AVG_WINDOW_SUM_CS + LAST_SAMPLE_CS))
    AVG_WINDOW_N=$((AVG_WINDOW_N + 1))
    if [ "$AVG_WINDOW_N" -ge 256 ]; then
        LAST_AVG_CS=$((AVG_WINDOW_SUM_CS / AVG_WINDOW_N))
        AVG_WINDOW_SUM_CS=0; AVG_WINDOW_N=0
    fi
    [ "$LAST_SAMPLE_CS" -gt "$MAX_SAMPLE_CS" ] && MAX_SAMPLE_CS=$LAST_SAMPLE_CS
    _ush_budget=$((CURRENT_INTERVAL * 100))
    [ "$LAST_SAMPLE_CS" -gt "$_ush_budget" ] && MISSED_CYCLES=$((MISSED_CYCLES + 1))
}

interruptible_sleep() {
    _is_sec="$1"
    sleep "$_is_sec" &
    SLEEP_PID=$!
    wait "$SLEEP_PID" 2>/dev/null || true
    SLEEP_PID=""
}

cleanup() {
    trap - HUP INT TERM
    if [ -n "$SLEEP_PID" ]; then
        kill "$SLEEP_PID" 2>/dev/null || true
        wait "$SLEEP_PID" 2>/dev/null || true
        SLEEP_PID=""
    fi
    rm -f "$WINDOW_TMP" "$ACTIVITY_TMP" "$PS_TMP" 2>/dev/null || true
    batch_begin
    batch_add "A4RG_EVENT event=daemon_exit"
    batch_flush
    write_health_atomic >/dev/null 2>&1 || true
    release_lock
}

on_signal() {
    [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null || true
    cleanup
    exit 0
}

wait_boot_completed() {
    _wb_now=$(getprop sys.boot_completed 2>/dev/null)
    [ "$_wb_now" = 1 ] && return 0

    # Magisk documents resetprop -w for boot-property waiting. Bound it so a
    # vendor property anomaly can never leave this helper resident forever.
    if command -v resetprop >/dev/null 2>&1 && [ -n "$BB" ]; then
        "$BB" timeout 180 resetprop -w sys.boot_completed 0 >/dev/null 2>&1 || true
        _wb_now=$(getprop sys.boot_completed 2>/dev/null)
        [ "$_wb_now" = 1 ] && return 0
    fi

    _wb_i=0
    while [ "$_wb_i" -lt 60 ]; do
        [ "$(getprop sys.boot_completed 2>/dev/null)" = 1 ] && return 0
        sleep 5
        _wb_i=$((_wb_i + 1))
    done
    return 1
}

run_daemon() {
    ensure_dirs || return 1
    find_busybox || true
    identity_ok || {
        batch_begin
        batch_add "A4RG_EVENT event=daemon_refused reason=identity_mismatch"
        batch_flush
        return 2
    }
    load_config_once

    acquire_lock
    _rd_lock=$?
    [ "$_rd_lock" -eq 2 ] && return 0
    [ "$_rd_lock" -eq 0 ] || return 1

    trap 'on_signal' HUP INT TERM
    apply_low_priority

    uptime_now
    LAST_DETAIL_S=$UPTIME_S
    LAST_PLAYBACK_HEARTBEAT_S=$UPTIME_S
    LAST_IDLE_HEARTBEAT_S=$UPTIME_S
    LAST_FG_PROBE_S=$((UPTIME_S - FOREGROUND_CACHE_SEC))
    CURRENT_INTERVAL=$IDLE_SEC

    batch_begin
    batch_add "A4RG_EVENT event=daemon_start version=$VERSION nice=$DAEMON_NICE ioprio=$DAEMON_IOPRIO idle_sec=$IDLE_SEC heavy_sec=$HEAVY_SEC pressure_sec=$PRESSURE_SEC"
    batch_flush

    while :; do
        uptime_now
        _rd_sample_start_cs=$UPTIME_CS
        _rd_now=$UPTIME_S

        foreground_probe
        collect_fast_metrics
        classify_pressure
        choose_interval

        _rd_fg_changed=0
        _rd_pressure_changed=0
        _rd_need_health=0
        [ "$FG_HEAVY" != "$LAST_FG_HEAVY" ] && _rd_fg_changed=1

        if [ "$FIRST_SAMPLE" -eq 1 ]; then
            LAST_PRESSURE_STATE="$PRESSURE_STATE"
            _rd_need_health=1
        elif [ "$PRESSURE_STATE" != "$LAST_PRESSURE_STATE" ]; then
            _rd_pressure_changed=1
        fi

        _rd_need_log=0
        _rd_need_detail=0
        _rd_reason=""

        if [ "$_rd_fg_changed" -eq 1 ]; then
            _rd_need_log=1
            if [ -n "$FG_HEAVY" ]; then
                _rd_need_detail=1
                _rd_reason=heavy_enter
            fi
        fi

        if [ "$_rd_pressure_changed" -eq 1 ]; then
            _rd_need_log=1
            # An invalid metrics sample is logged but deliberately does not
            # trigger expensive process telemetry.
            if [ "$PRESSURE_STATE" != METRICS_INVALID ]; then
                _rd_need_detail=1
                _rd_reason="${_rd_reason}${_rd_reason:+,}pressure_transition"
            fi
        fi

        case "$PRESSURE_STATE" in
            NORMAL|LOW_HEADROOM|SWAP_LOW|SWAP_STARVED) ;;
            *) _rd_need_log=1 ;;
        esac

        if [ -n "$FG_HEAVY" ] &&
           [ $((_rd_now - LAST_PLAYBACK_HEARTBEAT_S)) -ge "$PLAYBACK_HEARTBEAT_SEC" ] 2>/dev/null; then
            _rd_need_log=1
            LAST_PLAYBACK_HEARTBEAT_S=$_rd_now
        elif [ -z "$FG_HEAVY" ] &&
             [ $((_rd_now - LAST_IDLE_HEARTBEAT_S)) -ge "$IDLE_HEARTBEAT_SEC" ] 2>/dev/null; then
            _rd_need_log=1
            LAST_IDLE_HEARTBEAT_S=$_rd_now
        fi

        if [ -n "$FG_HEAVY" ] &&
           [ $((_rd_now - LAST_DETAIL_S)) -ge "$DETAIL_PLAYBACK_SEC" ] 2>/dev/null; then
            _rd_need_detail=1
            _rd_reason="${_rd_reason}${_rd_reason:+,}playback_5m"
        fi

        if [ "$_rd_need_log" -eq 1 ] || [ "$_rd_need_detail" -eq 1 ]; then
            batch_begin
            if [ "$_rd_fg_changed" -eq 1 ]; then
                batch_add "A4RG_EVENT event=foreground_change from=${LAST_FG_HEAVY:-none} to=${FG_HEAVY:-none}"
            fi
            if [ "$_rd_pressure_changed" -eq 1 ]; then
                batch_add "A4RG_EVENT event=pressure_change from=$LAST_PRESSURE_STATE to=$PRESSURE_STATE"
            fi
            batch_add "A4RG_FAST fg=${FG_HEAVY:-none} pressure=$PRESSURE_STATE signals=$PRESSURE_SIGNALS meminfo_valid=$MEMINFO_VALID avail_kb=$MEM_AVAIL_KB avail_pct=$AVAIL_PCT swap_state=$SWAP_STATE swap_used_kb=$SWAP_USED_KB swap_free_pct=$SWAP_FREE_PCT d_pswpout=$D_PSWPOUT d_pgmajfault=$D_PGMAJFAULT d_direct=$D_DIRECT_RECLAIM cpu_busy_pct=$CPU_BUSY_PCT iowait_pct=$CPU_IOWAIT_PCT psi_mem_some10=$PSI_MEM_SOME10 psi_mem_full10=$PSI_MEM_FULL10"
            if [ "$_rd_need_detail" -eq 1 ]; then
                [ -n "$_rd_reason" ] || _rd_reason=scheduled
                detailed_telemetry "$_rd_reason"
                LAST_DETAIL_S=$_rd_now
            fi
            batch_flush
        fi

        LAST_FG_HEAVY=$FG_HEAVY
        LAST_PRESSURE_STATE=$PRESSURE_STATE
        update_sample_health "$_rd_sample_start_cs"
        if [ "$_rd_need_log" -eq 1 ] || [ "$_rd_need_detail" -eq 1 ] || [ "$_rd_need_health" -eq 1 ]; then
            write_health_atomic >/dev/null 2>&1 || true
        fi
        FIRST_SAMPLE=0

        interruptible_sleep "$CURRENT_INTERVAL"
    done
}


write_entry_status() {
    _wes_stage="$1"; _wes_rc="${2:-0}"
    _wes_tmp="$ENTRY_STATUS.tmp.$$"
    uptime_now
    {
        echo "version=$VERSION"
        echo "stage=$_wes_stage"
        echo "rc=$_wes_rc"
        echo "mono_s=$UPTIME_S"
    } > "$_wes_tmp" 2>/dev/null || return 1
    chmod 600 "$_wes_tmp" 2>/dev/null || true
    mv -f "$_wes_tmp" "$ENTRY_STATUS" 2>/dev/null || return 1
}

service_entry() {
    ensure_dirs || return 1
    # Magisk on the A4 runs each module's service.sh twice per boot (~80 ms apart). Two concurrent boot-action
    # runs race on the ZRAM transaction file, so only the first service-entry of this boot may continue.
    _se_bid=""; read -r _se_bid < /proc/sys/kernel/random/boot_id 2>/dev/null || true
    if [ -n "$_se_bid" ]; then
        mkdir "$BASE/service-entry.$_se_bid.lock" 2>/dev/null || return 0
        for _se_old in "$BASE"/service-entry.*.lock; do
            [ "$_se_old" = "$BASE/service-entry.$_se_bid.lock" ] || rmdir "$_se_old" 2>/dev/null || true
        done
    fi
    find_busybox || true
    apply_low_priority

    if ! identity_ok; then
        write_entry_status identity_mismatch 2 >/dev/null 2>&1 || true
        batch_begin
        batch_add "A4RG_EVENT event=service_skip reason=identity_mismatch"
        batch_flush
        return 0
    fi

    _se_boot_ready=1
    if ! wait_boot_completed; then
        # Monitoring is read-only and still useful after a vendor boot-property anomaly.
        # Mutation-capable opt-in boot actions are skipped when boot completion is unproven.
        _se_boot_ready=0
        write_entry_status boot_complete_timeout_monitor_only 3 >/dev/null 2>&1 || true
        batch_begin
        batch_add "A4RG_EVENT event=boot_complete_timeout action=monitor_only"
        batch_flush
    fi

    _se_cli="$BASE/a4-ram-guard.sh"
    _se_boot_rc=126
    if [ "$_se_boot_ready" -eq 1 ]; then
        if [ -x "$_se_cli" ]; then
            # Explicit boot actions are bounded. Failure never suppresses monitoring.
            _se_boot_rc=0
            run_bounded 180 "$_se_cli" boot-actions > "$BASE/boot-actions.log" 2>&1 || _se_boot_rc=$?
        else
            _se_boot_rc=127
        fi
        write_entry_status boot_actions_done "$_se_boot_rc" >/dev/null 2>&1 || true
    else
        write_entry_status boot_actions_skipped_unproven_boot "$_se_boot_rc" >/dev/null 2>&1 || true
    fi

    exec /system/bin/sh "$0" run
}


main() {
    validate_base_path || exit 2
    case "${1:-run}" in
        run) run_daemon ;;
        service-entry) service_entry ;;
        *) echo "Usage: $0 [run|service-entry]" >&2; exit 2 ;;
    esac
}

[ "${A4RG_LIBRARY_ONLY:-0}" = 1 ] || main "$@"

#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CLI="$ROOT/a4-ram-guard.sh"
DAEMON="$ROOT/a4rg-daemon.sh"
VERSION="$(sed -n 's/^version=//p' "$ROOT/module.prop" | head -n1)"
VERSION_CODE="$(sed -n 's/^versionCode=//p' "$ROOT/module.prop" | head -n1)"
BB="$(command -v busybox || true)"
[[ -n "$BB" ]] || { echo 'SKIP: busybox unavailable'; exit 77; }

fail(){ echo "FAIL: $*" >&2; exit 1; }
pass(){ echo "PASS: $*"; }
TMP="$(mktemp -d /tmp/a4rg-v170-test.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

# Android/Magisk shell payload must parse under BusyBox ash.
for f in "$ROOT"/*.sh; do "$BB" sh -n "$f" || fail "BusyBox shell syntax: $f"; done
pass 'BusyBox shell syntax'

# Proven media policy must remain byte-identical.
POLICY_SHA="$(sha256sum "$ROOT/sepolicy.rule" | awk '{print $1}')"
[[ "$POLICY_SHA" == bfc3af208343913b1bf1341bdfa3ae42427d3a84e5787f151f951709492434bb ]] || fail "policy hash changed: $POLICY_SHA"
pass 'known-good media policy hash'

# Release/config defaults.
[[ -n "$VERSION" && "$VERSION_CODE" =~ ^[0-9]+$ ]] || fail 'module version metadata'
grep -q '^CONFIG_VERSION=170$' "$ROOT/config.conf" || fail 'config schema'
grep -q '^ZRAM_RESIZE_AT_BOOT_MB=384$' "$ROOT/config.conf" || fail '384 MiB profile default'
grep -q '^AUTO_TUNE_ZRAM=0$' "$ROOT/config.conf" || fail 'VM tuning must default off'
grep -q '^ZRAM_SWAPOFF_TIMEOUT_SEC=45$' "$ROOT/config.conf" || fail 'swapoff timeout default'
grep -q '^ZRAM_BOOT_MAX_USED_KB=32768$' "$ROOT/config.conf" || fail 'boot use cap default'
pass 'release/config defaults'

# Large proc counters must not rely on signed awk arithmetic.
OUT="$($BB sh -c '
  A4RG_LIBRARY_ONLY=1 A4RG_SKIP_IDENTITY=1 . "$1"
  dec_add 42949672960 17; echo add=$DEC_RESULT
  dec_sub 42949672977 17; echo sub=$DEC_RESULT
  dec_cmp 9223372036854775808 9223372036854775807; echo cmp=$CMP_RESULT
  safe_delta 42949673000 42949672990; echo delta=$DELTA_RESULT
' sh "$DAEMON")" || fail 'decimal helper execution'
grep -q '^add=42949672977$' <<<"$OUT" || fail 'decimal add'
grep -q '^sub=42949672960$' <<<"$OUT" || fail 'decimal sub'
grep -q '^cmp=1$' <<<"$OUT" || fail 'decimal compare'
grep -q '^delta=10$' <<<"$OUT" || fail 'decimal delta'
pass 'long counter arithmetic'

# Daemon config parser remains bounded and falls back to v1.7 thresholds.
DBASE="$TMP/daemon"; mkdir -p "$DBASE"
cat > "$DBASE/config.conf" <<'CFG'
HEAVY_PACKAGES="com.stremio.one org.xbmc.kodi invalid/package"
IDLE_SEC=15
HEAVY_SEC=60
PRESSURE_SEC=30
WARN_AVAILABLE_PERCENT=5
CRITICAL_AVAILABLE_PERCENT=10
EMERGENCY_AVAILABLE_PERCENT=20
LOG_MAX_KB=999999
CFG
OUT="$($BB sh -c '
  A4RG_LIBRARY_ONLY=1 A4RG_SKIP_IDENTITY=1 A4RG_BASE="$2" . "$1"
  load_config_once
  echo cadence=$IDLE_SEC,$HEAVY_SEC,$PRESSURE_SEC
  echo pressure=$WARN_AVAILABLE_PERCENT,$CRITICAL_AVAILABLE_PERCENT,$EMERGENCY_AVAILABLE_PERCENT
  echo log=$LOG_MAX_KB
  echo pkgs=$HEAVY_PACKAGES
' sh "$DAEMON" "$DBASE")" || fail 'daemon config parser'
grep -q '^cadence=30,10,5$' <<<"$OUT" || fail 'cadence fallback'
grep -q '^pressure=15,8,5$' <<<"$OUT" || fail 'pressure fallback'
grep -q '^log=2048$' <<<"$OUT" || fail 'log fallback'
[[ " $OUT " != *' invalid/package '* ]] || fail 'invalid package survived'
pass 'bounded daemon config parser'

# Schema-161 migration remains readable for recovery/manual runtime use.
CBASE="$TMP/config161"; mkdir -p "$CBASE"
cat > "$CBASE/config.conf" <<'CFG'
CONFIG_VERSION=161
AUTO_TUNE_ZRAM=0
ZRAM_RESIZE_AT_BOOT_MB=512
ZRAM_SWAPOFF_TIMEOUT_SEC=60
FUTURE_SAFE_KEY="keep"
CFG
$BB sh -c 'A4RG_LIBRARY_ONLY=1 A4RG_SKIP_IDENTITY=1 A4RG_BASE="$2" . "$1"; migrate_config >/dev/null' sh "$CLI" "$CBASE" || fail 'schema161 migration'
grep -q '^CONFIG_VERSION=170$' "$CBASE/config.conf" || fail 'schema migration target'
grep -q '^ZRAM_RESIZE_AT_BOOT_MB=512$' "$CBASE/config.conf" || fail 'explicit old target lost'
grep -q '^ZRAM_SWAPOFF_TIMEOUT_SEC=60$' "$CBASE/config.conf" || fail 'timeout lost'
grep -q '^FUTURE_SAFE_KEY="keep"$' "$CBASE/config.conf" || fail 'unknown key lost'
[[ -f "$CBASE/config.conf.pre-v1.7.0.bak" ]] || fail 'migration backup missing'
pass 'schema-161 migration compatibility'

# Ownership scanner must catch direct, delegated and general Magisk boot writers.
MROOT="$TMP/modules"; SROOT="$TMP/service.d"; PROOT="$TMP/post-fs-data.d"
mkdir -p "$MROOT/direct" "$MROOT/delegated" "$MROOT/disabled" "$MROOT/a4_media_rm_compat" "$SROOT" "$PROOT"
printf '%s\n' '#!/system/bin/sh' 'echo 100 > /proc/sys/vm/swappiness' > "$MROOT/direct/service.sh"
printf '%s\n' '#!/system/bin/sh' '. "$MODDIR/tune.sh"' > "$MROOT/delegated/service.sh"
printf '%s\n' '#!/system/bin/sh' 'swapoff /dev/block/zram0' > "$MROOT/delegated/tune.sh"
printf '%s\n' '#!/system/bin/sh' 'echo 0 > /proc/sys/vm/page-cluster' > "$MROOT/disabled/service.sh"
touch "$MROOT/disabled/disable"
printf '%s\n' '#!/system/bin/sh' 'sysctl vm.swappiness=80' > "$SROOT/memory.sh"
chmod +x "$SROOT/memory.sh"
printf '%s\n' '#!/system/bin/sh' 'zramctl' > "$PROOT/read-only.sh"
chmod +x "$PROOT/read-only.sh"
OUT="$($BB sh -c '
  A4RG_LIBRARY_ONLY=1 A4RG_SKIP_IDENTITY=1 A4RG_MODULES_ROOT="$2" A4RG_SERVICE_D_ROOT="$3" A4RG_POST_FS_DATA_D_ROOT="$4" . "$1"
  memory_conflicts
  echo state=$MEM_OWNERSHIP_STATE confirmed=$MEM_CONFIRMED_COUNT possible=$MEM_POSSIBLE_COUNT
  printf "%b\n" "$MEM_CONFLICT_REPORT"
' sh "$CLI" "$MROOT" "$SROOT" "$PROOT")" || fail 'ownership scanner execution'
grep -q '^state=CONFIRMED_WRITER ' <<<"$OUT" || fail 'ownership state'
grep -q 'module=direct file=service.sh' <<<"$OUT" || fail 'direct writer missing'
grep -q 'module=delegated file=tune.sh' <<<"$OUT" || fail 'delegated writer missing'
grep -q 'module=service.d file=memory.sh' <<<"$OUT" || fail 'service.d writer missing'
! grep -q 'disabled/service.sh' <<<"$OUT" || fail 'disabled module falsely detected'
! grep -q 'read-only.sh' <<<"$OUT" || fail 'read-only zramctl falsely detected'
pass 'bounded ownership scanner'

# A4 swapoff quirk: timeout/non-zero is accepted only when actual swap state is inactive.
OUT="$($BB sh -c '
  A4RG_LIBRARY_ONLY=1 A4RG_SKIP_IDENTITY=1 . "$1"
  ZRAM_SWAPOFF_TIMEOUT_SEC=45
  count=0
  tool(){ return 124; }
  zram_swap_is_active(){ count=$((count+1)); [ "$count" -eq 1 ]; }
  if zram_swapoff_verified /dev/block/zram0; then echo result=verified_inactive; else echo result=fail; fi
' sh "$CLI")" || fail 'verified swapoff timeout path'
grep -q '^result=verified_inactive$' <<<"$OUT" || fail 'timeout state verification'
set +e
OUT="$($BB sh -c '
  A4RG_LIBRARY_ONLY=1 A4RG_SKIP_IDENTITY=1 . "$1"
  ZRAM_SWAPOFF_TIMEOUT_SEC=10
  sleep(){ :; }
  tool(){ return 124; }
  zram_swap_is_active(){ return 0; }
  zram_swapoff_verified /dev/block/zram0
' sh "$CLI" 2>&1)"
RC=$?
set -e
[[ $RC -ne 0 ]] || fail 'active swap accepted after timeout'
grep -q 'still active' <<<"$OUT" || fail 'active-swap failure diagnostic missing'
pass 'verified swapoff semantics'

# Boot resize can tolerate modest early-boot use while manual experiments stay strict.
ZSYS="$TMP/zsys"; ZDEV="$TMP/zram0"; mkdir -p "$ZSYS"; : > "$ZDEV"; : > "$ZSYS/reset"; : > "$ZSYS/disksize"; chmod 666 "$ZSYS/reset" "$ZSYS/disksize"
OUT="$($BB sh -c '
  A4RG_LIBRARY_ONLY=1 A4RG_SKIP_IDENTITY=1 . "$1"
  ZRAM_RESIZE_MAX_USED_KB=8192; ZRAM_BOOT_MAX_USED_KB=32768
  TDEV="$2"; TSYS="$3"
  zram_mutation_preflight_common(){ return 0; }
  discover_active_zram(){ ZR_NAME=zram0; ZR_DEV="$TDEV"; ZR_SYS="$TSYS"; ZR_USED_KB=20000; return 0; }
  if zram_resize_preflight 384 manual >/dev/null 2>&1; then echo manual=pass; else echo manual=blocked; fi
  if zram_resize_preflight 384 boot >/dev/null 2>&1; then echo boot=pass; else echo boot=blocked; fi
' sh "$CLI" "$ZDEV" "$ZSYS")" || fail 'boot/manual preflight test'
grep -q '^manual=blocked$' <<<"$OUT" || fail 'manual cap weakened'
grep -q '^boot=pass$' <<<"$OUT" || fail 'boot cap not applied'
pass 'separate manual/boot ZRAM use caps'

# Stale transaction recovery must defer the new resize until the next boot.
BBASE="$TMP/boot-tx"; mkdir -p "$BBASE"; : > "$BBASE/zram-transaction.state"
OUT="$($BB sh -c '
  A4RG_LIBRARY_ONLY=1 A4RG_SKIP_IDENTITY=1 A4RG_BASE="$2" . "$1"
  need_root(){ return 0; }; need_a4(){ return 0; }; migrate_config(){ return 0; }; read_config(){ AUTO_TUNE_ZRAM=0; ZRAM_RESIZE_AT_BOOT_MB=384; }
  zram_recover(){ echo RECOVERED; return 0; }
  zram_resize(){ echo RESIZE_CALLED; return 0; }
  boot_actions
' sh "$CLI" "$BBASE")" || fail 'boot stale transaction flow'
grep -q 'RECOVERED' <<<"$OUT" || fail 'boot recovery not attempted'
! grep -q 'RESIZE_CALLED' <<<"$OUT" || fail 'resize stacked after recovery'
grep -q 'deferred until next boot' <<<"$OUT" || fail 'defer diagnostic missing'
pass 'stale transaction recovery defers resize'

# Resident daemon remains read-only with respect to memory management.
! grep -Eq '(^|[^A-Za-z])(swapoff|swapon|mkswap|zramctl)([^A-Za-z]|$)' "$DAEMON" || fail 'daemon gained swap mutation'
! grep -Eq '>[[:space:]]*/proc/sys/vm/|>[[:space:]]*/sys/block/zram' "$DAEMON" || fail 'daemon gained VM/ZRAM writes'
! grep -q 'memory_conflicts' "$DAEMON" || fail 'daemon gained ownership tree scan'
! grep -q '/data/adb/modules' "$DAEMON" || fail 'daemon gained module-tree scan'
pass 'resident daemon remains lightweight/read-only'

# Known Android-9 portability/security regressions must stay absent.
! grep -E 'find .*\-printf' "$ROOT"/*.sh "$ROOT"/tools/*.sh >/dev/null || fail 'GNU find -printf dependency'
! grep -R -E '^[[:space:]]*(magiskpolicy([[:space:]]|$)|setenforce[[:space:]]+0([[:space:]]|$))' "$ROOT" --exclude-dir=.git >/dev/null || fail 'live SELinux mutation'
grep -q 'sync_config' "$ROOT/service.sh" || fail 'module config sync missing'
grep -q 'MOD_CONFIG="$MODDIR/config.conf"' "$ROOT/service.sh" || fail 'module config is not authoritative'
grep -q 'run_bounded 180 .*boot-actions' "$DAEMON" || fail 'boot-action budget is not 180s'
pass 'Android-9/security/config invariants'

# Simple daemon lifecycle test in sandbox mode.
RUNBASE="$(mktemp -d /tmp/a4rg-test-run.XXXXXX)"
trap 'rm -rf "$TMP" "$RUNBASE"' EXIT
A4RG_BASE="$RUNBASE" A4RG_SKIP_IDENTITY=1 "$BB" sh "$DAEMON" run >"$TMP/daemon.out" 2>&1 &
DPID=$!
READY=0
for _ in 1 2 3 4 5 6 7 8; do
  [[ -s "$RUNBASE/health.state" ]] && { READY=1; break; }
  sleep 0.25
done
[[ $READY -eq 1 ]] || { kill "$DPID" 2>/dev/null || true; fail 'daemon readiness'; }
grep -q "^version=$VERSION$" "$RUNBASE/health.state" || fail 'daemon health version'
kill -TERM "$DPID" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8; do kill -0 "$DPID" 2>/dev/null || break; sleep 0.25; done
kill -0 "$DPID" 2>/dev/null && { kill -KILL "$DPID" 2>/dev/null || true; fail 'daemon stop'; }
wait "$DPID" 2>/dev/null || true
pass 'daemon lifecycle'

echo 'ALL LOCAL TESTS PASSED'

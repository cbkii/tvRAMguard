#!/system/bin/sh
CLI=/data/adb/a4-ram-guard/a4-ram-guard.sh
CONF=/data/adb/modules/a4_media_rm_compat/config.conf
echo "A4 Media Reliability + RAM Guard v1.7.0"
echo "Config: $CONF"
echo
if [ -r "$CONF" ]; then
  grep -E '^(ZRAM_RESIZE_AT_BOOT_MB|AUTO_TUNE_ZRAM|WARN_AVAILABLE_PERCENT|CRITICAL_AVAILABLE_PERCENT|EMERGENCY_AVAILABLE_PERCENT|SWAP_LOW_FREE_PERCENT|SWAP_STARVED_FREE_PERCENT)=' "$CONF" 2>/dev/null || true
  echo
fi
if [ -r "$CLI" ]; then
  /system/bin/sh "$CLI" doctor
  echo
  /system/bin/sh "$CLI" zram-health
else
  echo "Runtime is not deployed yet; reboot once."
fi

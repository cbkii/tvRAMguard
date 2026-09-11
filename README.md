# A4 Media Reliability + RAM Guard

A small, device-specific Magisk module for the **Toshiba/Hisense A4 Android TV** (`xiaoyushan_emT`, Android 9 / API 28, MStar `m7322`).

It does two jobs:

- keeps the proven MStar/MTK media-resource SELinux compatibility fix used by Kodi and Stremio; and
- runs a lightweight RAM-pressure monitor, with a guarded **384 MiB ZRAM boot profile** for this A4.

Global SELinux stays **Enforcing**. The module does not use `setenforce 0`, live `magiskpolicy`, disk swap files, LMK hacks, automatic app killing, CMA tuning, or CPU/I/O scheduler tweaks.

## Requirements

This is **not a generic Android module**. Installation aborts unless the device matches the qualified A4 identity:

- Android API 28
- device `xiaoyushan`
- product `xiaoyushan_emT`
- hardware/board `m7322`
- `/dev/mma` labelled `mstar_mma_device`
- Magisk 26+

## Install

Download the latest release ZIP and install it in Magisk, then reboot.

After reboot, open the module's **Action** button in Magisk to see `doctor` and ZRAM health, or run:

```sh
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh doctor'
```

## Configuration

The persistent configuration is intentionally simple and lives with the module:

```text
/data/adb/modules/a4_media_rm_compat/config.conf
```

The main setting is:

```text
ZRAM_RESIZE_AT_BOOT_MB=384
```

- `384` = v1.7 A4 default.
- `0` = keep the vendor ZRAM size (~200 MiB on the qualified TV).
- `256..1024` = explicit boot target in MiB.

Edit the file as root and reboot. Example to return to vendor sizing:

```sh
su -c "sed -i 's/^ZRAM_RESIZE_AT_BOOT_MB=.*/ZRAM_RESIZE_AT_BOOT_MB=0/' /data/adb/modules/a4_media_rm_compat/config.conf"
reboot
```

The module copies this file into its private runtime area on boot, validates every supported value, and refuses unsafe ZRAM changes rather than forcing them.

## v1.7 defaults

The default profile is based on physical A4 qualification where the vendor ~200 MiB ZRAM reached roughly 88–100% usage during normal Kodi/Stremio use while the media decoder path itself remained healthy.

v1.7 therefore uses:

```text
ZRAM_RESIZE_AT_BOOT_MB=384
AUTO_TUNE_ZRAM=0
WARN_AVAILABLE_PERCENT=15
CRITICAL_AVAILABLE_PERCENT=8
EMERGENCY_AVAILABLE_PERCENT=5
SWAP_LOW_FREE_PERCENT=15
SWAP_STARVED_FREE_PERCENT=5
```

The RAM monitor remains read-only. **VM tuning is still off.**

## If the boot resize cannot be applied

The resize is transactional. The module records the original state before destructive steps, verifies the actual `/proc/swaps` state after `swapoff`, and rolls back when possible. A stale transaction is recovered before a new boot resize is attempted.

If the safe gates cannot be satisfied, the resize is skipped and the monitor continues. Check:

```sh
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh doctor'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh zram-health'
```

## Uninstall / rollback

Disable or remove the module in Magisk and reboot. The uninstall script preserves the module config and any unresolved ZRAM recovery journal under:

```text
/data/adb/a4-ram-guard-uninstall-recovery/
```

For development, architecture, safety rules, device evidence, advanced commands, configuration bounds, testing and release details, see [README_AVD.md](README_AVD.md).

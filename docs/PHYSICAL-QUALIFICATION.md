# Physical A4 release check

For releases that change root/boot/ZRAM behavior:

1. Install the exact built ZIP and reboot.
2. Confirm `getenforce` = `Enforcing`.
3. Run `a4-ram-guard.sh doctor` and require no `FAIL`.
4. Confirm expected ZRAM size in `zram-health` (384 MiB for the default profile).
5. Play known-good H.264/AVC in Kodi; start, seek, pause/resume and restart playback.
6. Repeat in Stremio ExoPlayer.
7. Confirm no recurrence of the historical `OMX_ErrorInsufficientResources` / MtkRm resource-allocation chain.
8. Confirm the daemon remains single-instance and TV responsiveness is normal.
9. If boot/ZRAM recovery fails, set `ZRAM_RESIZE_AT_BOOT_MB=0`, reboot, and retain the transaction/doctor evidence for diagnosis.

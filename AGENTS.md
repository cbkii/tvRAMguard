# AGENTS.md — A4 Media Reliability + RAM Guard

These instructions apply to all contributors and coding agents working in this repository.

## Repository purpose

This is a **device-specific Magisk/root module** for one constrained Android TV family. Compatibility and recoverability outrank generic optimisation.

Hard target contract:

- Android TV 9 / API 28
- `ro.product.device=xiaoyushan`
- `ro.product.name=xiaoyushan_emT`
- `ro.hardware=m7322`
- `ro.board.platform=m7322`
- `/dev/mma` SELinux label contains `mstar_mma_device`
- Magisk 26+
- low-memory MStar/MSD6886-class TV

Do not generalize behavior to other devices without an explicit new target profile and physical evidence.

## Non-negotiable safety invariants

1. Global SELinux stays **Enforcing**.
2. `sepolicy.rule` must not change as part of unrelated work. Its known-good SHA-256 is `bfc3af208343913b1bf1341bdfa3ae42427d3a84e5787f151f951709492434bb`.
3. Never reintroduce service-time `magiskpolicy --live` or `setenforce 0`.
4. The resident daemon remains monitor-only. No swap/ZRAM/VM mutation, module-tree scanning, app killing, networking or wakelock in the hot loop.
5. Persistent user configuration is `/data/adb/modules/a4_media_rm_compat/config.conf` and must remain simple and backwards-understandable.
6. A configured mutation must fail closed if ownership, identity, memory headroom, device topology or transaction state is uncertain.
7. Never delete an unresolved ZRAM transaction journal merely to make `doctor` pass.
8. Never `rm -rf` a live Magisk module directory while Android is running.
9. Do not add disk swap, LMK/minfree, OOM shielding, CMA mutation, scheduler tuning, `drop_caches`, external ZRAM modules or automatic playback-app killing without explicit user scope and new physical A4 evidence.
10. Treat shell portability as Android 9/Toybox/Magisk BusyBox compatibility, not GNU/Linux compatibility.

## ZRAM rules

- `ZRAM_RESIZE_AT_BOOT_MB=384` is the v1.7 A4 profile default; `0` means vendor size.
- Actual `/proc/swaps` state is authoritative after `swapoff`; command exit status alone is not.
- Preserve transaction journaling and critical durability syncs.
- Manual experiment live-use cap and boot-path live-use cap are intentionally separate.
- Preserve the `MemAvailable >= live_swap_used + reserve` gate.
- A stale transaction must be recovered before a new configured boot mutation. After successful stale recovery, defer new resize until the next boot.
- Do not automatically force-stop Kodi or Stremio from the module to make a resize succeed.

## Performance rules

The TV has little CPU/RAM headroom. Prefer shell built-ins and cheap `/proc`/`/sys` reads.

Do not add to every 5/10/30-second sample:

- `dumpsys` unless already event/cached bounded;
- recursive `find`/module scans;
- hashing;
- `logcat` searches;
- broad `ps` pipelines;
- repeated sysfs topology discovery when a cached scalar is sufficient.

Any new resident work needs a concrete reason and a test/measurement plan.

## Required checks for code changes

Run before proposing a release:

```bash
bash tests/run.sh
```

At minimum verify:

- BusyBox/Android-shell syntax;
- no GNU-only `find -printf` dependency;
- no live SELinux mutation regression;
- resident daemon contains no swap/ZRAM/VM mutation path;
- ownership scanner still covers delegated helpers + general Magisk boot scripts;
- config parsing is bounded and relationship-safe;
- transaction recovery preserves identity and original/target state semantics;
- built ZIP has Magisk files at its root and excludes repository/CI junk;
- `sepolicy.rule` hash is unchanged unless the task explicitly targets media policy.

Host tests are not physical qualification. Any release changing boot, root, SELinux, ZRAM, swap or recovery semantics must be tested on the real A4 before being called fully qualified.

## Release discipline

Use the repository's manual GitHub Actions `Release` workflow. Do not hand-edit only one version string. `tools/sync-version-metadata.py` is the source of truth for release metadata synchronization.

The workflow must remain manual (`workflow_dispatch`), validate the trusted branch, run tests before publication, build the exact release ZIP, validate it, and publish checksums/build metadata with the release.

Do not add secrets, signing material or device-specific private data to the repository or workflow.

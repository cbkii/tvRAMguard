# A4 Media Reliability + RAM Guard — Advanced / Development Reference

## Scope

v1.7.0 is a device-specific root/Magisk component for the Toshiba/Hisense A4 target established from physical diagnostics:

| Property | Required value |
|---|---|
| Android | 9 / API 28 |
| device | `xiaoyushan` |
| product | `xiaoyushan_emT` |
| hardware | `m7322` |
| board | `m7322` |
| `/dev/mma` | `mstar_mma_device` |
| ABI | advisory only; module has no native ABI payload |

The target is a low-memory Android TV with an MStar/MSD6886-family media stack. This repository must not be generalized to ordinary phones without a separate design and qualification exercise.

## Proven media-policy lineage

`sepolicy.rule` is deliberately carried forward byte-for-byte from the physically qualified lineage. Expected SHA-256:

```text
bfc3af208343913b1bf1341bdfa3ae42427d3a84e5787f151f951709492434bb
```

Global SELinux remains Enforcing. The current policy is intentionally narrow in scope compared with global permissive mode, although `mt_mtk_rm` itself remains domain-permissive because physical A/B evidence tied that vendor resource-manager domain to Kodi/Stremio decoder allocation failures.

Do not replace this policy in an unrelated RAM/ZRAM change. Least-privilege SELinux work belongs in a separate physically-qualified experiment.

## Why v1.7 exists

v1.6.1 was physically qualified for the media-policy/monitor baseline, but a later ZRAM resize attempt exposed an A4 kernel/tooling edge case: a bounded `swapoff` could reach its timeout boundary while the kernel still completed deactivation. Treating the command exit code as authoritative could strand the transaction at `DEACTIVATED` even though the desired kernel state had already been reached.

v1.7 integrates the corrected behavior:

1. `swapoff` is bounded but the **actual `/proc/swaps` state is authoritative**.
2. A non-zero/timeout result is accepted only when the target ZRAM swap is verified inactive.
3. A short bounded post-timeout settle is allowed before declaring failure.
4. Transaction phases remain journalled and durability-synced before destructive transitions.
5. The outer boot-action budget is 180 seconds so one slow verified swapoff plus rollback can complete without the daemon killing the operation prematurely.
6. An incomplete transaction is recovered before any new configured boot mutation; a successful recovery defers the resize until the next boot.
7. Manual ZRAM experiments retain the strict 8 MiB live-use limit; the controlled boot path has a separate 32 MiB limit plus the stronger MemAvailable `used + reserve` gate.

## Configuration authority

The persistent source of truth is:

```text
/data/adb/modules/a4_media_rm_compat/config.conf
```

`service.sh` atomically copies it to `/data/adb/a4-ram-guard/config.conf` before validation and daemon startup. This keeps the runtime directory private while making the user-facing configuration obvious and persistent.

On first upgrade from v1.6.x, the old runtime-owned config is archived to:

```text
/data/adb/a4-ram-guard/config.pre-v1.7.0.bak
```

It is not silently imported. This is intentional: v1.7 establishes a known A4 profile after the failed patcher/boot-resize experiments. Future v1.7+ upgrades preserve the active module `config.conf`.

### Supported keys and ranges

The authoritative defaults are in [`config.conf`](config.conf). Important mutation-related controls:

| Key | Default | Range / meaning |
|---|---:|---|
| `AUTO_TUNE_ZRAM` | `0` | `0/1`; leave off unless deliberately testing VM settings |
| `ZRAM_RESIZE_AT_BOOT_MB` | `384` | `0` or `256..1024`; `0` keeps vendor size |
| `ZRAM_EXPERIMENT_TARGET_MB` | `384` | `256..1024` |
| `ZRAM_RESIZE_MAX_USED_KB` | `8192` | manual experiment live-use cap |
| `ZRAM_BOOT_MAX_USED_KB` | `32768` | controlled boot-resize live-use cap |
| `ZRAM_RESIZE_MIN_AVAIL_PERCENT` | `25` | minimum MemAvailable percentage |
| `ZRAM_SWAPOFF_RESERVE_KB` | `131072` | additional headroom above live swap used |
| `ZRAM_SWAPOFF_TIMEOUT_SEC` | `45` | bounded swapoff timeout; actual kernel state is rechecked |

The daemon never performs recursive module scans or VM/ZRAM writes in its normal loop.

## Runtime architecture

### `service.sh`

- runs in Magisk late-start service mode;
- atomically deploys the current CLI and daemon to `/data/adb/a4-ram-guard/`;
- copies module `config.conf` to the private runtime copy;
- validates/migrates that copy;
- launches `a4rg-daemon.sh service-entry` and exits.

### `a4rg-daemon.sh`

Always-running monitor only:

- 30 s idle cadence;
- 10 s watched-app cadence;
- 5 s actual pressure cadence;
- cheap procfs/sysfs scalar reads on the hot path;
- expensive diagnostics only on entry/transition or infrequent detailed intervals;
- no module-tree scanning in the loop;
- no ZRAM resizing, swap manipulation, app killing, network I/O, wakelock, SELinux mutation or VM writes in the ordinary loop.

`service-entry` waits for a proven Android boot-complete state before running explicitly configured boot actions, then enters the monitor loop. Failure of an optional boot action does not suppress monitoring.

### `a4-ram-guard.sh`

On-demand CLI containing:

- exact-device compatibility checks;
- bounded memory-policy ownership scanning;
- doctor/status/health/ZRAM health;
- VM drift ownership logic;
- ZRAM transaction journal, rollback and recovery;
- manual ZRAM experiments;
- configured boot actions.

## ZRAM transaction model

Disruptive operations use a transaction journal with target and original state. The important phases are:

```text
PREPARED
DEACTIVATED
TARGET_APPLIED
ROLLING_BACK
COMMITTED / ROLLED_BACK / BROKEN
```

Critical pre-destructive phases are atomically written and followed by `sync` where available. Recovery validates device/build/kernel identity before acting.

A power loss can never be made perfectly transactional from shell alone, so documentation should describe this as journalled/process-interruption recovery rather than claiming filesystem-level transactional guarantees.

## Memory-policy ownership

Mutation commands scan:

- enabled module `service.sh`;
- enabled module `post-fs-data.sh`;
- statically provable module-local delegated/source helpers;
- executable `/data/adb/service.d/*`;
- executable `/data/adb/post-fs-data.d/*`.

Results are `CLEAR`, `POSSIBLE_WRITER`, or `CONFIRMED_WRITER`. Anything except `CLEAR` blocks this module's VM/ZRAM mutation while leaving monitoring available.

Do not move this inventory into the daemon hot loop.

## Explicit commands

```sh
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh status'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh doctor'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh health'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh zram-health'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh zram-advice'
```

Manual experiments remain available but are not the normal configuration path:

```sh
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh stop'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh zram-resize 384'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh zram-algo-test lz4'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh zram-read-ahead-test 0'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh zram-restore'
su -c '/data/adb/a4-ram-guard/a4-ram-guard.sh zram-recover'
```

Do not combine experiment variables in a single qualification run.

## Explicit non-goals

Do not add without new device evidence and a separate review:

- disk swapfiles;
- automatic repeated swapoff/reset;
- external ZRAM kernel modules;
- LMK/minfree manipulation;
- cached-process-limit inflation;
- `oom_score_adj` shielding;
- `drop_caches`;
- `extra_free_kbytes`, watermark or `vfs_cache_pressure` tuning;
- kswapd affinity/nice changes;
- CPU/cpuset/thermal tuning;
- I/O scheduler tuning;
- CMA/MMA mutation;
- automatic Kodi/Stremio killing;
- global permissive SELinux;
- live `magiskpolicy --live` loading.

## Host validation

Run:

```bash
bash tests/run.sh
```

This performs shell syntax/portability checks, local behavioral regression tests, metadata consistency, package construction and ZIP validation.

Host tests do **not** prove OEM boot policy or MStar decoder behavior. Root/system changes still require physical A4 qualification.

## Manual GitHub release

The repository includes `.github/workflows/release.yml`, adapted from the manual release workflow used in `cbkii/AFWall-Boot-AntiLeak`.

From **Actions → Release → Run workflow**, choose:

- trusted source branch (`main` by default);
- release mode (`current`, `patch`, `minor`, `major`); use `current` for the initial v1.7.0 publication, then a semantic increment for later releases;
- whether to create a draft release.

The workflow:

1. verifies the selected branch has not moved;
2. runs the full host test suite;
3. plans and synchronizes version metadata;
4. creates the version commit;
5. builds and validates versioned + stable Magisk ZIPs;
6. atomically pushes the release commit and tag;
7. publishes the GitHub release with ZIPs/checksums/build metadata/update manifest.

The workflow has `contents: write` only because publication requires it; ordinary CI stays read-only.

## Release posture

v1.7 source is derived from a physically-qualified v1.6.1 media/monitor baseline and incorporates the observed A4 swapoff-timeout fix. A newly built v1.7 release must still be treated as a root/system release candidate until installed and checked on the physical A4.

## Host-side device utilities

Two read-only/safety-oriented helpers are included under `tools/`:

```bash
# Exact target + runtime/doctor/ZRAM verification
tools/device-verify.sh

# Audit historical mutually-exclusive modules/launchers
tools/upgrade-audit.sh

# Only after reviewing the audit, mark known legacy conflicts for removal
tools/upgrade-audit.sh --prepare
```

Set `ADB_SERIAL=host:port` if more than one ADB device is attached. These helpers use the same stdin-fed `su -c sh` pattern qualified on the A4 rather than relying on fragile nested `su -c` argument quoting.

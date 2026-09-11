# Changelog

## 1.7.0

- Makes module-root `config.conf` the persistent configuration authority.
- Sets the A4 profile default ZRAM boot target to 384 MiB while keeping VM tuning disabled.
- Integrates verified A4 `swapoff` handling: actual `/proc/swaps` state wins over timeout exit status.
- Extends swapoff timeout to 45 seconds and boot-action budget to 180 seconds.
- Adds a separate 32 MiB boot live-swap cap while retaining the 8 MiB manual-experiment cap and the stronger MemAvailable `used + reserve` gate.
- Recovers an incomplete ZRAM transaction before a new configured boot action and defers the new resize until the following boot after recovery.
- Archives old v1.6.x runtime config rather than letting it silently override the new v1.7 A4 profile.
- Keeps the proven media `sepolicy.rule` byte-identical and global SELinux Enforcing.
- Keeps the resident daemon lightweight and mutation-free.
- Adds repository-native build/test/release tooling, end-user and advanced documentation, and contributor safety instructions.

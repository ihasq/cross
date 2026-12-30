# Changelog

## 2026-12-30.82

- Make Cross Apps an installer-time option with a default-No `[y/N]` prompt on
  both installation and updates.
- Install and start the Apps runtime, SDK and CLI wrappers only when selected.
  Choosing No removes a prior runtime and SDK while preserving `~/.cross` apps
  and data. Cross startup and status work without Apps enabled.
- Cover prompt choices, enable/disable/re-enable, data preservation and optional
  service/wrapper behavior without real-browser dependencies.

## 2026-12-30.81

- Add Cross Apps on loopback port 32221, integrated with Cross start/stop/status.
- Serve installed PWAs from `~/.cross/apps/{alias}` at `{alias}.localhost:32221`,
  including a Files app with UTF-8 editing.
- Add permission-checked file and interactive stdio APIs with strict installed
  Origin and Host validation, bounded I/O and per-app process sessions.
- Bundle `vite-plugin-cross`, its typed browser SDK, PWA generation/deployment,
  a project scaffolder and app-implementation `AGENTS.md` instructions in the
  self-contained installer.
- Add API, security, installer, Vite build and SDK tests.

## 2026-12-24.80

- Start Cross when `chronos` logs in on VT-2 after reboot.
- Use Debian unstable when experimental does not publish a complete glibc
  runtime pair, while verifying the selected suite's signed index and package
  checksums.

## 2026-11-29.79

- Reworked `xpra-cross` as an Alpine-side Xpra HTML5 session manager which
  opens its loopback-only canvas in the ChromeOS browser.
- Added `start`, `stop`, `restart`, `status`, `url`, and `log` controls, with
  `xpra-cross start --start=vlc` as the primary launch form.
- Added the Alpine HTML5 client package and Xpra 6.4 keyboard compatibility,
  and removed the native-host-Xpra and SSH `_proxy` design.

## 2026-11-29.78

- Prevented command substitution in the generated Cross session when the Xpra
  SSH proxy comment is rendered by the installer.
- Pre-create the DNS watcher log with the host-user ownership needed by the
  unprivileged watcher, keep the log directory root-owned, and verify that the
  watcher remains alive before reporting service startup success.

## 2026-11-29.77

- Added a default-Yes `[Y/n]` choice for the pre-update rollback snapshot.
- Warn explicitly that declining the snapshot disables automatic restoration
  and restart of the previous installation after a failed update.

## 2026-11-29.76

- Added an install/update-time default-No prompt for optional `xpra-cross`
  integration.
- Added a host wrapper that injects Cross's pinned loopback SSH configuration,
  plus opt-in Alpine Xpra, VLC, X11, audio, and media dependencies.
- Added a restricted Xpra SSH proxy path and per-user runtime directory without
  exposing another listening port.

## 2026-11-28.75

- Moved the apk-tools v2 compatibility runner to the package-manager-independent
  `/usr/local/libexec/cross-apk2` path and remove the temporary static package
  before upgrades, preventing apk v3 from replacing the runner.
- Repair `pinentry` and OpenRC package scripts after upgrading an installation
  affected by the former runner replacement bug.
- Store rollback snapshots beside the Cross prefix, validate them before any
  mutation, and retain failed update trees while atomically restoring the old
  root, binaries, and configuration.
- Detect and restore complete prefix-internal rollback snapshots left by the
  failed 2026-11-28.74 updater before attempting another update.

## 2026-11-28

- Made Alpine updates in-place and added pre-update rollback snapshots.
- Added operation locks, backup, restore, recoverable uninstall, disk reporting,
  cache pruning, DNS-change monitoring, timezone setup, and OpenRC compatibility.
- Pinned Alpine 3.24.4 minirootfs hashes for x86_64 and aarch64.
- Added Debian `InRelease` signature verification before glibc extraction.
- Stopped changing ChromeOS verified-boot settings.
- Added CI policy checks and security, compatibility, licensing, and lifecycle
  documentation.
- Added tag-triggered OIDC provenance attestations, a release checksum manifest,
  a real-device test matrix, and an installed-package SPDX generator.

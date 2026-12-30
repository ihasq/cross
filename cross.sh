#!/bin/bash
# cross.sh - Alpine-based development environment for ChromeOS Developer Mode.
#
# No third-party source builds, containers, VMs, or mount namespaces. Alpine executes in a
# chroot and is reached over a VT-2-started, localhost-only OpenSSH service. The latest Debian
# glibc runtime coexists with musl so prebuilt glibc-linked programs can run.
# The ChromeOS HOME is bind-mounted at the same path. The *bind mount only* is
# remounted with exec, so HOME-resident ELF programs (e.g. cargo run output or
# VS Code CLI helpers) can execute without tool-specific cache/target overrides.
# A ChromeOS HOME symlink policy exception is attempted only if a symlink
# execution probe fails after mount flags have been corrected.
#
# Run from VT-2 as chronos: bash ~/Downloads/cross.sh
# After setup the service starts immediately. VT-2 login starts it after reboot.
# An Upstart job is installed only when /etc/init is already writable;
# Cross never changes verified-boot state.
# Then: source ~/.bashrc; cross; cargo run; code serve-web (if installed).

set -Eeuo pipefail
umask 022

SCRIPT_VERSION="2026-12-30.82-optional-cross-apps"
ALPINE_VERSION="3.24.4"
ALPINE_BRANCH="v3.24"
APK_COMPAT_BRANCH="v3.22"
ALPINE_MINIROOTFS_SHA256_X86_64="cdaa38cb8de3537967ee5b6c9b6cd00cc962da2b018e6eea48696bb274923012"
ALPINE_MINIROOTFS_SHA256_AARCH64="4b14c18f7e90a063b61462ea1462a5732c154bf6adad594974fe6487cd98a8de"
GLIBC_VERSION=""
GLIBC_DEBIAN_VERSION=""
GLIBC_DEBIAN_SUITE=""
INITIAL_DOWNLOAD_JOBS=6
CROSS_PREFIX="${CROSS_PREFIX:-/usr/local/cross}"
CROSS_ROOT="$CROSS_PREFIX/alpine"
CROSS_BIN="$CROSS_PREFIX/bin"
CROSS_CACHE="$CROSS_PREFIX/cache"
CROSS_ETC="$CROSS_PREFIX/etc"
CROSS_RUN="$CROSS_PREFIX/run"
CROSS_LOG="$CROSS_PREFIX/log"
CROSS_WORK="$CROSS_PREFIX/work"
CROSS_SSH_PORT="${CROSS_SSH_PORT:-32222}"
CROSS_MARKER="$CROSS_PREFIX/.alpine-cross-managed"
CROSS_COMPLETE="$CROSS_PREFIX/.alpine-cross-complete"
APK_COMPAT_CHROOT="/usr/local/libexec/cross-apk2"
APK_COMPAT_BIN="$CROSS_ROOT$APK_COMPAT_CHROOT"
LOG_FILE="${HOME:-/home/chronos/user}/cross-setup-$(date +%Y%m%d-%H%M%S).log"

HOST_ARCH=""
ALPINE_ARCH=""
FETCH_TOOL=""
CHROOT_BIN=""
HOST_SSH_BIN=""
ROOTFS_MOUNTED=()
SETUP_STARTED=0
BOOT_AUTOSTART_AVAILABLE=0
SETUP_LOCK="${HOME:-/home/chronos/user}/.cross-setup.lock"
SETUP_LOCK_HELD=0
TRANSACTION_ACTIVE=0
TRANSACTION_DIR=""
SERVICE_WAS_RUNNING=0
HAD_COMPLETE_INSTALL=0
PROFILE_CHANGED=0
INSTALL_XPRA_CROSS=0
INSTALL_CROSS_APPS=0
CREATE_PRE_UPDATE_ROLLBACK=1

info() { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\n\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

show_ascii_banner() {
  cat <<'CROSS_ASCII'
 ▄▀▀▀▀▀▄  █▀▀▀▀▀▀▄   ▄▀▀▀▀▀▄   ▄▀▀▀▀▀▄   ▄▀▀▀▀▀▄
▓ ▄▀▀▀▄ ▒ ▓ ░▀▀▀▄ ▓ ▓ ▄▀▀▀▄ ▓ ▓ ▄▀▀▀▄ ▓ ▓ ▄▀▀▀▄ ▓
▒ ▒   ░▄░ ▒ ▒   ░ ░ ▒ ▒   ░ ▒ ▒ ▀▄  ▀▀▀ ▒ ▀▄  ▀▀▀
▒ ▓       ░ ▓▒░░▀▄▀ ░ ▓   ▒ ░  ▀▄ ▀▀▀▄   ▀▄ ▀▀▀▄
█ ▓   ▓▀▓ ▓ ░▀▀▀▀ ▓ █ █   ▓ ▓ ▄▄▄▀▀▀▄ ▓ ▄▄▄▀▀▀▄ ▓
█ ▀▄▄▄▀ ░ ▒ ▓   ░ ░ █ ▀▄▄▄▀ ░ █ ▀▄▄▄▀ ░ █ ▀▄▄▄▀ ░
 ▀▄▄▄▄▄▀  ░▄█   ▓▄█  ▀▄▄▄▄▄▀   ▀▄▄▄▄▄▀   ▀▄▄▄▄▄▀
CROSS_ASCII
}

enable_logging() {
  if have tee; then
    exec > >(tee -a "$LOG_FILE") 2>&1
  fi
}

require_vt2_eula_context() {
  local nnp
  (( EUID != 0 )) || die "run as chronos, not as root"
  if [[ -n "${CROSS_SESSION:-}" ]]; then
    die "cross.sh is running inside Alpine; download, verify, and run it from ChromeOS VT-2"
  fi
  [[ -f /etc/lsb-release ]] || die "this does not look like the ChromeOS host"
  have sudo || die "sudo is required; run from VT-2 in Developer Mode"
  nnp="$(awk '/^NoNewPrivs:/ {print $2}' /proc/self/status 2>/dev/null || true)"
  [[ "$nnp" != 1 ]] || die "run from VT-2, not browser crosh"
  [[ -c /dev/tty ]] || die "an interactive VT-2 terminal is required to accept the EULA"
}

show_eula_and_require_acceptance() {
  local reply
  cat <<'CROSS_EULA'

Cross End User License Agreement (EULA)
=======================================

Cross is a successor project to Chromebrew. By accepting, you agree:

1. Cross performs privileged operations in ChromeOS Developer Mode: sudo,
   chroot, bind mounts, an OpenSSH daemon bound to 127.0.0.1, and possible
   changes to ChromeOS symlink security policy until reboot.

2. Cross deliberately remounts the Alpine-visible bind mount of your HOME with
   exec while retaining nosuid,nodev and without modifying the original HOME
   mount flags. Because Cross uses no mount namespace, this executable alias
   can also be reached by host processes through /usr/local/cross/alpine.
   This reduces the effective protection supplied by HOME's noexec setting.

3. If ChromeOS blocks symlinks in HOME, Cross may request a symlink-policy
   exception for this HOME subtree until reboot. It does not promise that
   every ChromeOS kernel or security configuration will permit this change.

4. Developer Mode, executable mounts, and privileged modifications reduce
   security and may cause data loss. Back up data and review this script.

5. Cross is provided "AS IS" without warranties, to the extent permitted by
   law. Alpine and other third-party software retain their own licenses.

6. Cross installs an Upstart boot job only when /etc/init is already writable.
   It never disables ChromeOS rootfs verification. On stock verified images the
   service must be started manually from VT-2 after reboot.

7. Cross exposes a read-only bind of ChromeOS's system D-Bus socket inside
   Alpine so `xdg-open` can ask ChromeOS to open URLs. Socket clients can still
   invoke any bus method permitted to the ChromeOS user; read-only mount flags
   are not a D-Bus authorization boundary.

8. A chroot is not an isolation boundary. Because Cross shares the host kernel,
   PID namespace and privileged kernel interfaces, root inside Cross may have
   host-root-equivalent impact. Do not run untrusted privileged code.

9. Acceptance authorizes the operations above. Otherwise setup will exit.
CROSS_EULA
  while :; do
    printf '\nDo you accept the Cross EULA? [y/n]: ' >/dev/tty
    if ! IFS= read -r reply </dev/tty; then
      die "unable to read the EULA response from VT-2"
    fi
    case "$reply" in
      y|Y) info "EULA accepted"; return 0 ;;
      n|N|'') printf '\nCross EULA not accepted; setup cancelled.\n' >/dev/tty; exit 1 ;;
      *) printf 'Please answer y or n.\n' >/dev/tty ;;
    esac
  done
}

prompt_cross_apps_install() {
  local reply
  cat >/dev/tty <<'APPS_PROMPT'

Optional Cross Apps
===================

Cross Apps serves local PWAs on 127.0.0.1:32221 and includes Files,
vite-plugin-cross, and coding-agent instructions. Only enable trusted apps:
stdio permission allows commands with the Cross user's authority.

Choosing No removes the Apps runtime and SDK from an existing installation.
Your apps and data in ~/.cross are preserved. You can enable Apps later by
running cross.sh again and choosing Yes.
APPS_PROMPT
  while :; do
    printf '\nInstall optional Cross Apps? [y/N]: ' >/dev/tty
    if ! IFS= read -r reply </dev/tty; then
      die "unable to read the Cross Apps response from VT-2"
    fi
    case "$reply" in
      y|Y) INSTALL_CROSS_APPS=1; info "Cross Apps selected"; return 0 ;;
      n|N|'') INSTALL_CROSS_APPS=0; info "Cross Apps not selected"; return 0 ;;
      *) printf 'Please answer y or n.\n' >/dev/tty ;;
    esac
  done
}

prompt_xpra_cross_install() {
  local reply
  cat >/dev/tty <<'XPRA_PROMPT'

Optional Xpra integration
=========================

xpra-cross runs inside Alpine, serves an Xpra HTML5 canvas on loopback, and
opens that canvas in the ChromeOS browser. For example:

  xpra-cross start --start=vlc

Enabling it installs the Xpra server, HTML5 client, VLC GUI, and dependencies.
XPRA_PROMPT
  while :; do
    printf '\nInstall optional xpra-cross integration? [y/N]: ' >/dev/tty
    if ! IFS= read -r reply </dev/tty; then
      die "unable to read the xpra-cross response from VT-2"
    fi
    case "$reply" in
      y|Y) INSTALL_XPRA_CROSS=1; info "xpra-cross selected"; return 0 ;;
      n|N|'') INSTALL_XPRA_CROSS=0; info "xpra-cross not selected"; return 0 ;;
      *) printf 'Please answer y or n.\n' >/dev/tty ;;
    esac
  done
}

prompt_pre_update_rollback() {
  local reply
  [[ -f "$CROSS_COMPLETE" ]] || return 0
  rootfs_is_resumable || return 0
  cat >/dev/tty <<'ROLLBACK_PROMPT'

Pre-update rollback snapshot
============================

Cross can copy the current root filesystem, binaries, and configuration before
updating. The snapshot is removed after a successful update and restored
automatically if setup fails. Choosing No skips the copy, so a failed update
cannot restore or restart the previous installation automatically.
ROLLBACK_PROMPT
  while :; do
    printf '\nCreate a pre-update rollback snapshot? [Y/n]: ' >/dev/tty
    if ! IFS= read -r reply </dev/tty; then
      die "unable to read the rollback snapshot response from VT-2"
    fi
    case "$reply" in
      y|Y|'')
        CREATE_PRE_UPDATE_ROLLBACK=1
        info "pre-update rollback snapshot selected"
        return 0
        ;;
      n|N)
        CREATE_PRE_UPDATE_ROLLBACK=0
        info "pre-update rollback snapshot disabled"
        return 0
        ;;
      *) printf 'Please answer y or n.\n' >/dev/tty ;;
    esac
  done
}

release_setup_mounts() {
  local i target
  for ((i=${#ROOTFS_MOUNTED[@]}-1; i>=0; i--)); do
    target="${ROOTFS_MOUNTED[$i]}"
    sudo umount -l "$target" >/dev/null 2>&1 || true
  done
  ROOTFS_MOUNTED=()
}

acquire_setup_lock() {
  local owner=""
  if ! mkdir "$SETUP_LOCK" 2>/dev/null; then
    [[ -r "$SETUP_LOCK/pid" ]] && read -r owner < "$SETUP_LOCK/pid" || true
    if [[ "$owner" =~ ^[0-9]+$ ]] && ! kill -0 "$owner" 2>/dev/null; then
      rm -rf -- "$SETUP_LOCK"
      mkdir "$SETUP_LOCK" || die "cannot acquire setup lock: $SETUP_LOCK"
    else
      die "another Cross setup is active${owner:+ (pid $owner)}"
    fi
  fi
  printf '%s\n' "$$" > "$SETUP_LOCK/pid"
  SETUP_LOCK_HELD=1
}

begin_transaction() {
  [[ -f "$CROSS_COMPLETE" ]] || return 0
  rootfs_is_resumable || return 0
  if (( CREATE_PRE_UPDATE_ROLLBACK == 0 )); then
    warn "Pre-update rollback snapshot skipped; a failed update will not restore or restart the previous installation automatically."
    return 0
  fi
  local used_kib free_kib
  used_kib="$(sudo du -sk "$CROSS_ROOT" | awk '{print $1}')"
  free_kib="$(df -Pk "$CROSS_PREFIX" | awk 'NR==2 {print $4}')"
  [[ "$used_kib" =~ ^[0-9]+$ && "$free_kib" =~ ^[0-9]+$ ]] \
    || die "cannot determine space required for rollback snapshot"
  (( free_kib > used_kib + 524288 )) \
    || die "insufficient free space for rollback snapshot; run cross prune or move a backup"
  TRANSACTION_DIR="${CROSS_PREFIX}.rollback-$(date +%Y%m%d-%H%M%S)-$$"
  info "Creating pre-update rollback snapshot"
  sudo mkdir -p "$TRANSACTION_DIR"
  sudo chmod 0700 "$TRANSACTION_DIR"
  local path name
  for path in "$CROSS_ROOT" "$CROSS_BIN" "$CROSS_ETC"; do
    [[ -e "$path" ]] || continue
    name="${path##*/}"
    sudo cp -a -- "$path" "$TRANSACTION_DIR/$name"
  done
  [[ ! -e "$CROSS_COMPLETE" ]] || sudo cp -a -- "$CROSS_COMPLETE" "$TRANSACTION_DIR/complete"
  if ! sudo test -d "$TRANSACTION_DIR/alpine" \
      || ! sudo test -d "$TRANSACTION_DIR/bin" \
      || ! sudo test -d "$TRANSACTION_DIR/etc" \
      || ! sudo test -f "$TRANSACTION_DIR/complete"; then
    sudo rm -rf -- "$TRANSACTION_DIR"
    die "rollback snapshot validation failed before update"
  fi
  TRANSACTION_ACTIVE=1
}

rollback_transaction() {
  (( TRANSACTION_ACTIVE )) || return 0
  local failed_dir path name
  warn "Setup failed; restoring the pre-update Cross snapshot"
  release_setup_mounts
  if ! sudo test -d "$TRANSACTION_DIR/alpine" \
      || ! sudo test -d "$TRANSACTION_DIR/bin" \
      || ! sudo test -d "$TRANSACTION_DIR/etc" \
      || ! sudo test -f "$TRANSACTION_DIR/complete"; then
    warn "rollback snapshot is incomplete; preserving the failed tree and snapshot for manual recovery"
    TRANSACTION_ACTIVE=0
    return 1
  fi
  failed_dir="${CROSS_PREFIX}.failed-update-$(date +%Y%m%d-%H%M%S)-$$"
  sudo mkdir -m 0700 "$failed_dir"
  for path in "$CROSS_ROOT" "$CROSS_BIN" "$CROSS_ETC"; do
    [[ -e "$path" ]] || continue
    name="${path##*/}"
    sudo mv -- "$path" "$failed_dir/$name"
  done
  [[ ! -e "$CROSS_COMPLETE" ]] || sudo mv -- "$CROSS_COMPLETE" "$failed_dir/complete"
  sudo mv -- "$TRANSACTION_DIR/alpine" "$CROSS_ROOT"
  sudo mv -- "$TRANSACTION_DIR/bin" "$CROSS_BIN"
  sudo mv -- "$TRANSACTION_DIR/etc" "$CROSS_ETC"
  sudo mv -- "$TRANSACTION_DIR/complete" "$CROSS_COMPLETE"
  sudo rm -rf -- "$TRANSACTION_DIR"
  TRANSACTION_ACTIVE=0
  warn "failed update retained for inspection at $failed_dir"
  if (( SERVICE_WAS_RUNNING )) && [[ -x "$CROSS_BIN/cross-service" ]]; then
    "$CROSS_BIN/cross-service" start >/dev/null 2>&1 || warn "old service could not be restarted automatically"
  fi
}

commit_transaction() {
  (( TRANSACTION_ACTIVE )) || return 0
  TRANSACTION_ACTIVE=0
  sudo rm -rf -- "$TRANSACTION_DIR" || warn "could not remove completed rollback snapshot: $TRANSACTION_DIR"
}

recover_legacy_rollback() {
  local snapshot="" failed_dir path name
  snapshot="$(sudo find "$CROSS_PREFIX" -mindepth 1 -maxdepth 1 -type d \
    -name '.rollback-*' -print 2>/dev/null | sort | tail -n 1)"
  [[ -n "$snapshot" ]] || return 0
  if ! sudo test -d "$snapshot/alpine" \
      || ! sudo test -d "$snapshot/bin" \
      || ! sudo test -d "$snapshot/etc" \
      || ! sudo test -f "$snapshot/complete"; then
    warn "legacy rollback snapshot is incomplete and was left untouched: $snapshot"
    return 0
  fi
  warn "Recovering the complete rollback snapshot left by a failed older setup"
  failed_dir="${CROSS_PREFIX}.failed-legacy-update-$(date +%Y%m%d-%H%M%S)-$$"
  sudo mkdir -m 0700 "$failed_dir"
  for path in "$CROSS_ROOT" "$CROSS_BIN" "$CROSS_ETC"; do
    [[ -e "$path" ]] || continue
    name="${path##*/}"
    sudo mv -- "$path" "$failed_dir/$name"
  done
  [[ ! -e "$CROSS_COMPLETE" ]] || sudo mv -- "$CROSS_COMPLETE" "$failed_dir/complete"
  sudo mv -- "$snapshot/alpine" "$CROSS_ROOT"
  sudo mv -- "$snapshot/bin" "$CROSS_BIN"
  sudo mv -- "$snapshot/etc" "$CROSS_ETC"
  sudo mv -- "$snapshot/complete" "$CROSS_COMPLETE"
  sudo rmdir -- "$snapshot"
  warn "Legacy rollback restored; failed update retained at $failed_dir"
}

remove_host_profile_blocks() {
  local file tmp
  for file in "${HOME:-/home/chronos/user}/.bashrc" "${HOME:-/home/chronos/user}/.bash_profile"; do
    [[ -f "$file" ]] || continue
    tmp="$(mktemp "${file}.cross-cleanup.XXXXXXXX")"
    awk '
      $0 == "# >>> cross-alpine >>>" { skip=1; next }
      $0 == "# <<< cross-alpine <<<" { skip=0; next }
      !skip { print }
    ' "$file" > "$tmp"
    chmod --reference="$file" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
    mv -f -- "$tmp" "$file"
  done
}

cleanup() {
  local status=$?
  release_setup_mounts
  if (( status != 0 )); then
    rollback_transaction || true
  fi
  if (( status != 0 && HAD_COMPLETE_INSTALL == 0 && PROFILE_CHANGED != 0 )); then
    remove_host_profile_blocks
  fi
  if (( SETUP_LOCK_HELD )); then
    rm -rf -- "$SETUP_LOCK"
    SETUP_LOCK_HELD=0
  fi
  if (( status != 0 && SETUP_STARTED != 0 )); then
    printf '\nSetup failed. Log: %s\n' "$LOG_FILE" >&2
  fi
}
trap cleanup EXIT
trap 'die "line ${LINENO}: command failed: ${BASH_COMMAND}"' ERR

sha256_file() {
  local file="$1"
  if have sha256sum; then
    sha256sum "$file" | awk '{print $1}'
  elif have openssl; then
    openssl dgst -sha256 "$file" | awk '{print $NF}'
  else
    die "sha256sum or openssl is required"
  fi
}

fetch() {
  local url="$1" out="$2" progress_file="${3:-}"
  mkdir -p "$(dirname "$out")"
  [[ -n "$progress_file" ]] && rm -f "$progress_file"
  [[ -s "$out" ]] && return 0
  if [[ -z "$progress_file" ]]; then
    printf '\033[1;34m==>\033[0m Downloading %s\n' "${out##*/}"
  fi
  rm -f "$out.part"
  case "${FETCH_TOOL##*/}" in
    curl)
      if [[ -n "$progress_file" ]]; then
        env -u LD_LIBRARY_PATH "$FETCH_TOOL" --fail --location --show-error \
          --progress-bar --retry 5 --retry-delay 2 --proto '=https' --tlsv1.2 \
          --output "$out.part" "$url" 2>"$progress_file"
      else
        env -u LD_LIBRARY_PATH "$FETCH_TOOL" --fail --location --show-error \
          --progress-bar --retry 5 --retry-delay 2 --proto '=https' --tlsv1.2 \
          --output "$out.part" "$url"
      fi
      ;;
    wget)
      if [[ -n "$progress_file" ]]; then
        env -u LD_LIBRARY_PATH "$FETCH_TOOL" --https-only --tries=5 \
          --output-document="$out.part" "$url" 2>"$progress_file"
      else
        env -u LD_LIBRARY_PATH "$FETCH_TOOL" --https-only --tries=5 \
          --output-document="$out.part" "$url"
      fi
      ;;
    *) die "no download tool selected" ;;
  esac
  [[ -s "$out.part" ]] || die "empty download: $url"
  mv "$out.part" "$out"
}

is_mounted() {
  local target="$1"
  awk -v target="$target" '$2 == target { found=1 } END { exit !found }' /proc/mounts
}

mount_bind() {
  local source="$1" target="$2" recursive="${3:-0}"
  sudo mkdir -p "$target"
  if ! is_mounted "$target"; then
    if [[ "$recursive" == 1 ]]; then
      sudo mount --rbind "$source" "$target"
      sudo mount --make-rslave "$target" 2>/dev/null || true
    else
      sudo mount --bind "$source" "$target"
    fi
    ROOTFS_MOUNTED+=("$target")
  fi
}

mount_file_bind() {
  local source="$1" target="$2"
  [[ -e "$source" ]] || die "bind-mount source is missing: $source"
  sudo mkdir -p "$(dirname -- "$target")"
  if ! is_mounted "$target"; then
    [[ ! -L "$target" ]] || die "refusing symlinked bind-mount target: $target"
    if [[ ! -e "$target" ]]; then sudo touch "$target"; fi
    [[ -f "$target" ]] || die "bind-mount target is not a file: $target"
    sudo mount --bind "$source" "$target"
  fi
}

mount_proc() {
  local target="$1"
  sudo mkdir -p "$target"
  if ! is_mounted "$target"; then
    sudo mount -t proc proc "$target"
    ROOTFS_MOUNTED+=("$target")
  fi
}

sync_host_dns() {
  local source="" candidate="" target="" temp=""
  target="$CROSS_ROOT/etc/resolv.conf"
  for candidate in \
    /run/dns-proxy/resolv.conf \
    /run/shill/resolv.conf \
    /etc/resolv.conf \
    /run/systemd/resolve/resolv.conf; do
    [[ -f "$candidate" && -r "$candidate" && -s "$candidate" ]] || continue
    if awk '
      $1 == "nameserver" && NF >= 2 && $2 !~ /^#/ &&
      $2 != "0.0.0.0" && $2 != "::" { found=1 }
      END { exit !found }
    ' "$candidate"; then
      source="$candidate"
      break
    fi
  done
  [[ -n "$source" ]] || die "No usable ChromeOS DNS configuration found"
  sudo mkdir -p "$CROSS_ROOT/etc"
  temp="$(sudo mktemp "$CROSS_ROOT/etc/.resolv.conf.cross.XXXXXXXX")"
  if ! sudo cp -L -- "$source" "$temp"; then
    sudo rm -f "$temp"
    die "Failed to copy ChromeOS DNS configuration: $source"
  fi
  sudo chown root:root "$temp"
  sudo chmod 0644 "$temp"
  sudo mv -f -- "$temp" "$target"
  info "Alpine DNS configured from $source"
}

ensure_file_backed_package_scripts() {
  local execdir="$CROSS_ROOT/lib/apk/exec"
  local probe="$execdir/.cross-exec-probe"
  sudo mkdir -p "$execdir"
  printf '%s\n' '#!/bin/sh' 'exit 0' | sudo tee "$probe" >/dev/null
  sudo chmod 0755 "$probe"
  if ! sudo "$CHROOT_BIN" "$CROSS_ROOT" /lib/apk/exec/.cross-exec-probe >/dev/null 2>&1; then
    sudo rm -f "$probe"
    die "ChromeOS denies apk-tools v2 file-backed package scripts"
  fi
  sudo rm -f "$probe"
}

bootstrap_apk_v2_runner() {
  local compat_repositories="$CROSS_ROOT/etc/apk/repositories.apk2"
  local version=""
  if [[ -x "$APK_COMPAT_BIN" ]]; then
    version="$(sudo "$CHROOT_BIN" "$CROSS_ROOT" "$APK_COMPAT_CHROOT" --version 2>&1 | sed -n '1p')"
  fi
  if [[ "$version" != apk-tools\ 2.* ]]; then
    if [[ -x "$CROSS_ROOT/sbin/apk.static" ]]; then
      version="$(sudo "$CHROOT_BIN" "$CROSS_ROOT" /sbin/apk.static --version 2>&1 | sed -n '1p')"
    fi
    if [[ "$version" != apk-tools\ 2.* ]]; then
      info "Installing Alpine apk-tools v2 compatibility runner"
      cat <<REPOS | sudo tee "$compat_repositories" >/dev/null
https://dl-cdn.alpinelinux.org/alpine/${APK_COMPAT_BRANCH}/main
REPOS
      if sudo "$CHROOT_BIN" "$CROSS_ROOT" /sbin/apk \
          info --exists apk-tools-static >/dev/null 2>&1; then
        sudo "$CHROOT_BIN" "$CROSS_ROOT" /sbin/apk \
          --scripts=no --commit-hooks=no del apk-tools-static
      fi
      sudo "$CHROOT_BIN" "$CROSS_ROOT" /sbin/apk \
        --progress \
        --repositories-file /etc/apk/repositories.apk2 \
        --scripts=no --commit-hooks=no add --no-cache apk-tools-static
      [[ -x "$CROSS_ROOT/sbin/apk.static" ]] || die "Alpine apk-tools v2 binary not installed"
      version="$(sudo "$CHROOT_BIN" "$CROSS_ROOT" /sbin/apk.static --version 2>&1 | sed -n '1p')"
    fi
    [[ "$version" == apk-tools\ 2.* ]] || die "unexpected compatibility apk version: $version"
    sudo mkdir -p "$(dirname -- "$APK_COMPAT_BIN")"
    sudo cp -f -- "$CROSS_ROOT/sbin/apk.static" "$APK_COMPAT_BIN"
    sudo chown root:root "$APK_COMPAT_BIN"
    sudo chmod 0755 "$APK_COMPAT_BIN"
    version="$(sudo "$CHROOT_BIN" "$CROSS_ROOT" "$APK_COMPAT_CHROOT" --version 2>&1 | sed -n '1p')"
  else
    info "Using existing Alpine apk-tools v2 compatibility runner"
  fi
  [[ "$version" == apk-tools\ 2.* ]] || die "unexpected compatibility apk version: $version"
  # Never let the normal Alpine upgrade replace the v2 runner. It is copied to
  # an unmanaged path first, then the temporary apk-tools-static package is
  # removed from the installed package set.
  if sudo "$CHROOT_BIN" "$CROSS_ROOT" "$APK_COMPAT_CHROOT" \
      info --exists apk-tools-static >/dev/null 2>&1; then
    sudo "$CHROOT_BIN" "$CROSS_ROOT" "$APK_COMPAT_CHROOT" \
      --progress del apk-tools-static
  fi
  printf 'Compatibility apk: %s\n' "$version"
  sudo mkdir -p "$CROSS_ROOT/usr/local/sbin"
  sudo ln -sfn "$APK_COMPAT_CHROOT" "$CROSS_ROOT/usr/local/sbin/apk"
}

ensure_chroot_exec() {
  local security_mnt="/sys/kernel/security"
  local policy_file="$security_mnt/chromiumos/inode_security_policies/allow_symlink"
  local mounted_here=0 remounted_rw=0 security_opts=""
  [[ -x "$CROSS_ROOT/bin/busybox" ]] || die "Alpine /bin/busybox missing"
  if sudo "$CHROOT_BIN" "$CROSS_ROOT" /bin/busybox true >/dev/null 2>&1; then
    return 0
  fi
  warn "ChromeOS denied chroot exec; trying Developer Mode symlink exception"
  sudo mkdir -p "$security_mnt"
  if ! is_mounted "$security_mnt"; then
    sudo mount -t securityfs -o nodev,noexec,nosuid securityfs "$security_mnt" \
      || die "cannot mount ChromeOS securityfs"
    mounted_here=1
  fi
  security_opts="$(awk -v t="$security_mnt" '$2 == t {print $4; exit}' /proc/mounts)"
  if [[ ",$security_opts," == *,ro,* ]]; then
    sudo mount -o remount,rw "$security_mnt" || die "cannot remount securityfs read-write"
    remounted_rw=1
  fi
  [[ -e "$policy_file" ]] || die "ChromeOS allow_symlink policy unavailable: $policy_file"
  printf '%s' '/mnt/stateful_partition/dev_image' | sudo tee "$policy_file" >/dev/null
  if ! sudo "$CHROOT_BIN" "$CROSS_ROOT" /bin/busybox true >/dev/null 2>&1; then
    warn "Narrow dev_image rule insufficient; allowing stateful symlinks until reboot"
    printf '%s' '/mnt/stateful_partition' | sudo tee "$policy_file" >/dev/null
  fi
  if (( remounted_rw )); then
    sudo mount -o remount,ro "$security_mnt" >/dev/null 2>&1 || true
  fi
  if (( mounted_here )); then
    sudo umount "$security_mnt" >/dev/null 2>&1 || true
  fi
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /bin/busybox true >/dev/null 2>&1 \
    || die "ChromeOS still denies execution inside Alpine rootfs"
}

preflight() {
  info "cross.sh $SCRIPT_VERSION"
  info "Preflight checks"
  (( EUID != 0 )) || die "run as chronos, not as root"
  [[ "$(id -un)" == chronos ]] || die "Cross currently supports only the ChromeOS chronos user"
  [[ "${HOME:-}" == /home/chronos/* ]] || die "unexpected chronos HOME: ${HOME:-unset}"
  [[ -f /etc/lsb-release ]] || die "this does not look like ChromeOS"
  have sudo || die "sudo is required"
  have tar || die "tar is required"
  if (( INSTALL_CROSS_APPS )); then
    have base64 || die "base64 is required for the bundled Cross Apps payload"
  fi
  if have chroot; then
    CHROOT_BIN="$(command -v chroot)"
  elif [[ -x /usr/sbin/chroot ]]; then
    CHROOT_BIN="/usr/sbin/chroot"
  else
    die "chroot is required"
  fi
  local candidate
  for candidate in /usr/bin/ssh /bin/ssh /usr/local/bin/ssh; do
    if [[ -x "$candidate" && "$candidate" != "$CROSS_BIN/ssh" ]]; then
      HOST_SSH_BIN="$candidate"
      break
    fi
  done
  if [[ -z "$HOST_SSH_BIN" ]]; then
    candidate="$(PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin command -v ssh 2>/dev/null || true)"
    if [[ -n "$candidate" && -x "$candidate" && "$candidate" != "$CROSS_BIN/ssh" ]]; then
      HOST_SSH_BIN="$candidate"
    fi
  fi
  [[ -n "$HOST_SSH_BIN" ]] || die "host OpenSSH client required"
  "$HOST_SSH_BIN" -V >/dev/null 2>&1 || die "host SSH unusable: $HOST_SSH_BIN"
  local nnp opts free_kib mount_target
  nnp="$(awk '/^NoNewPrivs:/ {print $2}' /proc/self/status 2>/dev/null || true)"
  [[ "$nnp" != 1 ]] || die "NoNewPrivs active; use VT-2"
  sudo true
  # Always use a ChromeOS binary. Older Cross releases put curl and wget
  # wrappers at the front of PATH; those wrappers become unusable as soon as
  # the existing Cross service is stopped for maintenance.
  for candidate in /usr/bin/curl /bin/curl /usr/local/bin/curl; do
    if [[ -x "$candidate" && "$candidate" != "$CROSS_BIN/curl" ]]; then
      FETCH_TOOL="$candidate"
      break
    fi
  done
  if [[ -z "$FETCH_TOOL" ]]; then
    for candidate in /usr/bin/wget /bin/wget /usr/local/bin/wget; do
      if [[ -x "$candidate" && "$candidate" != "$CROSS_BIN/wget" ]]; then
        FETCH_TOOL="$candidate"
        break
      fi
    done
  fi
  [[ -n "$FETCH_TOOL" ]] || die "host curl or wget required"
  HOST_ARCH="$(uname -m)"
  case "$HOST_ARCH" in
    aarch64|arm64) ALPINE_ARCH="aarch64" ;;
    x86_64|amd64) ALPINE_ARCH="x86_64" ;;
    *) die "unsupported architecture: $HOST_ARCH" ;;
  esac
  [[ "$CROSS_PREFIX" == /* && "$CROSS_PREFIX" != *[[:space:]]* ]] \
    || die "CROSS_PREFIX must be an absolute path without whitespace"
  if [[ ! "$CROSS_SSH_PORT" =~ ^[0-9]+$ ]] \
      || (( CROSS_SSH_PORT < 1024 || CROSS_SSH_PORT > 65535 )); then
    die "CROSS_SSH_PORT must be 1024..65535"
  fi
  mount_target="$(df -P "$(dirname -- "$CROSS_PREFIX")" | awk 'NR==2 {print $6}')"
  opts="$(awk -v target="$mount_target" '$2 == target {print $4}' /proc/mounts | tail -n1)"
  [[ ",$opts," != *,noexec,* ]] || die "$mount_target is noexec"
  [[ ",$opts," != *,nosuid,* ]] || die "$mount_target is nosuid; Alpine sudo needs setuid"
  free_kib="$(df -Pk "$(dirname -- "$CROSS_PREFIX")" | awk 'NR==2 {print $4}')"
  [[ "$free_kib" =~ ^[0-9]+$ ]] || free_kib=0
  (( free_kib >= 2400000 )) || die "at least 2.4 GiB free space is required for transactional setup"
  printf 'Architecture: %s\nAlpine: %s\nPrefix: %s\nHost SSH: %s\nSSH port: %s\n' \
    "$ALPINE_ARCH" "$ALPINE_VERSION" "$CROSS_PREFIX" "$HOST_SSH_BIN" "$CROSS_SSH_PORT"
}

reset_or_prepare_prefix() {
  info "Preparing Alpine-only prefix"
  [[ ! -L "$CROSS_PREFIX" ]] || die "refusing symlinked Cross prefix: $CROSS_PREFIX"
  if [[ -d "$CROSS_PREFIX" && ! -f "$CROSS_MARKER" ]]; then
    if [[ -d "$CROSS_PREFIX/var/db/cross" || -d "$CROSS_PREFIX/opt/zig-0.16.0" ]] \
      || compgen -G "$CROSS_PREFIX/opt/alpine-make-*" >/dev/null; then
      local backup
      backup="${CROSS_PREFIX}.source-build-backup-$(date +%Y%m%d-%H%M%S)"
      warn "Moving previous source-built environment to $backup"
      sudo mv "$CROSS_PREFIX" "$backup"
    elif [[ -n "$(find "$CROSS_PREFIX" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
      die "$CROSS_PREFIX exists but is not cross.sh-managed"
    fi
  fi
  [[ ! -L "$CROSS_ETC" ]] || die "refusing symlinked Cross etc directory: $CROSS_ETC"
  [[ ! -L "$CROSS_LOG" ]] || die "refusing symlinked Cross log directory: $CROSS_LOG"
  [[ ! -L "$CROSS_MARKER" ]] || die "refusing symlinked Cross marker: $CROSS_MARKER"
  [[ ! -L "$CROSS_COMPLETE" ]] || die "refusing symlinked completion marker: $CROSS_COMPLETE"
  sudo mkdir -p "$CROSS_PREFIX" "$CROSS_ROOT" "$CROSS_BIN" "$CROSS_CACHE" \
    "$CROSS_ETC" "$CROSS_RUN" "$CROSS_LOG" "$CROSS_WORK"
  # Keep the prefix and etc directory root-owned because the boot job follows
  # paths through them as root. User-writable working directories remain below.
  sudo chown root:root "$CROSS_PREFIX" "$CROSS_ETC" "$CROSS_LOG"
  sudo chmod 0755 "$CROSS_PREFIX" "$CROSS_ETC" "$CROSS_LOG"
  sudo chown "$(id -u):$(id -g)" "$CROSS_BIN" "$CROSS_CACHE" \
    "$CROSS_RUN" "$CROSS_WORK"
  printf '%s\n' "$SCRIPT_VERSION" | sudo tee "$CROSS_MARKER" >/dev/null
  sudo chown root:root "$CROSS_MARKER"
  sudo chmod 0644 "$CROSS_MARKER"
}

quiesce_existing_service() {
  if [[ -x "$CROSS_BIN/cross-service" && -r "$CROSS_ETC/cross.conf" ]]; then
    info "Stopping existing cross service for maintenance"
    if "$CROSS_BIN/cross-service" status >/dev/null 2>&1; then
      SERVICE_WAS_RUNNING=1
    fi
    "$CROSS_BIN/cross-service" stop
  fi
}

rootfs_is_resumable() {
  [[ -f "$CROSS_ROOT/lib/apk/db/installed" ]] \
    && [[ -x "$CROSS_ROOT/bin/busybox" ]] \
    && { [[ -x "$APK_COMPAT_BIN" ]] || [[ -x "$CROSS_ROOT/sbin/apk.static" ]] \
      || [[ -x "$CROSS_ROOT/sbin/apk" ]]; } \
    && [[ -d "$CROSS_ROOT/etc/apk" ]]
}

# Never recursively delete a rootfs with lingering bind mounts (especially HOME).
assert_rootfs_unmounted_before_removal() {
  local mounted=""
  mounted="$(awk -v p="$CROSS_ROOT" '$2 == p || index($2, p "/") == 1 {print $2}' /proc/mounts)"
  [[ -z "$mounted" ]] || die "Refusing to remove mounted rootfs; unmount first:\n$mounted"
}

download_and_extract_rootfs() {
  local base archive expected actual version_file recovery installed_release
  base="https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/releases/${ALPINE_ARCH}"
  archive="$CROSS_CACHE/alpine-minirootfs-${ALPINE_VERSION}-${ALPINE_ARCH}.tar.gz"
  version_file="$CROSS_ROOT/etc/alpine-release"
  if rootfs_is_resumable; then
    installed_release="$(cat "$version_file" 2>/dev/null || true)"
    [[ "${installed_release%.*}" == "${ALPINE_VERSION%.*}" ]] \
      || die "automatic Alpine branch migration from ${installed_release:-unknown} to $ALPINE_VERSION is unsupported; rootfs was left unchanged"
    info "Preserving installed Alpine rootfs ($installed_release); package upgrade is in-place"
    return 0
  fi
  if [[ -f "$version_file" ]]; then
    if [[ -f "$CROSS_COMPLETE" ]]; then
      warn "Completion marker found, but required Alpine commands are missing"
    else
      warn "Incomplete Alpine rootfs found"
    fi
    recovery="$CROSS_PREFIX/recovery/alpine-incomplete-$(date +%Y%m%d-%H%M%S)"
    warn "Moving incomplete Alpine rootfs to $recovery"
    assert_rootfs_unmounted_before_removal
    sudo mkdir -p "$CROSS_PREFIX/recovery"
    sudo mv -- "$CROSS_ROOT" "$recovery"
  fi
  fetch "$base/${archive##*/}" "$archive"
  case "$ALPINE_ARCH" in
    x86_64) expected="$ALPINE_MINIROOTFS_SHA256_X86_64" ;;
    aarch64) expected="$ALPINE_MINIROOTFS_SHA256_AARCH64" ;;
    *) die "no pinned Alpine minirootfs digest for $ALPINE_ARCH" ;;
  esac
  actual="$(sha256_file "$archive")"
  [[ "${actual,,}" == "${expected,,}" ]] || { rm -f "$archive"; die "pinned Alpine minirootfs SHA-256 mismatch"; }
  assert_rootfs_unmounted_before_removal
  info "Extracting Alpine minirootfs $ALPINE_VERSION"
  sudo rm -f "$CROSS_COMPLETE"
  sudo mkdir -p "$CROSS_ROOT"
  sudo tar -xzf "$archive" -C "$CROSS_ROOT"
  sudo chown root:root "$CROSS_ROOT"
}

configure_rootfs() {
  info "Configuring Alpine repositories"
  local repository repositories_file="$CROSS_ROOT/etc/apk/repositories"
  local -a managed_repositories=(
    "https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/main"
    "https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/community"
  )
  sudo mkdir -p "$CROSS_ROOT/etc/apk" "$CROSS_ROOT/etc/ssl/certs"
  if [[ -f "$CROSS_COMPLETE" && -s "$repositories_file" ]]; then
    for repository in "${managed_repositories[@]}"; do
      sudo grep -Fqx "$repository" "$repositories_file" \
        || printf '%s\n' "$repository" | sudo tee -a "$repositories_file" >/dev/null
    done
  else
    printf '%s\n' "${managed_repositories[@]}" | sudo tee "$repositories_file" >/dev/null
  fi
  sync_host_dns
  if [[ -f /etc/hosts ]]; then sudo cp -L -f /etc/hosts "$CROSS_ROOT/etc/hosts"; fi
  mount_bind /dev "$CROSS_ROOT/dev" 1
  mount_proc "$CROSS_ROOT/proc"
  mount_bind /sys "$CROSS_ROOT/sys" 1
  sudo mount -o remount,bind,ro,nosuid,nodev,noexec "$CROSS_ROOT/sys" \
    || warn "could not make Alpine /sys view read-only"
  sudo mkdir -p "$CROSS_ROOT/run"
  ensure_chroot_exec
  ensure_file_backed_package_scripts
  bootstrap_apk_v2_runner
}

apk_chroot() { sudo "$CHROOT_BIN" "$CROSS_ROOT" "$APK_COMPAT_CHROOT" --progress "$@"; }

format_download_size() {
  local bytes="$1"
  if (( bytes >= 1073741824 )); then
    printf '%d.%d GiB' "$((bytes / 1073741824))" "$(((bytes % 1073741824) * 10 / 1073741824))"
  elif (( bytes >= 1048576 )); then
    printf '%d.%d MiB' "$((bytes / 1048576))" "$(((bytes % 1048576) * 10 / 1048576))"
  elif (( bytes >= 1024 )); then
    printf '%d.%d KiB' "$((bytes / 1024))" "$(((bytes % 1024) * 10 / 1024))"
  else
    printf '%d B' "$bytes"
  fi
}

# Each entry is pid|sequence|filename|progress-file|partial-file. curl and wget
# write their own meter into separate files, and this function combines those
# meters into stable terminal rows so parallel downloads never interleave.
wait_for_apk_download_batch() {
  local total="$1"
  shift
  local entry pid sequence name meter partial raw percent percent_value
  local bytes size line progress_bar filled empty
  local active tick=0 rendered=0 tty_columns=80 batch_status=0 result
  local -a entries=("$@") results=()

  if [[ -w /dev/tty ]]; then
    tty_columns="$(stty size </dev/tty 2>/dev/null | awk '{print $2}')"
    [[ "$tty_columns" =~ ^[0-9]+$ ]] && (( tty_columns > 0 )) || tty_columns=80
  fi

  while :; do
    active=0
    for entry in "${entries[@]}"; do
      IFS='|' read -r pid sequence name meter partial <<<"$entry"
      if kill -0 "$pid" 2>/dev/null; then
        active=1
        break
      fi
    done

    [[ -w /dev/tty ]] || { (( active )) && sleep 0.25; (( active )) && continue; break; }
    if (( rendered )); then
      printf '\033[%dA' "${#entries[@]}" >/dev/tty
    fi
    for entry in "${entries[@]}"; do
      IFS='|' read -r pid sequence name meter partial <<<"$entry"
      raw=""
      [[ -f "$meter" ]] && raw="$(awk 'BEGIN { RS="[\\r\\n]" } NF { line=$0 } END { print line }' "$meter")"
      percent=""
      if [[ "$raw" =~ ([0-9]{1,3}([.][0-9]+)?)% ]]; then
        percent="${BASH_REMATCH[1]}%"
        percent_value="${BASH_REMATCH[1]%%.*}"
        percent_value=$((10#$percent_value))
      fi
      bytes=0
      if [[ -f "$partial" ]]; then
        bytes="$(wc -c <"$partial")"
      elif [[ -f "${partial%.part}" ]]; then
        bytes="$(wc -c <"${partial%.part}")"
      fi
      bytes="${bytes//[[:space:]]/}"
      [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
      size="$(format_download_size "$bytes")"
      if ! kill -0 "$pid" 2>/dev/null; then
        line="[$sequence/$total] [ finished ] $name ($size)"
      elif [[ -n "$percent" ]]; then
        (( percent_value > 100 )) && percent_value=100
        filled=$((percent_value / 10))
        empty=$((10 - filled))
        printf -v progress_bar '%*s' "$filled" ''
        progress_bar="${progress_bar// /#}"
        printf -v result '%*s' "$empty" ''
        result="${result// /-}"
        printf -v line '[%s/%s] [%s%s] %5s %s (%s)' \
          "$sequence" "$total" "$progress_bar" "$result" "$percent" "$name" "$size"
      else
        case $((tick % 4)) in
          0) result='|' ;; 1) result='/' ;; 2) result='-' ;; *) result='\' ;;
        esac
        line="[$sequence/$total] [    $result    ] $name ($size)"
      fi
      printf '\r\033[2K%.*s\n' "$tty_columns" "$line" >/dev/tty
    done
    rendered=1
    (( active )) || break
    ((tick += 1))
    sleep 0.25
  done

  for entry in "${entries[@]}"; do
    IFS='|' read -r pid sequence name meter partial <<<"$entry"
    if wait "$pid"; then
      results+=(0)
    else
      results+=(1)
      batch_status=1
    fi
  done

  if [[ -w /dev/tty ]]; then
    (( rendered )) && printf '\033[%dA' "${#entries[@]}" >/dev/tty
    local index=0
    for entry in "${entries[@]}"; do
      IFS='|' read -r pid sequence name meter partial <<<"$entry"
      bytes=0
      if [[ -f "${partial%.part}" ]]; then
        bytes="$(wc -c <"${partial%.part}")"
      elif [[ -f "$partial" ]]; then
        bytes="$(wc -c <"$partial")"
      fi
      bytes="${bytes//[[:space:]]/}"
      [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
      size="$(format_download_size "$bytes")"
      if (( results[index] == 0 )); then
        line="[$sequence/$total] [  100%   ] $name ($size)"
      else
        line="[$sequence/$total] [ FAILED  ] $name"
      fi
      printf '\r\033[2K%.*s\n' "$tty_columns" "$line" >/dev/tty
      ((index += 1))
    done
  fi

  if (( batch_status != 0 )); then
    index=0
    for entry in "${entries[@]}"; do
      IFS='|' read -r pid sequence name meter partial <<<"$entry"
      if (( results[index] == 0 )); then
        ((index += 1))
        continue
      fi
      if [[ -s "$meter" ]]; then
        printf 'Download output for %s:\n' "$name" >&2
        tr '\r' '\n' <"$meter" | tail -n 4 >&2
      fi
      ((index += 1))
    done
  fi
  return "$batch_status"
}

download_initial_packages() {
  local package_dir="$CROSS_ROOT/tmp/cross-initial-apks"
  local url_file="$package_dir/urls"
  local world_backup="$CROSS_ROOT/etc/apk/world.cross-before-initial-download"
  local url out meter sequence=0 status=0
  local -a urls=() batch=() packages=()

  info "Downloading initial Alpine packages (${INITIAL_DOWNLOAD_JOBS} parallel jobs)"
  sudo mkdir -p "$package_dir"
  sudo chown "$(id -u):$(id -g)" "$package_dir"

  # apk resolves the exact signed package set; the host downloader then fetches
  # that set concurrently. apk.static verifies every local package while adding
  # it below, so parallelism does not weaken Alpine's signature checks.
  apk_chroot fetch --recursive --simulate --url "$@" > "$url_file"
  mapfile -t urls < <(awk '/^https:\/\// && !seen[$0]++' "$url_file")
  ((${#urls[@]} > 0)) || die "apk returned no initial package URLs"

  for url in "${urls[@]}"; do
    ((sequence += 1))
    out="$package_dir/${url%%\?*}"
    out="$package_dir/${out##*/}"
    meter="$package_dir/.progress-$sequence"
    fetch "$url" "$out" "$meter" &
    batch+=("$!|$sequence|${out##*/}|$meter|$out.part")
    if ((${#batch[@]} == INITIAL_DOWNLOAD_JOBS)); then
      wait_for_apk_download_batch "${#urls[@]}" "${batch[@]}" || status=1
      batch=()
    fi
  done
  if ((${#batch[@]} > 0)); then
    wait_for_apk_download_batch "${#urls[@]}" "${batch[@]}" || status=1
  fi
  ((status == 0)) || die "one or more initial package downloads failed"

  for out in "$package_dir"/*.apk; do
    [[ -s "$out" ]] || die "initial package download set is incomplete"
    packages+=("/tmp/cross-initial-apks/${out##*/}")
  done

  # Adding local files would otherwise put every transitive dependency in
  # /etc/apk/world. Restore the pre-install world, then record only the packages
  # requested by Cross; the second add is offline because everything is present.
  sudo cp -f "$CROSS_ROOT/etc/apk/world" "$world_backup"
  if ! apk_chroot add --no-cache "${packages[@]}"; then
    sudo cp -f "$world_backup" "$CROSS_ROOT/etc/apk/world"
    sudo rm -rf "$package_dir"
    return 1
  fi
  sudo cp -f "$world_backup" "$CROSS_ROOT/etc/apk/world"
  apk_chroot --no-network add --no-cache "$@"
  sudo rm -f "$world_backup"
  sudo rm -rf "$package_dir"
}

install_alpine_packages() {
  info "Installing signed Alpine development packages"
  apk_chroot update
  local required=(
    bash ca-certificates coreutils findutils diffutils grep sed gawk python3
    tar gzip bzip2 xz zstd file patch nano vim ffmpeg
    git git-init-template curl openssh-client openssh-server
    alpine-sdk build-base linux-headers pkgconf cmake samurai meson autoconf automake libtool
    openssl-dev zlib-dev bzip2-dev xz-dev libffi-dev ncurses-dev readline-dev
    sqlite-dev libxml2-dev libxslt-dev libarchive-dev libssh2-dev libuv-dev
    rust cargo rustfmt rust-clippy rustup nodejs npm sudo su-exec dbus xdg-utils
    openrc tzdata logrotate gnupg debian-archive-keyring
  )
  if (( INSTALL_XPRA_CROSS )); then
    required+=(
      xpra xpra-webclient py3-gst gstreamer gst-plugins-base gst-plugins-good
      xkeyboard-config xauth pulseaudio pulseaudio-utils dbus-x11
      shared-mime-info vlc vlc-qt xterm font-dejavu
    )
  fi
  # This is the supported Alpine branch migration path. The rollback snapshot
  # restores the old rootfs if the package transaction or later validation fails.
  apk_chroot upgrade --available --no-cache
  if [[ -f "$CROSS_COMPLETE" ]]; then
    apk_chroot add --no-cache "${required[@]}"
  else
    download_initial_packages "${required[@]}"
  fi
  # Repair package scripts left failed by releases where apk-tools-static was
  # accidentally upgraded to v3 before these packages were installed.
  apk_chroot fix --no-cache pinentry openrc
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/sbin/update-ca-certificates || true
  sudo mkdir -p "$CROSS_ROOT/usr/local/bin"
  sudo ln -sfn /usr/bin/rustup-init "$CROSS_ROOT/usr/local/bin/rustup"
}

# Read an optional package record from a Debian Packages.xz index inside Alpine,
# where Python and xz are guaranteed to exist after install_alpine_packages.
read_debian_package_metadata() {
  local index_path="$1" package="$2" architecture="$3"
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/bin/python3 - \
    "$index_path" "$package" "$architecture" <<'PYTHON_DEBIAN_METADATA'
import lzma
import re
import sys

index_path, wanted_package, wanted_architecture = sys.argv[1:]
matches = []
fields = {}

def finish_record():
    if (fields.get("Package") == wanted_package and
            fields.get("Architecture") == wanted_architecture):
        matches.append(fields.copy())

with lzma.open(index_path, mode="rt", encoding="utf-8") as stream:
    for raw_line in stream:
        line = raw_line.rstrip("\n")
        if not line:
            finish_record()
            fields.clear()
            continue
        if line[0].isspace():
            continue
        key, separator, value = line.partition(":")
        if separator:
            fields[key] = value.lstrip()
finish_record()

if not matches:
    sys.exit(0)
if len(matches) != 1:
    raise SystemExit(
        f"expected one {wanted_package}:{wanted_architecture} record, "
        f"found {len(matches)}"
    )

record = matches[0]
required = ("Version", "Filename", "SHA256")
missing = [field for field in required if not record.get(field)]
if missing:
    raise SystemExit(f"{wanted_package} metadata lacks: {', '.join(missing)}")
if not re.fullmatch(r"[0-9a-fA-F]{64}", record["SHA256"]):
    raise SystemExit(f"invalid SHA256 for {wanted_package}")
if not record["Filename"].startswith("pool/") or ".." in record["Filename"].split("/"):
    raise SystemExit(f"unsafe Filename for {wanted_package}")

print("\t".join(record[field] for field in required))
PYTHON_DEBIAN_METADATA
}

# Install the newest available glibc from Debian experimental or unstable alongside
# Alpine's musl. The multiarch library directory does not overlap Alpine's
# native /usr/lib, so musl remains the system libc while glibc-linked binaries
# get a real loader. Package checksums come from a freshly downloaded Debian
# package index and are checked before extraction.
install_glibc_runtime() {
  local deb_arch multiarch loader suite
  local packages_index package_dir index_chroot inrelease inrelease_chroot
  local index_relative expected_index_sha actual_index_sha keyring
  local runtime_metadata gconv_metadata runtime_version gconv_version
  local runtime_filename gconv_filename runtime_sha256 gconv_sha256
  local runtime_deb gconv_deb actual glibc_report

  GLIBC_DEBIAN_SUITE=""

  case "$ALPINE_ARCH" in
    x86_64)
      deb_arch="amd64"
      multiarch="x86_64-linux-gnu"
      loader="/lib64/ld-linux-x86-64.so.2"
      ;;
    aarch64)
      deb_arch="arm64"
      multiarch="aarch64-linux-gnu"
      loader="/lib/ld-linux-aarch64.so.1"
      ;;
    *) die "glibc runtime is unavailable for Alpine architecture: $ALPINE_ARCH" ;;
  esac

  package_dir="$CROSS_ROOT/tmp/cross-glibc-packages"
  index_chroot="/tmp/cross-glibc-packages/Packages.xz"
  inrelease_chroot="/tmp/cross-glibc-packages/InRelease"
  index_relative="main/binary-${deb_arch}/Packages.xz"
  sudo rm -rf "$package_dir"
  sudo mkdir -p "$package_dir"
  keyring="/usr/share/keyrings/debian-archive-keyring.gpg"
  [[ -f "$CROSS_ROOT$keyring" ]] || die "Debian archive keyring is unavailable"
  for suite in experimental unstable; do
    info "Resolving the Debian ${suite} GNU libc runtime for ${deb_arch}"
    inrelease="$CROSS_CACHE/debian-${suite}-InRelease"
    packages_index="$CROSS_CACHE/debian-${suite}-${deb_arch}-Packages.xz"
    rm -f "$inrelease" "$packages_index"
    fetch "https://deb.debian.org/debian/dists/${suite}/InRelease" "$inrelease"
    fetch "https://deb.debian.org/debian/dists/${suite}/main/binary-${deb_arch}/Packages.xz" \
      "$packages_index"
    sudo cp -f "$packages_index" "$CROSS_ROOT$index_chroot"
    sudo cp -f "$inrelease" "$CROSS_ROOT$inrelease_chroot"

    sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/bin/gpgv \
      --keyring "$keyring" "$inrelease_chroot" >/dev/null \
      || die "Debian ${suite} InRelease signature verification failed"
    expected_index_sha="$(awk -v wanted="$index_relative" '
      $1 == "SHA256:" { section=1; next }
      section && /^[A-Z][A-Za-z0-9-]*:/ { section=0 }
      section && $3 == wanted { print $1; exit }
    ' "$inrelease")"
    [[ "$expected_index_sha" =~ ^[0-9a-fA-F]{64}$ ]] \
      || die "signed Debian ${suite} InRelease does not describe $index_relative"
    actual_index_sha="$(sha256_file "$packages_index")"
    [[ "${actual_index_sha,,}" == "${expected_index_sha,,}" ]] \
      || die "Debian ${suite} Packages.xz does not match signed InRelease"

    runtime_metadata="$(read_debian_package_metadata \
      "$index_chroot" libc6 "$deb_arch")"
    gconv_metadata="$(read_debian_package_metadata \
      "$index_chroot" libc-gconv-modules-extra "$deb_arch")"
    if [[ -n "$runtime_metadata" && -n "$gconv_metadata" ]]; then
      GLIBC_DEBIAN_SUITE="$suite"
      break
    fi
    warn "Debian ${suite} lacks a complete glibc runtime pair for ${deb_arch}; trying the next suite"
  done
  [[ -n "$GLIBC_DEBIAN_SUITE" ]] \
    || die "no complete Debian glibc runtime pair found for ${deb_arch}"
  IFS=$'\t' read -r runtime_version runtime_filename runtime_sha256 \
    <<<"$runtime_metadata"
  IFS=$'\t' read -r gconv_version gconv_filename gconv_sha256 \
    <<<"$gconv_metadata"
  [[ "$runtime_version" == "$gconv_version" ]] \
    || die "Debian glibc package versions do not match: libc6=$runtime_version, gconv=$gconv_version"

  GLIBC_DEBIAN_VERSION="$runtime_version"
  GLIBC_VERSION="${GLIBC_DEBIAN_VERSION#*:}"
  GLIBC_VERSION="${GLIBC_VERSION%%-*}"
  [[ "$GLIBC_VERSION" =~ ^[0-9]+\.[0-9]+([.][0-9]+)?$ ]] \
    || die "unexpected Debian glibc version: $GLIBC_DEBIAN_VERSION"
  info "Installing limited GNU libc runtime ${GLIBC_VERSION} (${GLIBC_DEBIAN_VERSION}) for ${deb_arch}"
  runtime_deb="$CROSS_CACHE/${runtime_filename##*/}"
  gconv_deb="$CROSS_CACHE/${gconv_filename##*/}"
  fetch "https://deb.debian.org/debian/${runtime_filename}" "$runtime_deb"
  fetch "https://deb.debian.org/debian/${gconv_filename}" "$gconv_deb"

  actual="$(sha256_file "$runtime_deb")"
  if [[ "${actual,,}" != "$runtime_sha256" ]]; then
    rm -f "$runtime_deb"
    die "SHA-256 mismatch for Debian libc6 ${GLIBC_DEBIAN_VERSION} (${deb_arch})"
  fi
  actual="$(sha256_file "$gconv_deb")"
  if [[ "${actual,,}" != "$gconv_sha256" ]]; then
    rm -f "$gconv_deb"
    die "SHA-256 mismatch for Debian libc-gconv-modules-extra ${GLIBC_DEBIAN_VERSION} (${deb_arch})"
  fi

  # Remove the former emulation layer before replacing its ELF-loader path.
  if apk_chroot info --exists gcompat >/dev/null 2>&1; then
    apk_chroot del gcompat
  fi
  sudo rm -f "$CROSS_ROOT/usr/local/lib/cross-gcompat-resolver.so"

  sudo cp -f "$runtime_deb" "$package_dir/libc6.deb"
  sudo cp -f "$gconv_deb" "$package_dir/gconv.deb"
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /bin/bash -c '
    set -Eeuo pipefail
    multiarch="$1"
    ar_bin="$(command -v ar)"
    tar_bin="$(command -v tar)"
    for package in /tmp/cross-glibc-packages/libc6.deb \
                   /tmp/cross-glibc-packages/gconv.deb; do
      data_member=""
      while IFS= read -r member; do
        case "$member" in
          data.tar.xz|data.tar.gz|data.tar.bz2|data.tar.zst)
            data_member="$member"
            ;;
        esac
      done < <("$ar_bin" t "$package")
      case "$data_member" in
        data.tar.xz)  decompressor="$(command -v xz)" ;;
        data.tar.gz)  decompressor="$(command -v gzip)" ;;
        data.tar.bz2) decompressor="$(command -v bzip2)" ;;
        data.tar.zst) decompressor="$(command -v zstd)" ;;
        *) echo "unsupported Debian data archive in $package" >&2; exit 1 ;;
      esac
      "$ar_bin" p "$package" "$data_member" \
        | "$decompressor" -dc \
        | "$tar_bin" -xf - -C / \
            "./usr/lib/$multiarch" "./usr/share/doc"
    done
  ' cross-glibc-install "$multiarch"
  sudo rm -rf "$package_dir"

  sudo mkdir -p "$(dirname "$CROSS_ROOT$loader")"
  sudo ln -sfn "/usr/lib/${multiarch}/${loader##*/}" "$CROSS_ROOT$loader"
  printf '%s\n' "$GLIBC_DEBIAN_VERSION" \
    | sudo tee "$CROSS_ROOT/usr/lib/$multiarch/.cross-glibc-version" >/dev/null
  sudo chown root:root "$CROSS_ROOT/usr/lib/$multiarch/.cross-glibc-version"
  sudo chmod 0644 "$CROSS_ROOT/usr/lib/$multiarch/.cross-glibc-version"

  glibc_report="$(sudo "$CHROOT_BIN" "$CROSS_ROOT" "$loader" \
    --library-path "/usr/lib/$multiarch" "/usr/lib/$multiarch/libc.so.6")"
  [[ "$glibc_report" == *"stable release version $GLIBC_VERSION"* ]] \
    || die "GNU libc ${GLIBC_VERSION} runtime validation failed"
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/bin/nm -D \
    "/usr/lib/$multiarch/libc.so.6" \
    | grep -E '[[:space:]]__res_init@@GLIBC_' >/dev/null \
    || die "GNU libc ${GLIBC_VERSION} does not export __res_init"
}

configure_base_runtime() {
  info "Configuring locale, timezone, and OpenRC compatibility"
  if [[ -e /etc/localtime ]]; then
    sudo cp -L -f -- /etc/localtime "$CROSS_ROOT/etc/localtime"
    sudo chown root:root "$CROSS_ROOT/etc/localtime"
    sudo chmod 0644 "$CROSS_ROOT/etc/localtime"
  fi
  if [[ -r /etc/timezone ]]; then
    sudo cp -L -f -- /etc/timezone "$CROSS_ROOT/etc/timezone"
    sudo chown root:root "$CROSS_ROOT/etc/timezone"
    sudo chmod 0644 "$CROSS_ROOT/etc/timezone"
  fi
  sudo mkdir -p "$CROSS_ROOT/etc/profile.d"
  cat <<'PROFILE' | sudo tee "$CROSS_ROOT/etc/profile.d/cross-runtime.sh" >/dev/null
# Cross deliberately defaults to a portable UTF-8 locale. Users may override it.
: "${LANG:=C.UTF-8}"
export LANG
PROFILE
  sudo chown root:root "$CROSS_ROOT/etc/profile.d/cross-runtime.sh"
  sudo chmod 0644 "$CROSS_ROOT/etc/profile.d/cross-runtime.sh"
}

configure_chronos_user() {
  info "Configuring chronos identity inside Alpine"
  local uid gid group host_home shadow_tmp
  uid="$(id -u)"; gid="$(id -g)"; host_home="${HOME:-/home/chronos/user}"
  sudo mkdir -p "$CROSS_ROOT$host_home"
  if ! sudo grep -q '^chronos:' "$CROSS_ROOT/etc/passwd"; then
    group="$(sudo awk -F: -v gid="$gid" '$3 == gid {print $1; exit}' "$CROSS_ROOT/etc/group")"
    if [[ -z "$group" ]]; then
      sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/sbin/addgroup -g "$gid" chronos
      group="chronos"
    fi
    sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/sbin/adduser \
      -D -u "$uid" -G "$group" -h "$host_home" -s /bin/bash chronos
  fi
  shadow_tmp="$(mktemp)"
  # shellcheck disable=SC2024 # sudo is needed for the input; output is a user-owned temporary file.
  sudo awk -F: 'BEGIN {OFS=FS} $1 == "chronos" {$2="x"} {print}' \
    "$CROSS_ROOT/etc/shadow" > "$shadow_tmp"
  sudo install -o root -g root -m 0600 "$shadow_tmp" "$CROSS_ROOT/etc/shadow"
  rm -f "$shadow_tmp"
}

configure_cross_sudo() {
  info "Configuring passwordless sudo inside Alpine"
  if ! sudo grep -q '^wheel:' "$CROSS_ROOT/etc/group"; then
    sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/sbin/addgroup -S wheel
  fi
  if ! sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/bin/id -nG chronos \
      | tr ' ' '\n' | grep -qx wheel; then
    sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/sbin/addgroup chronos wheel
  fi
  sudo mkdir -p "$CROSS_ROOT/etc/sudoers.d"
  cat <<'SUDOERS' | sudo tee "$CROSS_ROOT/etc/sudoers.d/cross-chronos" >/dev/null
Defaults:chronos secure_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
Defaults:chronos env_keep += "TERM LANG LC_ALL LC_CTYPE CROSS_WORK SSL_CERT_FILE GIT_SSL_CAINFO"
chronos ALL=(ALL:ALL) NOPASSWD: ALL
SUDOERS
  sudo chown root:root "$CROSS_ROOT/etc/sudoers.d/cross-chronos"
  sudo chmod 0440 "$CROSS_ROOT/etc/sudoers.d/cross-chronos"
  [[ -u "$CROSS_ROOT/usr/bin/sudo" ]] || die "Alpine sudo not setuid root"
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/sbin/visudo -cf /etc/sudoers >/dev/null
}

remove_legacy_gui_components() {
  info "Removing legacy GUI components"
  local package
  local -a installed=()
  local -a legacy_packages=(
    xpra xpra-webclient py3-gst gstreamer gst-plugins-base gst-plugins-good
    xkeyboard-config xauth pulseaudio pulseaudio-utils dbus-x11
    shared-mime-info vlc vlc-qt gimp xterm pcmanfm gvfs mousepad ristretto
    mupdf-x11 font-dejavu
  )
  if (( INSTALL_XPRA_CROSS )); then
    # Retire packages that belonged only to the removed browser-desktop stack;
    # keep the Xpra HTML5/VLC set requested above.
    legacy_packages=(gimp pcmanfm gvfs mousepad ristretto mupdf-x11)
  fi
  for package in "${legacy_packages[@]}"; do
    if apk_chroot info -e "$package" >/dev/null 2>&1; then
      installed+=("$package")
    fi
  done
  if (( ${#installed[@]} > 0 )); then
    apk_chroot del --purge "${installed[@]}"
  fi

  sudo rm -rf "$CROSS_ROOT/usr/local/share/cross-desktop" \
    "$CROSS_ROOT/tmp/.X11-unix"
  sudo rm -f \
    "$CROSS_ROOT/usr/local/libexec/cross-desktop" \
    "$CROSS_ROOT/usr/local/libexec/cross-desktop-router" \
    "$CROSS_ROOT/usr/local/libexec/cross-gimp" \
    "$CROSS_ROOT/usr/local/libexec/cross-vlc" \
    "$CROSS_ROOT/usr/local/libexec/cross-open-file" \
    "$CROSS_ROOT/usr/local/libexec/cross-open-target" \
    "$CROSS_ROOT/usr/local/libexec/cross-run-app" \
    "$CROSS_ROOT/usr/local/libexec/cross-x11-proxy" \
    "$CROSS_ROOT/usr/local/src/cross/cross-x11-proxy.c" \
    "$CROSS_ROOT/usr/local/bin/cross_desktop" \
    "$CROSS_ETC/desktop.uuid"
  sudo rmdir "$CROSS_ROOT/usr/local/src/cross" 2>/dev/null || true
  rm -rf "${HOME:-/home/chronos/user}/.local/state/cross-desktop"
  rm -f "$CROSS_BIN/cross-gui" "$CROSS_BIN/cross-open-url" \
    "$CROSS_BIN/cross_desktop" "$CROSS_BIN/cross-desktop" \
    "$CROSS_BIN/vlc" "$CROSS_BIN/gimp" "$CROSS_BIN/open"
}

configure_xpra_cross() {
  if (( INSTALL_XPRA_CROSS )); then
    info "Configuring optional xpra-cross integration"
    sudo mkdir -p "$CROSS_ROOT/tmp/.X11-unix"
    sudo chown root:root "$CROSS_ROOT/tmp/.X11-unix"
    sudo chmod 1777 "$CROSS_ROOT/tmp/.X11-unix"
    printf '%s\n' "$SCRIPT_VERSION" | sudo tee \
      "$CROSS_ROOT/etc/cross-xpra-enabled" >/dev/null
    sudo chown root:root "$CROSS_ROOT/etc/cross-xpra-enabled"
    sudo chmod 0644 "$CROSS_ROOT/etc/cross-xpra-enabled"
    cat <<'XPRA_CROSS_SERVER' | sudo tee "$CROSS_ROOT/usr/local/bin/xpra-cross" >/dev/null
#!/bin/bash
set -Eeuo pipefail

DISPLAY_NUMBER="${XPRA_CROSS_DISPLAY:-100}"
HTTP_PORT="${XPRA_CROSS_PORT:-32223}"
URL="http://127.0.0.1:$HTTP_PORT/"
STATE_DIR="$HOME/.local/state/xpra-cross"
RUNTIME_BASE="${XDG_RUNTIME_DIR:-/tmp/xpra-cross-$(id -u)}"
SOCKET_DIR="$RUNTIME_BASE/xpra-cross"
PID_FILE="$STATE_DIR/xpra.pid"
LOG_FILE="$STATE_DIR/xpra.log"

export XDG_RUNTIME_DIR="$RUNTIME_BASE"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
export QT_QPA_PLATFORM=xcb
export GDK_BACKEND=x11
export SDL_VIDEODRIVER=x11
export QT_X11_NO_MITSHM=1
export LIBGL_ALWAYS_SOFTWARE=1
unset LD_PRELOAD DISPLAY XAUTHORITY

info() { printf 'xpra-cross: %s\n' "$*"; }
warn() { printf 'xpra-cross: WARN: %s\n' "$*" >&2; }
die()  { printf 'xpra-cross: ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
usage: xpra-cross {start|stop|restart|status|url|log [lines]} [XPRA_OPTION ...]

Examples:
  xpra-cross start --start=vlc
  xpra-cross restart --start=xterm
  xpra-cross url
  xpra-cross log 120

The HTML5 session listens only on 127.0.0.1 and opens in the ChromeOS browser.
XPRA_CROSS_PORT and XPRA_CROSS_DISPLAY override the default port and display.
USAGE
}

validate_settings() {
  [[ "$DISPLAY_NUMBER" =~ ^[0-9]+$ ]] \
    || die "XPRA_CROSS_DISPLAY must be a non-negative integer"
  [[ "$HTTP_PORT" =~ ^[0-9]+$ ]] \
    && (( HTTP_PORT >= 1024 && HTTP_PORT <= 65535 )) \
    || die "XPRA_CROSS_PORT must be 1024..65535"
}

prepare() {
  mkdir -p "$STATE_DIR" "$SOCKET_DIR" "$XDG_CONFIG_HOME" \
    "$XDG_CACHE_HOME" "$XDG_DATA_HOME"
  chmod 0700 "$STATE_DIR" "$SOCKET_DIR"
}

validate_start_options() {
  local option
  for option in "$@"; do
    case "$option" in
      --bind*|--*-auth*|--auth*|--html*|--socket-dir*|--socket-dirs*|\
      --pidfile*|--log-dir*|--log-file*|--daemon*)
        die "Xpra option is managed by xpra-cross: $option"
        ;;
    esac
  done
}

valid_pid() {
  local pid state command_line
  [[ -r "$PID_FILE" ]] || return 1
  read -r pid < "$PID_FILE" || return 1
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  state="$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null || true)"
  [[ -n "$state" && "$state" != Z ]] || return 1
  command_line="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
  [[ "$command_line" == *xpra* ]] || return 1
  printf '%s\n' "$pid"
}

open_browser() {
  if ! /usr/local/bin/xdg-open "$URL"; then
    warn "ChromeOS did not open the browser; open $URL manually"
    return 1
  fi
}

wait_ready() {
  local attempt pid
  for ((attempt=1; attempt<=300; attempt++)); do
    if pid="$(valid_pid 2>/dev/null)" \
        && /usr/bin/curl --silent --fail --max-time 1 "$URL" >/dev/null; then
      info "running (pid $pid, $URL)"
      return 0
    fi
    sleep 0.1
  done
  [[ ! -r "$LOG_FILE" ]] || tail -n 100 "$LOG_FILE" >&2
  die "Xpra HTML5 session did not become ready on $URL"
}

start_session() {
  local pid
  validate_start_options "$@"
  prepare
  if pid="$(valid_pid 2>/dev/null)"; then
    info "already running (pid $pid, $URL)"
    open_browser || true
    return 0
  fi
  rm -f "$PID_FILE"
  [[ -x /usr/bin/xpra ]] || die "Xpra is not installed; rerun cross.sh and select xpra-cross"
  [[ -f /usr/share/xpra/www/index.html ]] \
    || die "Xpra HTML5 client is missing; rerun cross.sh and select xpra-cross"
  info "starting display :$DISPLAY_NUMBER on $URL"
  PULSE_RUNTIME_PATH="$SOCKET_DIR/pulse" \
    /usr/bin/xpra start ":$DISPLAY_NUMBER" \
      --daemon=yes \
      --bind-tcp="127.0.0.1:$HTTP_PORT" \
      --tcp-auth=none \
      --html=/usr/share/xpra/www \
      --socket-dir="$SOCKET_DIR" \
      --socket-dirs="$SOCKET_DIR" \
      --pidfile="$PID_FILE" \
      --log-dir="$STATE_DIR" \
      --log-file=xpra.log \
      --session-name=xpra-cross \
      --mdns=no \
      --systemd-run=no \
      --ssh-upgrade=no \
      --opengl=no \
      --dbus=yes \
      --clipboard=yes \
      --file-transfer=yes \
      --open-files=no \
      --open-url=no \
      --printing=no \
      --webcam=no \
      --audio=yes \
      --pulseaudio=yes \
      --audio-source=pulse \
      --speaker=on \
      --microphone=disabled \
      --start-new-commands=yes \
      --resize-display=yes \
      --sharing=no \
      --exit-with-client=no \
      --exit-with-children=no \
      --terminate-children=yes \
      --notifications=yes \
      "$@"
  wait_ready
  open_browser || true
  printf '%s\n' "$URL"
}

stop_session() {
  local pid="" attempt
  prepare
  pid="$(valid_pid 2>/dev/null || true)"
  if [[ -z "$pid" ]]; then
    rm -f "$PID_FILE"
    info "stopped"
    return 0
  fi
  /usr/bin/xpra stop ":$DISPLAY_NUMBER" --socket-dir="$SOCKET_DIR" \
    >/dev/null 2>&1 || kill -TERM "$pid" 2>/dev/null || true
  for ((attempt=1; attempt<=100; attempt++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    warn "Xpra did not stop cleanly; terminating pid $pid"
    kill -KILL "$pid" 2>/dev/null || true
  fi
  rm -f "$PID_FILE"
  info "stopped"
}

status_session() {
  local pid
  if pid="$(valid_pid 2>/dev/null)"; then
    info "running (pid $pid, $URL)"
  else
    info "stopped"
    return 3
  fi
}

validate_settings
case "${1:-}" in
  start) shift; start_session "$@" ;;
  stop) shift; (( $# == 0 )) || die "stop does not accept Xpra options"; stop_session ;;
  restart) shift; stop_session; start_session "$@" ;;
  status) shift; (( $# == 0 )) || die "status does not accept arguments"; status_session ;;
  url) shift; (( $# == 0 )) || die "url does not accept arguments"; printf '%s\n' "$URL" ;;
  log)
    shift
    lines="${1:-80}"
    [[ "$lines" =~ ^[0-9]+$ ]] || die "log lines must be a non-negative integer"
    [[ -r "$LOG_FILE" ]] || die "log is not available: $LOG_FILE"
    tail -n "$lines" "$LOG_FILE"
    ;;
  -h|--help|help) usage ;;
  '') usage >&2; exit 2 ;;
  *) die "unknown command: $1" ;;
esac
XPRA_CROSS_SERVER
    sudo chown root:root "$CROSS_ROOT/usr/local/bin/xpra-cross"
    sudo chmod 0755 "$CROSS_ROOT/usr/local/bin/xpra-cross"
  else
    sudo rm -f "$CROSS_ROOT/etc/cross-xpra-enabled"
    sudo rm -f "$CROSS_ROOT/usr/local/bin/xpra-cross"
    rm -f "$CROSS_BIN/xpra-cross"
  fi
}

configure_xpra_keyboard_compat() {
  (( INSTALL_XPRA_CROSS )) || return 0
  info "Configuring Xpra 6.4 HTML5 keyboard compatibility"
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/bin/python3 - <<'PYTHON_XPRA_KEYBOARD'
from pathlib import Path

matches = list(Path("/usr/lib").glob(
    "python*/site-packages/xpra/x11/server/keyboard_config.py"
))
if len(matches) != 1:
    raise SystemExit(
        f"expected one Xpra keyboard_config.py, found {len(matches)}: {matches}"
    )

path = matches[0]
source = path.read_text(encoding="utf-8")
if "def map_all_keynames(self)" in source:
    raise SystemExit(0)

init_needle = "        self.keyval_mappings = {}\n\n        self.compute_modifiers(True)"
if source.count(init_needle) != 1:
    raise SystemExit("Xpra keyboard initializer has an unexpected layout")
source = source.replace(
    init_needle,
    "        self.keyval_mappings = {}\n\n"
    "        # Cross backport of Xpra aa0e76a for legacy HTML5 clients.\n"
    "        with xlog:\n"
    "            self.map_all_keynames()\n"
    "        self.compute_modifiers(True)",
)

legacy_call = "self.add_gtk_keynames()"
if source.count(legacy_call) != 3:
    raise SystemExit("Xpra keymap call sites have an unexpected layout")
source = source.replace(legacy_call, "self.map_all_keynames()")

method_needle = "    def add_gtk_keynames(self) -> None:\n"
if source.count(method_needle) != 1:
    raise SystemExit("Xpra keyboard helper insertion point was not found")
method = '''    def map_all_keynames(self) -> None:
        # Populate translations before legacy HTML5 clients send key events.
        keycode_to_keynames = get_keycode_mappings()
        default_for_keyname: dict[str, tuple[str | int, int]] = {}
        for keycode, keynames in keycode_to_keynames.items():
            for index, keyname in enumerate(keynames):
                self.keycode_translation[(keyname, index)] = keycode
                current = default_for_keyname.get(keyname)
                if current is None or current[1] > index:
                    default_for_keyname[keyname] = (keycode, index)
        for keyname, current in default_for_keyname.items():
            if not self.keycode_translation.get(keyname):
                self.keycode_translation[keyname] = current[0]

'''
source = source.replace(method_needle, method + method_needle)
compile(source, str(path), "exec")
path.write_text(source, encoding="utf-8")
PYTHON_XPRA_KEYBOARD
}

configure_xdg_open() {
  info "Configuring ChromeOS xdg-open bridge"
  sudo mkdir -p "$CROSS_ROOT/usr/local/bin"
  cat <<'XDG_OPEN' | sudo tee "$CROSS_ROOT/usr/local/bin/xdg-open" >/dev/null
#!/bin/sh
set -eu

real_xdg_open=/usr/bin/xdg-open

# Let the packaged xdg-open own its public help, manual, version, and syntax
# diagnostics. This keeps the bridge's CLI in step with Alpine's xdg-utils.
delegate_cli() {
  [ -x "$real_xdg_open" ] || {
    echo 'xdg-open: packaged xdg-open is unavailable' >&2
    exit 3
  }
  exec "$real_xdg_open" "$@"
}

for argument in "$@"; do
  case "$argument" in
    --help|--manual|--version) delegate_cli "$@" ;;
  esac
done

[ "$#" -eq 1 ] || delegate_cli "$@"
[ -n "$1" ] || delegate_cli "$@"
case "$1" in
  -*) delegate_cli "$@" ;;
esac

target=$1
file=
url=

if printf '%s\n' "$target" | grep -Eq '^[[:alpha:]][[:alpha:][:digit:]+.-]*:'; then
  case "$target" in
    file://*)
      [ -x /usr/bin/python3 ] || {
        echo 'xdg-open: python3 is unavailable' >&2
        exit 3
      }
      file=$(/usr/bin/python3 - "$target" <<'PYTHON_FILE_URL'
import socket
import sys
from urllib.parse import unquote, urlsplit

url = urlsplit(sys.argv[1])
if url.netloc in ("", "localhost", socket.gethostname()):
    path = url.path
else:
    path = url.netloc + url.path
print(unquote(path))
PYTHON_FILE_URL
      )
      ;;
    *) url=$target ;;
  esac
else
  file=$target
fi

if [ -n "$file" ]; then
  [ -e "$file" ] || {
    printf "xdg-open: file '%s' does not exist\n" "$file" >&2
    exit 2
  }
  [ -r "$file" ] || {
    printf "xdg-open: no permission to read file '%s'\n" "$file" >&2
    exit 5
  }
  [ -x /usr/bin/python3 ] || {
    echo 'xdg-open: python3 is unavailable' >&2
    exit 3
  }
  url=$(/usr/bin/python3 - "$file" <<'PYTHON_PATH_URL'
import pathlib
import sys

print(pathlib.Path(sys.argv[1]).resolve().as_uri())
PYTHON_PATH_URL
  )
fi

unset LD_PRELOAD DBUS_SYSTEM_BUS_ADDRESS
[ -S /run/dbus/system_bus_socket ] || {
  echo 'xdg-open: ChromeOS system D-Bus socket is unavailable' >&2
  exit 4
}
[ -x /usr/bin/dbus-send ] || {
  echo 'xdg-open: dbus-send is unavailable' >&2
  exit 3
}

if ! reply=$(/usr/bin/dbus-send --system --type=method_call --print-reply \
    --dest=org.chromium.UrlHandlerService \
    /org/chromium/UrlHandlerService \
    org.chromium.UrlHandlerServiceInterface.OpenUrl \
    "string:$url" 2>&1); then
  printf 'xdg-open: ChromeOS rejected %s\n%s\n' "$url" "$reply" >&2
  exit 4
fi
XDG_OPEN
  sudo chown root:root "$CROSS_ROOT/usr/local/bin/xdg-open"
  sudo chmod 0755 "$CROSS_ROOT/usr/local/bin/xdg-open"
}

# BEGIN GENERATED CROSS APPS (scripts/embed-apps.mjs)
configure_cross_apps() {
  if (( ! INSTALL_CROSS_APPS )); then
    info "Cross Apps not selected; removing runtime and SDK (preserving ~/.cross)"
    sudo rm -f "$CROSS_ROOT/etc/cross-apps-enabled" "$CROSS_ROOT/usr/local/bin/cross-apps"
    sudo rm -rf -- "$CROSS_ROOT/usr/local/lib/cross-apps" "$CROSS_ROOT/usr/local/lib/vite-plugin-cross"
    rm -f "$CROSS_BIN/cross-apps"
    return 0
  fi
  info "Installing Cross Apps and vite-plugin-cross"
  sudo mkdir -p "$CROSS_ROOT/etc" "$CROSS_ROOT/usr/local/bin"
  sudo mkdir -p "$CROSS_ROOT/usr/local/lib/cross-apps"
  sudo mkdir -p "$CROSS_ROOT/usr/local/lib/vite-plugin-cross"
  sudo mkdir -p "$CROSS_ROOT/usr/local/lib/cross-apps/files"
  sudo mkdir -p "$CROSS_ROOT/usr/local/lib/cross-apps/files/src"
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/server.mjs" >/dev/null
aW1wb3J0IGh0dHAgZnJvbSAnbm9kZTpodHRwJzsKaW1wb3J0IHsgY29uc3RhbnRzIH0gZnJvbSAnbm9kZTpmcyc7CmltcG9ydCAq
IGFzIGZzIGZyb20gJ25vZGU6ZnMvcHJvbWlzZXMnOwppbXBvcnQgcGF0aCBmcm9tICdub2RlOnBhdGgnOwppbXBvcnQgeyBzcGF3
biB9IGZyb20gJ25vZGU6Y2hpbGRfcHJvY2Vzcyc7CmltcG9ydCB7IHJhbmRvbVVVSUQgfSBmcm9tICdub2RlOmNyeXB0byc7Cgpl
eHBvcnQgY29uc3QgUE9SVCA9IDMyMjIxOwpleHBvcnQgY29uc3QgQUxJQVMgPSAvXlthLXpdW2EtejAtOV0qKD86LVthLXowLTld
KykqJC87CmNvbnN0IE1BWF9CT0RZID0gMTAyNCAqIDEwMjQ7CmNvbnN0IE1BWF9PVVRQVVQgPSAxMDI0ICogMTAyNDsKY29uc3Qg
TUlNRSA9IHsgJy5odG1sJzogJ3RleHQvaHRtbDsgY2hhcnNldD11dGYtOCcsICcuanMnOiAndGV4dC9qYXZhc2NyaXB0OyBjaGFy
c2V0PXV0Zi04JywgJy5tanMnOiAndGV4dC9qYXZhc2NyaXB0OyBjaGFyc2V0PXV0Zi04JywgJy5jc3MnOiAndGV4dC9jc3M7IGNo
YXJzZXQ9dXRmLTgnLCAnLmpzb24nOiAnYXBwbGljYXRpb24vanNvbicsICcud2VibWFuaWZlc3QnOiAnYXBwbGljYXRpb24vbWFu
aWZlc3QranNvbicsICcuc3ZnJzogJ2ltYWdlL3N2Zyt4bWwnLCAnLnBuZyc6ICdpbWFnZS9wbmcnLCAnLmljbyc6ICdpbWFnZS94
LWljb24nLCAnLmpwZyc6ICdpbWFnZS9qcGVnJywgJy53b2ZmMic6ICdmb250L3dvZmYyJywgJy50eHQnOiAndGV4dC9wbGFpbjsg
Y2hhcnNldD11dGYtOCcgfTsKCmNsYXNzIEh0dHBFcnJvciBleHRlbmRzIEVycm9yIHsKICBjb25zdHJ1Y3RvcihzdGF0dXMsIG1l
c3NhZ2UpIHsgc3VwZXIobWVzc2FnZSk7IHRoaXMuc3RhdHVzID0gc3RhdHVzOyB9Cn0KZnVuY3Rpb24gY2hlY2soY29uZGl0aW9u
LCBzdGF0dXMsIG1lc3NhZ2UpIHsKICBpZiAoIWNvbmRpdGlvbikgdGhyb3cgbmV3IEh0dHBFcnJvcihzdGF0dXMsIG1lc3NhZ2Up
Owp9CmZ1bmN0aW9uIHJlbGF0aXZlUGFydHModmFsdWUpIHsKICBjaGVjayh0eXBlb2YgdmFsdWUgPT09ICdzdHJpbmcnICYmICF2
YWx1ZS5pbmNsdWRlcygnXDAnKSAmJiAhdmFsdWUuaW5jbHVkZXMoJ1xcJykgJiYgIXBhdGguaXNBYnNvbHV0ZSh2YWx1ZSksIDQw
MCwgJ0V4cGVjdGVkIGEgcmVsYXRpdmUgcGF0aCcpOwogIGNvbnN0IHBhcnRzID0gdmFsdWUuc3BsaXQoJy8nKS5maWx0ZXIoQm9v
bGVhbik7CiAgY2hlY2socGFydHMuZXZlcnkocCA9PiBwICE9PSAnLi4nICYmICFwLnN0YXJ0c1dpdGgoJy4nKSksIDQwMywgJ0hp
ZGRlbiBwYXRocyBhbmQgdHJhdmVyc2FsIGFyZSBmb3JiaWRkZW4nKTsKICByZXR1cm4gcGFydHM7Cn0KLy8gUmVqZWN0IHN5bWxp
bmsgY29tcG9uZW50cywgaW5jbHVkaW5nIHRoZSByb290LiBGaWxlcyBvcGVuZWQgYmVsb3cgYWxzbyB1c2UKLy8gT19OT0ZPTExP
Vy4gTG9jYWwgcHJvZ3JhbXMgd2l0aCB0aGlzIFVuaXggdXNlcidzIHJpZ2h0cyByZW1haW4gdHJ1c3RlZC4KZXhwb3J0IGFzeW5j
IGZ1bmN0aW9uIHNhZmVQYXRoKHJvb3QsIHZhbHVlLCB7IG1pc3NpbmdMZWFmID0gZmFsc2UgfSA9IHt9KSB7CiAgY29uc3QgcGFy
dHMgPSByZWxhdGl2ZVBhcnRzKHZhbHVlKTsKICBsZXQgY3VycmVudCA9IHBhdGgucGFyc2UocGF0aC5yZXNvbHZlKHJvb3QpKS5y
b290OwogIGNvbnN0IGFsbCA9IFsuLi5wYXRoLnJlc29sdmUocm9vdCkuc2xpY2UoY3VycmVudC5sZW5ndGgpLnNwbGl0KCcvJyku
ZmlsdGVyKEJvb2xlYW4pLCAuLi5wYXJ0c107CiAgZm9yIChsZXQgaSA9IDA7IGkgPCBhbGwubGVuZ3RoOyBpKyspIHsKICAgIGN1
cnJlbnQgPSBwYXRoLmpvaW4oY3VycmVudCwgYWxsW2ldKTsKICAgIGxldCBzdGF0OwogICAgdHJ5IHsgc3RhdCA9IGF3YWl0IGZz
LmxzdGF0KGN1cnJlbnQpOyB9CiAgICBjYXRjaCAoZXJyb3IpIHsKICAgICAgaWYgKGVycm9yLmNvZGUgPT09ICdFTk9FTlQnICYm
IG1pc3NpbmdMZWFmICYmIGkgPT09IGFsbC5sZW5ndGggLSAxKSByZXR1cm4gY3VycmVudDsKICAgICAgdGhyb3cgZXJyb3I7CiAg
ICB9CiAgICBjaGVjayghc3RhdC5pc1N5bWJvbGljTGluaygpLCA0MDMsICdTeW1saW5rcyBhcmUgZm9yYmlkZGVuJyk7CiAgICBp
ZiAoaSA8IGFsbC5sZW5ndGggLSAxKSBjaGVjayhzdGF0LmlzRGlyZWN0b3J5KCksIDQwMCwgJ1BhcmVudCBpcyBub3QgYSBkaXJl
Y3RvcnknKTsKICB9CiAgcmV0dXJuIGN1cnJlbnQ7Cn0KYXN5bmMgZnVuY3Rpb24gcmVhZFJlZ3VsYXIoZmlsZSwgbWF4ID0gTUFY
X0JPRFkpIHsKICBjb25zdCBoYW5kbGUgPSBhd2FpdCBmcy5vcGVuKGZpbGUsIGNvbnN0YW50cy5PX1JET05MWSB8IGNvbnN0YW50
cy5PX05PRk9MTE9XIHwgY29uc3RhbnRzLk9fTk9OQkxPQ0spOwogIHRyeSB7CiAgICBjb25zdCBzdGF0ID0gYXdhaXQgaGFuZGxl
LnN0YXQoKTsKICAgIGNoZWNrKHN0YXQuaXNGaWxlKCksIDQwMCwgJ0V4cGVjdGVkIGEgcmVndWxhciBmaWxlJyk7CiAgICBjaGVj
ayhzdGF0LnNpemUgPD0gbWF4LCA0MTMsICdGaWxlIGlzIHRvbyBsYXJnZScpOwogICAgY29uc3QgY2h1bmtzID0gW107CiAgICBs
ZXQgc2l6ZSA9IDA7CiAgICBmb3IgKDs7KSB7CiAgICAgIGNvbnN0IGJ1ZmZlciA9IEJ1ZmZlci5hbGxvYyhNYXRoLm1pbig2NCAq
IDEwMjQsIG1heCAtIHNpemUgKyAxKSk7CiAgICAgIGNvbnN0IHsgYnl0ZXNSZWFkIH0gPSBhd2FpdCBoYW5kbGUucmVhZChidWZm
ZXIpOwogICAgICBpZiAoIWJ5dGVzUmVhZCkgYnJlYWs7CiAgICAgIHNpemUgKz0gYnl0ZXNSZWFkOwogICAgICBjaGVjayhzaXpl
IDw9IG1heCwgNDEzLCAnRmlsZSBpcyB0b28gbGFyZ2UnKTsKICAgICAgY2h1bmtzLnB1c2goYnVmZmVyLnN1YmFycmF5KDAsIGJ5
dGVzUmVhZCkpOwogICAgfQogICAgcmV0dXJuIEJ1ZmZlci5jb25jYXQoY2h1bmtzKTsKICB9IGZpbmFsbHkgeyBhd2FpdCBoYW5k
bGUuY2xvc2UoKTsgfQp9CmV4cG9ydCBhc3luYyBmdW5jdGlvbiBsb2FkQXBwKGFwcHNSb290LCBhbGlhcykgewogIGNoZWNrKEFM
SUFTLnRlc3QoYWxpYXMpICYmIGFsaWFzLmxlbmd0aCA8PSA2MywgNDAzLCAnSW52YWxpZCBhcHAgYWxpYXMnKTsKICBjb25zdCBk
aXJlY3RvcnkgPSBhd2FpdCBzYWZlUGF0aChhcHBzUm9vdCwgYWxpYXMpOwogIGNvbnN0IG1hbmlmZXN0ID0gSlNPTi5wYXJzZShh
d2FpdCByZWFkUmVndWxhcihhd2FpdCBzYWZlUGF0aChkaXJlY3RvcnksICdjcm9zcy1hcHAuanNvbicpLCA2NCAqIDEwMjQpKTsK
ICBjaGVjayhtYW5pZmVzdC5hbGlhcyA9PT0gYWxpYXMsIDQwMywgJ0FwcCBhbGlhcyBkb2VzIG5vdCBtYXRjaCBpdHMgaW5zdGFs
bGF0aW9uJyk7CiAgY2hlY2sobWFuaWZlc3QucGVybWlzc2lvbnMgJiYgdHlwZW9mIG1hbmlmZXN0LnBlcm1pc3Npb25zID09PSAn
b2JqZWN0JywgNDAzLCAnQXBwIHBlcm1pc3Npb25zIGFyZSByZXF1aXJlZCcpOwogIHJldHVybiB7IGRpcmVjdG9yeSwgbWFuaWZl
c3QsIGFsaWFzIH07Cn0KZnVuY3Rpb24ganNvbihyZXMsIHN0YXR1cywgdmFsdWUpIHsKICByZXMud3JpdGVIZWFkKHN0YXR1cywg
eyAnQ29udGVudC1UeXBlJzogJ2FwcGxpY2F0aW9uL2pzb247IGNoYXJzZXQ9dXRmLTgnIH0pOwogIHJlcy5lbmQoSlNPTi5zdHJp
bmdpZnkodmFsdWUpKTsKfQphc3luYyBmdW5jdGlvbiBib2R5KHJlcSkgewogIGNoZWNrKC9eYXBwbGljYXRpb25cL2pzb24oPzpc
cyo7XHMqY2hhcnNldD11dGYtOCk/JC9pLnRlc3QocmVxLmhlYWRlcnNbJ2NvbnRlbnQtdHlwZSddIHx8ICcnKSwgNDE1LCAnVXNl
IGFwcGxpY2F0aW9uL2pzb24nKTsKICBjb25zdCBjaHVua3MgPSBbXTsKICBsZXQgc2l6ZSA9IDA7CiAgZm9yIGF3YWl0IChjb25z
dCBjaHVuayBvZiByZXEpIHsKICAgIHNpemUgKz0gY2h1bmsubGVuZ3RoOwogICAgY2hlY2soc2l6ZSA8PSBNQVhfQk9EWSwgNDEz
LCAnUmVxdWVzdCBib2R5IGlzIHRvbyBsYXJnZScpOwogICAgY2h1bmtzLnB1c2goY2h1bmspOwogIH0KICBsZXQgdmFsdWU7CiAg
dHJ5IHsgdmFsdWUgPSBKU09OLnBhcnNlKEJ1ZmZlci5jb25jYXQoY2h1bmtzKS50b1N0cmluZygndXRmOCcpKTsgfQogIGNhdGNo
IHsgdGhyb3cgbmV3IEh0dHBFcnJvcig0MDAsICdJbnZhbGlkIEpTT04nKTsgfQogIGNoZWNrKHZhbHVlICYmIHR5cGVvZiB2YWx1
ZSA9PT0gJ29iamVjdCcgJiYgIUFycmF5LmlzQXJyYXkodmFsdWUpLCA0MDAsICdFeHBlY3RlZCBhIEpTT04gb2JqZWN0Jyk7CiAg
cmV0dXJuIHZhbHVlOwp9CmZ1bmN0aW9uIG9uY2VIZWFkZXIocmVxLCBuYW1lKSB7CiAgY2hlY2socmVxLnJhd0hlYWRlcnMuZmls
dGVyKCh2LCBpKSA9PiBpICUgMiA9PT0gMCAmJiB2LnRvTG93ZXJDYXNlKCkgPT09IG5hbWUpLmxlbmd0aCA9PT0gMSwgNDAzLCBg
RXhhY3RseSBvbmUgJHtuYW1lfSBoZWFkZXIgaXMgcmVxdWlyZWRgKTsKICByZXR1cm4gcmVxLmhlYWRlcnNbbmFtZV07Cn0KCmV4
cG9ydCBmdW5jdGlvbiBjcmVhdGVBcHBzU2VydmVyKHsgaG9tZSwgYXBwc1Jvb3QgPSBwYXRoLmpvaW4oaG9tZSwgJy5jcm9zcy9h
cHBzJyksIHBvcnQgPSBQT1JULCBzZXNzaW9uVGltZW91dCA9IDUgKiA2MF8wMDAgfSA9IHt9KSB7CiAgY2hlY2sodHlwZW9mIGhv
bWUgPT09ICdzdHJpbmcnICYmIHBhdGguaXNBYnNvbHV0ZShob21lKSwgNTAwLCAnQW4gYWJzb2x1dGUgaG9tZSBkaXJlY3Rvcnkg
aXMgcmVxdWlyZWQnKTsKICBjb25zdCBzZXNzaW9ucyA9IG5ldyBNYXAoKTsKICBmdW5jdGlvbiB0ZXJtaW5hdGUoc2Vzc2lvbikg
ewogICAgaWYgKCFzZXNzaW9uLnJ1bm5pbmcpIHJldHVybjsKICAgIHRyeSB7IHByb2Nlc3Mua2lsbCgtc2Vzc2lvbi5jaGlsZC5w
aWQsICdTSUdLSUxMJyk7IH0gY2F0Y2ggeyAvKiBhbHJlYWR5IGV4aXRlZCAqLyB9CiAgfQogIGZ1bmN0aW9uIGV2ZW50KHNlc3Np
b24sIHZhbHVlKSB7CiAgICBjb25zdCBlbnRyeSA9IHsgc2VxOiArK3Nlc3Npb24uc2VxLCAuLi52YWx1ZSB9OwogICAgc2Vzc2lv
bi5ldmVudHMucHVzaChlbnRyeSk7CiAgICBzZXNzaW9uLmJ5dGVzICs9IEJ1ZmZlci5ieXRlTGVuZ3RoKEpTT04uc3RyaW5naWZ5
KGVudHJ5KSk7CiAgICB3aGlsZSAoc2Vzc2lvbi5ieXRlcyA+IE1BWF9PVVRQVVQgJiYgc2Vzc2lvbi5ldmVudHMubGVuZ3RoID4g
MSkgewogICAgICBzZXNzaW9uLmJ5dGVzIC09IEJ1ZmZlci5ieXRlTGVuZ3RoKEpTT04uc3RyaW5naWZ5KHNlc3Npb24uZXZlbnRz
LnNoaWZ0KCkpKTsKICAgIH0KICB9CiAgYXN5bmMgZnVuY3Rpb24gZmlsZVJvb3QoYXBwKSB7CiAgICBjb25zdCBwZXJtaXNzaW9u
ID0gYXBwLm1hbmlmZXN0LnBlcm1pc3Npb25zLmZpbGVzOwogICAgY2hlY2socGVybWlzc2lvbiAmJiB0eXBlb2YgcGVybWlzc2lv
bi5yb290ID09PSAnc3RyaW5nJywgNDAzLCAnRmlsZSBhY2Nlc3MgaXMgbm90IHBlcm1pdHRlZCcpOwogICAgLy8gJy4nIGV4cGxp
Y2l0bHkgZ3JhbnRzIHRoZSB1c2VyJ3MgSE9NRSwgaW5jbHVkaW5nIG9yZGluYXJ5IHZpc2libGUgZmlsZXMuCiAgICBjb25zdCBy
b290ID0gcGVybWlzc2lvbi5yb290ID09PSAnLicgPyBob21lIDogYXdhaXQgc2FmZVBhdGgoaG9tZSwgcGVybWlzc2lvbi5yb290
KTsKICAgIHJldHVybiBzYWZlUGF0aChyb290LCAnJyk7CiAgfQogIGFzeW5jIGZ1bmN0aW9uIGFwaShyZXEsIHJlcywgdXJsKSB7
CiAgICBjb25zdCBhY3RpdmVQb3J0ID0gc2VydmVyLmFkZHJlc3MoKT8ucG9ydCB8fCBwb3J0OwogICAgY2hlY2sob25jZUhlYWRl
cihyZXEsICdob3N0JykgPT09IGAxMjcuMC4wLjE6JHthY3RpdmVQb3J0fWAsIDQwMywgJ0FQSSBIb3N0IGlzIGZvcmJpZGRlbicp
OwogICAgY29uc3Qgb3JpZ2luID0gb25jZUhlYWRlcihyZXEsICdvcmlnaW4nKTsKICAgIGNvbnN0IG1hdGNoID0gL15odHRwOlwv
XC8oW2Etel1bYS16MC05LV17MCw2Mn0pXC5sb2NhbGhvc3Q6KFxkKykkLy5leGVjKG9yaWdpbik7CiAgICBjaGVjayhtYXRjaCAm
JiBvcmlnaW4gPT09IGBodHRwOi8vJHttYXRjaFsxXX0ubG9jYWxob3N0OiR7YWN0aXZlUG9ydH1gLCA0MDMsICdPcmlnaW4gaXMg
Zm9yYmlkZGVuJyk7CiAgICBjaGVjayghcmVxLmhlYWRlcnNbJ3NlYy1mZXRjaC1tb2RlJ10gfHwgcmVxLmhlYWRlcnNbJ3NlYy1m
ZXRjaC1tb2RlJ10gPT09ICdjb3JzJywgNDAzLCAnVXNlIENPUlMgZmV0Y2gnKTsKICAgIGNoZWNrKCFyZXEuaGVhZGVyc1snc2Vj
LWZldGNoLWRlc3QnXSB8fCByZXEuaGVhZGVyc1snc2VjLWZldGNoLWRlc3QnXSA9PT0gJ2VtcHR5JywgNDAzLCAnRmV0Y2ggZGVz
dGluYXRpb24gaXMgZm9yYmlkZGVuJyk7CiAgICBsZXQgYXBwOwogICAgdHJ5IHsgYXBwID0gYXdhaXQgbG9hZEFwcChhcHBzUm9v
dCwgbWF0Y2hbMV0pOyB9CiAgICBjYXRjaCAoZXJyb3IpIHsgaWYgKGVycm9yLmNvZGUgPT09ICdFTk9FTlQnKSB0aHJvdyBuZXcg
SHR0cEVycm9yKDQwMywgJ09yaWdpbiBhcHAgaXMgbm90IGluc3RhbGxlZCcpOyB0aHJvdyBlcnJvcjsgfQogICAgcmVzLnNldEhl
YWRlcignQWNjZXNzLUNvbnRyb2wtQWxsb3ctT3JpZ2luJywgb3JpZ2luKTsKICAgIHJlcy5zZXRIZWFkZXIoJ1ZhcnknLCAnT3Jp
Z2luJyk7CiAgICBpZiAocmVxLm1ldGhvZCA9PT0gJ09QVElPTlMnKSB7CiAgICAgIGNoZWNrKFsnR0VUJywgJ1BPU1QnLCAnUFVU
JywgJ0RFTEVURSddLmluY2x1ZGVzKHJlcS5oZWFkZXJzWydhY2Nlc3MtY29udHJvbC1yZXF1ZXN0LW1ldGhvZCddKSwgNDAzLCAn
TWV0aG9kIGlzIGZvcmJpZGRlbicpOwogICAgICBjb25zdCBoZWFkZXJzID0gKHJlcS5oZWFkZXJzWydhY2Nlc3MtY29udHJvbC1y
ZXF1ZXN0LWhlYWRlcnMnXSB8fCAnJykudG9Mb3dlckNhc2UoKS5zcGxpdCgnLCcpLm1hcChoID0+IGgudHJpbSgpKS5maWx0ZXIo
Qm9vbGVhbik7CiAgICAgIGNoZWNrKGhlYWRlcnMuZXZlcnkoaCA9PiBoID09PSAnY29udGVudC10eXBlJyksIDQwMywgJ0hlYWRl
ciBpcyBmb3JiaWRkZW4nKTsKICAgICAgcmVzLnNldEhlYWRlcignQWNjZXNzLUNvbnRyb2wtQWxsb3ctTWV0aG9kcycsICdHRVQs
IFBPU1QsIFBVVCwgREVMRVRFJyk7CiAgICAgIHJlcy5zZXRIZWFkZXIoJ0FjY2Vzcy1Db250cm9sLUFsbG93LUhlYWRlcnMnLCAn
Q29udGVudC1UeXBlJyk7CiAgICAgIC8vIENocm9taXVtIHZlcnNpb25zIHdoaWNoIGFwcGx5IFByaXZhdGUgTmV0d29yayBBY2Nl
c3MgcHJlZmxpZ2h0cy4KICAgICAgaWYgKHJlcS5oZWFkZXJzWydhY2Nlc3MtY29udHJvbC1yZXF1ZXN0LXByaXZhdGUtbmV0d29y
ayddID09PSAndHJ1ZScpIHJlcy5zZXRIZWFkZXIoJ0FjY2Vzcy1Db250cm9sLUFsbG93LVByaXZhdGUtTmV0d29yaycsICd0cnVl
Jyk7CiAgICAgIHJlcy53cml0ZUhlYWQoMjA0KTsgcmVzLmVuZCgpOyByZXR1cm47CiAgICB9CiAgICBpZiAodXJsLnBhdGhuYW1l
ID09PSAnL2FwaScgJiYgcmVxLm1ldGhvZCA9PT0gJ0dFVCcpIHsKICAgICAganNvbihyZXMsIDIwMCwgeyBhbGlhczogYXBwLmFs
aWFzLCBwZXJtaXNzaW9uczogYXBwLm1hbmlmZXN0LnBlcm1pc3Npb25zLCB2ZXJzaW9uOiAxIH0pOyByZXR1cm47CiAgICB9CiAg
ICBpZiAodXJsLnBhdGhuYW1lID09PSAnL2FwaS9maWxlcycgJiYgWydHRVQnLCAnUFVUJ10uaW5jbHVkZXMocmVxLm1ldGhvZCkp
IHsKICAgICAgY29uc3Qgcm9vdCA9IGF3YWl0IGZpbGVSb290KGFwcCk7CiAgICAgIGNvbnN0IG5hbWUgPSB1cmwuc2VhcmNoUGFy
YW1zLmdldCgncGF0aCcpID8/ICcnOwogICAgICBpZiAocmVxLm1ldGhvZCA9PT0gJ0dFVCcpIHsKICAgICAgICBjb25zdCBmaWxl
ID0gYXdhaXQgc2FmZVBhdGgocm9vdCwgbmFtZSk7CiAgICAgICAgY29uc3Qgc3RhdCA9IGF3YWl0IGZzLmxzdGF0KGZpbGUpOwog
ICAgICAgIGlmIChzdGF0LmlzRGlyZWN0b3J5KCkpIHsKICAgICAgICAgIGNvbnN0IGVudHJpZXMgPSBhd2FpdCBmcy5yZWFkZGly
KGZpbGUsIHsgd2l0aEZpbGVUeXBlczogdHJ1ZSB9KTsKICAgICAgICAgIGpzb24ocmVzLCAyMDAsIHsgZW50cmllczogZW50cmll
cy5maWx0ZXIoZSA9PiAhZS5uYW1lLnN0YXJ0c1dpdGgoJy4nKSAmJiAhZS5pc1N5bWJvbGljTGluaygpKS5tYXAoZSA9PiAoeyBu
YW1lOiBlLm5hbWUsIHR5cGU6IGUuaXNEaXJlY3RvcnkoKSA/ICdkaXJlY3RvcnknIDogZS5pc0ZpbGUoKSA/ICdmaWxlJyA6ICdv
dGhlcicgfSkpIH0pOwogICAgICAgIH0gZWxzZSB7CiAgICAgICAgICBjb25zdCBieXRlcyA9IGF3YWl0IHJlYWRSZWd1bGFyKGZp
bGUpOwogICAgICAgICAgbGV0IGNvbnRlbnQ7CiAgICAgICAgICB0cnkgeyBjb250ZW50ID0gbmV3IFRleHREZWNvZGVyKCd1dGYt
OCcsIHsgZmF0YWw6IHRydWUgfSkuZGVjb2RlKGJ5dGVzKTsgfQogICAgICAgICAgY2F0Y2ggeyB0aHJvdyBuZXcgSHR0cEVycm9y
KDQwMCwgJ09ubHkgVVRGLTggdGV4dCBmaWxlcyBhcmUgc3VwcG9ydGVkJyk7IH0KICAgICAgICAgIGNoZWNrKCFjb250ZW50Lmlu
Y2x1ZGVzKCdcMCcpLCA0MDAsICdCaW5hcnkgZmlsZXMgYXJlIG5vdCBzdXBwb3J0ZWQnKTsKICAgICAgICAgIGpzb24ocmVzLCAy
MDAsIHsgY29udGVudCB9KTsKICAgICAgICB9CiAgICAgIH0gZWxzZSB7CiAgICAgICAgY29uc3QgZGF0YSA9IGF3YWl0IGJvZHko
cmVxKTsKICAgICAgICBjaGVjayh0eXBlb2YgZGF0YS5jb250ZW50ID09PSAnc3RyaW5nJyAmJiBCdWZmZXIuYnl0ZUxlbmd0aChk
YXRhLmNvbnRlbnQpIDw9IE1BWF9CT0RZLCA0MDAsICdFeHBlY3RlZCBVVEYtOCBjb250ZW50Jyk7CiAgICAgICAgY2hlY2socmVs
YXRpdmVQYXJ0cyhuYW1lKS5sZW5ndGggPiAwLCA0MDAsICdBIGZpbGUgcGF0aCBpcyByZXF1aXJlZCcpOwogICAgICAgIGNvbnN0
IGZpbGUgPSBhd2FpdCBzYWZlUGF0aChyb290LCBuYW1lLCB7IG1pc3NpbmdMZWFmOiB0cnVlIH0pOwogICAgICAgIHRyeSB7IGNo
ZWNrKChhd2FpdCBmcy5sc3RhdChmaWxlKSkuaXNGaWxlKCksIDQwMCwgJ0V4cGVjdGVkIGEgcmVndWxhciBmaWxlJyk7IH0KICAg
ICAgICBjYXRjaCAoZXJyb3IpIHsgaWYgKGVycm9yLmNvZGUgIT09ICdFTk9FTlQnKSB0aHJvdyBlcnJvcjsgfQogICAgICAgIGNv
bnN0IHRlbXAgPSBwYXRoLmpvaW4ocGF0aC5kaXJuYW1lKGZpbGUpLCBgLmNyb3NzLXdyaXRlLSR7cmFuZG9tVVVJRCgpfWApOwog
ICAgICAgIHRyeSB7CiAgICAgICAgICBhd2FpdCBmcy53cml0ZUZpbGUodGVtcCwgZGF0YS5jb250ZW50LCB7IGZsYWc6ICd3eCcs
IG1vZGU6IDBvNjAwIH0pOwogICAgICAgICAgYXdhaXQgZnMucmVuYW1lKHRlbXAsIGZpbGUpOwogICAgICAgIH0gZmluYWxseSB7
IGF3YWl0IGZzLnJtKHRlbXAsIHsgZm9yY2U6IHRydWUgfSk7IH0KICAgICAgICBqc29uKHJlcywgMjAwLCB7IG9rOiB0cnVlIH0p
OwogICAgICB9CiAgICAgIHJldHVybjsKICAgIH0KICAgIGlmICh1cmwucGF0aG5hbWUgPT09ICcvYXBpL2RpcmVjdG9yaWVzJyAm
JiByZXEubWV0aG9kID09PSAnUE9TVCcpIHsKICAgICAgY29uc3Qgcm9vdCA9IGF3YWl0IGZpbGVSb290KGFwcCk7CiAgICAgIGNv
bnN0IGRhdGEgPSBhd2FpdCBib2R5KHJlcSk7CiAgICAgIGNoZWNrKHJlbGF0aXZlUGFydHMoZGF0YS5wYXRoKS5sZW5ndGggPiAw
LCA0MDAsICdBIGRpcmVjdG9yeSBwYXRoIGlzIHJlcXVpcmVkJyk7CiAgICAgIGF3YWl0IGZzLm1rZGlyKGF3YWl0IHNhZmVQYXRo
KHJvb3QsIGRhdGEucGF0aCwgeyBtaXNzaW5nTGVhZjogdHJ1ZSB9KSwgeyBtb2RlOiAwbzcwMCB9KTsKICAgICAganNvbihyZXMs
IDIwMSwgeyBvazogdHJ1ZSB9KTsgcmV0dXJuOwogICAgfQogICAgaWYgKHVybC5wYXRobmFtZSA9PT0gJy9hcGkvc3RkaW8nIHx8
IHVybC5wYXRobmFtZS5zdGFydHNXaXRoKCcvYXBpL3N0ZGlvLycpKSB7CiAgICAgIGNoZWNrKGFwcC5tYW5pZmVzdC5wZXJtaXNz
aW9ucy5zdGRpbyA9PT0gdHJ1ZSwgNDAzLCAnU3RkaW8gYWNjZXNzIGlzIG5vdCBwZXJtaXR0ZWQnKTsKICAgICAgaWYgKHVybC5w
YXRobmFtZSA9PT0gJy9hcGkvc3RkaW8nICYmIHJlcS5tZXRob2QgPT09ICdQT1NUJykgewogICAgICAgIGNvbnN0IGRhdGEgPSBh
d2FpdCBib2R5KHJlcSk7CiAgICAgICAgY2hlY2sodHlwZW9mIGRhdGEuY29tbWFuZCA9PT0gJ3N0cmluZycgJiYgZGF0YS5jb21t
YW5kLmxlbmd0aCA+IDAgJiYgIWRhdGEuY29tbWFuZC5pbmNsdWRlcygnXDAnKSwgNDAwLCAnQSBjb21tYW5kIGlzIHJlcXVpcmVk
Jyk7CiAgICAgICAgY2hlY2soZGF0YS5hcmdzID09PSB1bmRlZmluZWQgfHwgKEFycmF5LmlzQXJyYXkoZGF0YS5hcmdzKSAmJiBk
YXRhLmFyZ3MubGVuZ3RoIDw9IDI1NiAmJiBkYXRhLmFyZ3MuZXZlcnkodiA9PiB0eXBlb2YgdiA9PT0gJ3N0cmluZycgJiYgIXYu
aW5jbHVkZXMoJ1wwJykpKSwgNDAwLCAnSW52YWxpZCBjb21tYW5kIGFyZ3VtZW50cycpOwogICAgICAgIGNoZWNrKHNlc3Npb25z
LnNpemUgPCA2NCAmJiBbLi4uc2Vzc2lvbnMudmFsdWVzKCldLmZpbHRlcihzID0+IHMuYWxpYXMgPT09IGFwcC5hbGlhcykubGVu
Z3RoIDwgOCwgNDI5LCAnVG9vIG1hbnkgc3RkaW8gc2Vzc2lvbnMnKTsKICAgICAgICBjb25zdCBjd2QgPSBhd2FpdCBzYWZlUGF0
aChob21lLCBkYXRhLmN3ZCA/PyAnJyk7CiAgICAgICAgY2hlY2soKGF3YWl0IGZzLnN0YXQoY3dkKSkuaXNEaXJlY3RvcnkoKSwg
NDAwLCAnY3dkIG11c3QgYmUgYSBkaXJlY3RvcnknKTsKICAgICAgICBjb25zdCBjaGlsZCA9IHNwYXduKGRhdGEuY29tbWFuZCwg
ZGF0YS5hcmdzIHx8IFtdLCB7IGN3ZCwgZW52OiB7IC4uLnByb2Nlc3MuZW52LCBIT01FOiBob21lIH0sIHNoZWxsOiBmYWxzZSwg
ZGV0YWNoZWQ6IHRydWUsIHN0ZGlvOiBbJ3BpcGUnLCAncGlwZScsICdwaXBlJ10gfSk7CiAgICAgICAgY29uc3Qgc2Vzc2lvbiA9
IHsgY2hpbGQsIGFsaWFzOiBhcHAuYWxpYXMsIHJ1bm5pbmc6IHRydWUsIGV2ZW50czogW10sIHNlcTogMCwgYnl0ZXM6IDAsIHRv
dWNoZWQ6IERhdGUubm93KCksIGNyZWF0ZWQ6IERhdGUubm93KCksIGV4aXRDb2RlOiBudWxsLCBzaWduYWw6IG51bGwgfTsKICAg
ICAgICBjb25zdCBpZCA9IHJhbmRvbVVVSUQoKTsKICAgICAgICBzZXNzaW9ucy5zZXQoaWQsIHNlc3Npb24pOwogICAgICAgIGNo
aWxkLnN0ZGluLm9uKCdlcnJvcicsICgpID0+IHt9KTsKICAgICAgICBmb3IgKGNvbnN0IHN0cmVhbSBvZiBbJ3N0ZG91dCcsICdz
dGRlcnInXSkgewogICAgICAgICAgY2hpbGRbc3RyZWFtXS5zZXRFbmNvZGluZygndXRmOCcpOwogICAgICAgICAgY2hpbGRbc3Ry
ZWFtXS5vbignZGF0YScsIGRhdGEgPT4gZXZlbnQoc2Vzc2lvbiwgeyBzdHJlYW0sIGRhdGEgfSkpOwogICAgICAgIH0KICAgICAg
ICBjaGlsZC5vbignZXJyb3InLCBlcnJvciA9PiBldmVudChzZXNzaW9uLCB7IHN0cmVhbTogJ3N0ZGVycicsIGRhdGE6IGVycm9y
Lm1lc3NhZ2UgfSkpOwogICAgICAgIGNoaWxkLm9uKCdjbG9zZScsIChleGl0Q29kZSwgc2lnbmFsKSA9PiB7CiAgICAgICAgICBz
ZXNzaW9uLnJ1bm5pbmcgPSBmYWxzZTsgc2Vzc2lvbi5leGl0Q29kZSA9IGV4aXRDb2RlOyBzZXNzaW9uLnNpZ25hbCA9IHNpZ25h
bDsKICAgICAgICAgIC8vIEtpbGwgZGVzY2VuZGFudHMgd2hpY2ggY2xvc2VkIHRoZWlyIHBpcGVzIGJ1dCBzdXJ2aXZlZCB0aGVp
ciBwYXJlbnQuCiAgICAgICAgICB0cnkgeyBwcm9jZXNzLmtpbGwoLWNoaWxkLnBpZCwgJ1NJR0tJTEwnKTsgfSBjYXRjaCB7IC8q
IGdvbmUgKi8gfQogICAgICAgIH0pOwogICAgICAgIGpzb24ocmVzLCAyMDEsIHsgaWQgfSk7IHJldHVybjsKICAgICAgfQogICAg
ICBjb25zdCBtYXRjaCA9IC9eXC9hcGlcL3N0ZGlvXC8oWzAtOWEtZi1dezM2fSkoXC9zdGRpbik/JC8uZXhlYyh1cmwucGF0aG5h
bWUpOwogICAgICBjaGVjayhtYXRjaCwgNDA0LCAnVW5rbm93biBzdGRpbyBlbmRwb2ludCcpOwogICAgICBjb25zdCBzZXNzaW9u
ID0gc2Vzc2lvbnMuZ2V0KG1hdGNoWzFdKTsKICAgICAgY2hlY2soc2Vzc2lvbiAmJiBzZXNzaW9uLmFsaWFzID09PSBhcHAuYWxp
YXMsIDQwNCwgJ1Vua25vd24gc3RkaW8gc2Vzc2lvbicpOwogICAgICBzZXNzaW9uLnRvdWNoZWQgPSBEYXRlLm5vdygpOwogICAg
ICBpZiAoIW1hdGNoWzJdICYmIHJlcS5tZXRob2QgPT09ICdHRVQnKSB7CiAgICAgICAgY29uc3QgYWZ0ZXIgPSBOdW1iZXIodXJs
LnNlYXJjaFBhcmFtcy5nZXQoJ2FmdGVyJykgPz8gMCk7CiAgICAgICAgY2hlY2soTnVtYmVyLmlzU2FmZUludGVnZXIoYWZ0ZXIp
ICYmIGFmdGVyID49IDAgJiYgYWZ0ZXIgPD0gc2Vzc2lvbi5zZXEsIDQwMCwgJ0ludmFsaWQgb3V0cHV0IGN1cnNvcicpOwogICAg
ICAgIGpzb24ocmVzLCAyMDAsIHsgZXZlbnRzOiBzZXNzaW9uLmV2ZW50cy5maWx0ZXIoZSA9PiBlLnNlcSA+IGFmdGVyKSwgbmV4
dDogc2Vzc2lvbi5zZXEsIHRydW5jYXRlZDogISFzZXNzaW9uLmV2ZW50cy5sZW5ndGggJiYgYWZ0ZXIgPCBzZXNzaW9uLmV2ZW50
c1swXS5zZXEgLSAxLCBydW5uaW5nOiBzZXNzaW9uLnJ1bm5pbmcsIGV4aXRDb2RlOiBzZXNzaW9uLmV4aXRDb2RlLCBzaWduYWw6
IHNlc3Npb24uc2lnbmFsIH0pOyByZXR1cm47CiAgICAgIH0KICAgICAgaWYgKG1hdGNoWzJdICYmIHJlcS5tZXRob2QgPT09ICdQ
T1NUJykgewogICAgICAgIGNvbnN0IGRhdGEgPSBhd2FpdCBib2R5KHJlcSk7CiAgICAgICAgY2hlY2soc2Vzc2lvbi5ydW5uaW5n
ICYmICFzZXNzaW9uLmNoaWxkLnN0ZGluLmRlc3Ryb3llZCAmJiAhc2Vzc2lvbi5jaGlsZC5zdGRpbi53cml0YWJsZUVuZGVkLCA0
MDksICdTdGRpbiBpcyBjbG9zZWQnKTsKICAgICAgICBjaGVjayh0eXBlb2YgZGF0YS5kYXRhID09PSAnc3RyaW5nJyAmJiAoZGF0
YS5lbmQgPT09IHVuZGVmaW5lZCB8fCB0eXBlb2YgZGF0YS5lbmQgPT09ICdib29sZWFuJyksIDQwMCwgJ0V4cGVjdGVkIHN0ZGlu
IGRhdGEnKTsKICAgICAgICBjaGVjayhzZXNzaW9uLmNoaWxkLnN0ZGluLndyaXRhYmxlTGVuZ3RoIDwgTUFYX0JPRFksIDQyOSwg
J1N0ZGluIGJ1ZmZlciBpcyBmdWxsJyk7CiAgICAgICAgc2Vzc2lvbi5jaGlsZC5zdGRpbi53cml0ZShkYXRhLmRhdGEpOwogICAg
ICAgIGlmIChkYXRhLmVuZCkgc2Vzc2lvbi5jaGlsZC5zdGRpbi5lbmQoKTsKICAgICAgICBqc29uKHJlcywgMjAwLCB7IG9rOiB0
cnVlIH0pOyByZXR1cm47CiAgICAgIH0KICAgICAgaWYgKCFtYXRjaFsyXSAmJiByZXEubWV0aG9kID09PSAnREVMRVRFJykgewog
ICAgICAgIGF3YWl0IGJvZHkocmVxKTsKICAgICAgICB0ZXJtaW5hdGUoc2Vzc2lvbik7IHNlc3Npb25zLmRlbGV0ZShtYXRjaFsx
XSk7CiAgICAgICAganNvbihyZXMsIDIwMCwgeyBvazogdHJ1ZSB9KTsgcmV0dXJuOwogICAgICB9CiAgICB9CiAgICB0aHJvdyBu
ZXcgSHR0cEVycm9yKDQwNCwgJ1Vua25vd24gQVBJIGVuZHBvaW50Jyk7CiAgfQogIGNvbnN0IHNlcnZlciA9IGh0dHAuY3JlYXRl
U2VydmVyKHsgbWF4SGVhZGVyU2l6ZTogMTYgKiAxMDI0LCByZXF1ZXN0VGltZW91dDogMTVfMDAwLCBoZWFkZXJzVGltZW91dDog
MTBfMDAwIH0sIGFzeW5jIChyZXEsIHJlcykgPT4gewogICAgY29uc3QgYWN0aXZlUG9ydCA9IHNlcnZlci5hZGRyZXNzKCk/LnBv
cnQgfHwgcG9ydDsKICAgIHJlcy5zZXRIZWFkZXIoJ1gtQ29udGVudC1UeXBlLU9wdGlvbnMnLCAnbm9zbmlmZicpOwogICAgcmVz
LnNldEhlYWRlcignQ2FjaGUtQ29udHJvbCcsICduby1zdG9yZScpOwogICAgcmVzLnNldEhlYWRlcignUmVmZXJyZXItUG9saWN5
JywgJ25vLXJlZmVycmVyJyk7CiAgICB0cnkgewogICAgICBjaGVjayhyZXEuc29ja2V0LnJlbW90ZUFkZHJlc3MgPT09ICcxMjcu
MC4wLjEnLCA0MDMsICdMb29wYmFjayBjb25uZWN0aW9ucyBvbmx5Jyk7CiAgICAgIGNoZWNrKHJlcS51cmwuc3RhcnRzV2l0aCgn
LycpICYmICFyZXEudXJsLnN0YXJ0c1dpdGgoJy8vJyksIDQwMCwgJ1VzZSBhbiBvcmlnaW4tZm9ybSByZXF1ZXN0IHRhcmdldCcp
OwogICAgICBjb25zdCB1cmwgPSBuZXcgVVJMKHJlcS51cmwsIGBodHRwOi8vMTI3LjAuMC4xOiR7YWN0aXZlUG9ydH1gKTsKICAg
ICAgY29uc3QgZGVjb2RlZCA9IGRlY29kZVVSSUNvbXBvbmVudChyZXEudXJsLnNwbGl0KCc/JylbMF0pOwogICAgICBjaGVjaygh
ZGVjb2RlZC5pbmNsdWRlcygnXFwnKSAmJiAhZGVjb2RlZC5pbmNsdWRlcygnXDAnKSAmJiAhZGVjb2RlZC5zcGxpdCgnLycpLmlu
Y2x1ZGVzKCcuLicpLCA0MDMsICdUcmF2ZXJzYWwgaXMgZm9yYmlkZGVuJyk7CiAgICAgIGlmICh1cmwucGF0aG5hbWUgPT09ICcv
YXBpJyB8fCB1cmwucGF0aG5hbWUuc3RhcnRzV2l0aCgnL2FwaS8nKSkgeyBhd2FpdCBhcGkocmVxLCByZXMsIHVybCk7IHJldHVy
bjsgfQogICAgICBjaGVjayhbJ0dFVCcsICdIRUFEJ10uaW5jbHVkZXMocmVxLm1ldGhvZCksIDQwNSwgJ01ldGhvZCBpcyBmb3Ji
aWRkZW4nKTsKICAgICAgY29uc3QgaG9zdCA9IG9uY2VIZWFkZXIocmVxLCAnaG9zdCcpOwogICAgICBjb25zdCBtYXRjaCA9IC9e
KFthLXpdW2EtejAtOS1dezAsNjJ9KVwubG9jYWxob3N0OihcZCspJC8uZXhlYyhob3N0KTsKICAgICAgY2hlY2sobWF0Y2ggJiYg
aG9zdCA9PT0gYCR7bWF0Y2hbMV19LmxvY2FsaG9zdDoke2FjdGl2ZVBvcnR9YCwgNDAzLCAnQXBwIEhvc3QgaXMgZm9yYmlkZGVu
Jyk7CiAgICAgIGNoZWNrKCFyZXEuaGVhZGVycy5vcmlnaW4gfHwgcmVxLmhlYWRlcnMub3JpZ2luID09PSBgaHR0cDovLyR7aG9z
dH1gLCA0MDMsICdPcmlnaW4gaXMgZm9yYmlkZGVuJyk7CiAgICAgIGNoZWNrKCFyZXEuaGVhZGVyc1snc2VjLWZldGNoLXNpdGUn
XSB8fCByZXEuaGVhZGVyc1snc2VjLWZldGNoLXNpdGUnXSAhPT0gJ2Nyb3NzLXNpdGUnIHx8IHJlcS5oZWFkZXJzWydzZWMtZmV0
Y2gtbW9kZSddID09PSAnbmF2aWdhdGUnLCA0MDMsICdDcm9zcy1zaXRlIGVtYmVkZGluZyBpcyBmb3JiaWRkZW4nKTsKICAgICAg
Y29uc3QgYXBwID0gYXdhaXQgbG9hZEFwcChhcHBzUm9vdCwgbWF0Y2hbMV0pOwogICAgICBsZXQgbmFtZSA9IGRlY29kZVVSSUNv
bXBvbmVudCh1cmwucGF0aG5hbWUpLnJlcGxhY2UoL15cLy8sICcnKSB8fCAnaW5kZXguaHRtbCc7CiAgICAgIGxldCBmaWxlOwog
ICAgICB0cnkgeyBmaWxlID0gYXdhaXQgc2FmZVBhdGgoYXBwLmRpcmVjdG9yeSwgbmFtZSk7IH0KICAgICAgY2F0Y2ggKGVycm9y
KSB7CiAgICAgICAgaWYgKGVycm9yLmNvZGUgIT09ICdFTk9FTlQnIHx8IHBhdGguZXh0bmFtZShuYW1lKSB8fCAhcmVxLmhlYWRl
cnMuYWNjZXB0Py5pbmNsdWRlcygndGV4dC9odG1sJykpIHRocm93IGVycm9yOwogICAgICAgIG5hbWUgPSAnaW5kZXguaHRtbCc7
IGZpbGUgPSBhd2FpdCBzYWZlUGF0aChhcHAuZGlyZWN0b3J5LCBuYW1lKTsKICAgICAgfQogICAgICBjb25zdCBkYXRhID0gYXdh
aXQgcmVhZFJlZ3VsYXIoZmlsZSwgMzIgKiAxMDI0ICogMTAyNCk7CiAgICAgIHJlcy5zZXRIZWFkZXIoJ0NvbnRlbnQtU2VjdXJp
dHktUG9saWN5JywgYGRlZmF1bHQtc3JjICdzZWxmJzsgc2NyaXB0LXNyYyAnc2VsZic7IHN0eWxlLXNyYyAnc2VsZicgJ3Vuc2Fm
ZS1pbmxpbmUnOyBpbWctc3JjICdzZWxmJyBkYXRhOjsgY29ubmVjdC1zcmMgJ3NlbGYnIGh0dHA6Ly8xMjcuMC4wLjE6JHthY3Rp
dmVQb3J0fTsgb2JqZWN0LXNyYyAnbm9uZSc7IGJhc2UtdXJpICdzZWxmJzsgZnJhbWUtYW5jZXN0b3JzICdub25lJzsgZm9ybS1h
Y3Rpb24gJ25vbmUnYCk7CiAgICAgIHJlcy5zZXRIZWFkZXIoJ1gtRnJhbWUtT3B0aW9ucycsICdERU5ZJyk7CiAgICAgIHJlcy5z
ZXRIZWFkZXIoJ0Nyb3NzLU9yaWdpbi1PcGVuZXItUG9saWN5JywgJ3NhbWUtb3JpZ2luJyk7CiAgICAgIHJlcy5zZXRIZWFkZXIo
J0Nyb3NzLU9yaWdpbi1SZXNvdXJjZS1Qb2xpY3knLCAnc2FtZS1vcmlnaW4nKTsKICAgICAgcmVzLnNldEhlYWRlcignQ29udGVu
dC1UeXBlJywgTUlNRVtwYXRoLmV4dG5hbWUobmFtZSldIHx8ICdhcHBsaWNhdGlvbi9vY3RldC1zdHJlYW0nKTsKICAgICAgcmVz
LndyaXRlSGVhZCgyMDAsIHsgJ0NvbnRlbnQtTGVuZ3RoJzogZGF0YS5sZW5ndGggfSk7CiAgICAgIHJlcy5lbmQocmVxLm1ldGhv
ZCA9PT0gJ0hFQUQnID8gdW5kZWZpbmVkIDogZGF0YSk7CiAgICB9IGNhdGNoIChlcnJvcikgewogICAgICBjb25zdCBzdGF0dXMg
PSBlcnJvci5zdGF0dXMgfHwgKHsgRU5PRU5UOiA0MDQsIEVOT1RESVI6IDQwNCwgRUVYSVNUOiA0MDksIEVBQ0NFUzogNDAzLCBF
TE9PUDogNDAzIH1bZXJyb3IuY29kZV0pIHx8IChlcnJvciBpbnN0YW5jZW9mIFN5bnRheEVycm9yIHx8IGVycm9yIGluc3RhbmNl
b2YgVVJJRXJyb3IgPyA0MDAgOiA1MDApOwogICAgICBpZiAoIXJlcy5oZWFkZXJzU2VudCkganNvbihyZXMsIHN0YXR1cywgeyBl
cnJvcjogc3RhdHVzID09PSA1MDAgPyAnSW50ZXJuYWwgc2VydmVyIGVycm9yJyA6IGVycm9yLm1lc3NhZ2UgfSk7CiAgICAgIGVs
c2UgcmVzLmRlc3Ryb3koKTsKICAgIH0KICB9KTsKICAvLyBOb2RlJ3MgZGVmYXVsdCB1cGdyYWRlIHJlamVjdGlvbiBoYXMgbm8g
YXBwbGljYXRpb24gYXV0aG9yaXphdGlvbiBoYW5kbGVyLgogIHNlcnZlci5vbigndXBncmFkZScsIChfcmVxLCBzb2NrZXQpID0+
IHsgc29ja2V0LmVuZCgnSFRUUC8xLjEgNDAzIEZvcmJpZGRlblxyXG5Db25uZWN0aW9uOiBjbG9zZVxyXG5cclxuJyk7IH0pOwog
IGNvbnN0IHJlYXAgPSBzZXRJbnRlcnZhbCgoKSA9PiB7CiAgICBmb3IgKGNvbnN0IFtpZCwgc2Vzc2lvbl0gb2Ygc2Vzc2lvbnMp
IHsKICAgICAgaWYgKERhdGUubm93KCkgLSBzZXNzaW9uLnRvdWNoZWQgPiBzZXNzaW9uVGltZW91dCB8fCBEYXRlLm5vdygpIC0g
c2Vzc2lvbi5jcmVhdGVkID4gNjAgKiA2MF8wMDApIHsKICAgICAgICB0ZXJtaW5hdGUoc2Vzc2lvbik7IHNlc3Npb25zLmRlbGV0
ZShpZCk7CiAgICAgIH0KICAgIH0KICB9LCBNYXRoLm1pbigxMDAwLCBzZXNzaW9uVGltZW91dCkpOwogIHJlYXAudW5yZWYoKTsK
ICBzZXJ2ZXIub24oJ2Nsb3NlJywgKCkgPT4geyBjbGVhckludGVydmFsKHJlYXApOyBmb3IgKGNvbnN0IHMgb2Ygc2Vzc2lvbnMu
dmFsdWVzKCkpIHRlcm1pbmF0ZShzKTsgc2Vzc2lvbnMuY2xlYXIoKTsgfSk7CiAgcmV0dXJuIHNlcnZlcjsKfQo=
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/cli.mjs" >/dev/null
IyEvdXNyL2Jpbi9lbnYgbm9kZQppbXBvcnQgKiBhcyBmcyBmcm9tICdub2RlOmZzL3Byb21pc2VzJzsKaW1wb3J0IG9zIGZyb20g
J25vZGU6b3MnOwppbXBvcnQgcGF0aCBmcm9tICdub2RlOnBhdGgnOwppbXBvcnQgeyBmaWxlVVJMVG9QYXRoIH0gZnJvbSAnbm9k
ZTp1cmwnOwppbXBvcnQgeyBjcmVhdGVBcHBzU2VydmVyLCBQT1JULCBBTElBUyB9IGZyb20gJy4vc2VydmVyLm1qcyc7Cgpjb25z
dCBsb2NhdGlvbiA9IHBhdGguZGlybmFtZShmaWxlVVJMVG9QYXRoKGltcG9ydC5tZXRhLnVybCkpOwpjb25zdCBob21lID0gYXdh
aXQgZnMucmVhbHBhdGgob3MuaG9tZWRpcigpKTsKY29uc3Qgc3RhdGUgPSBwYXRoLmpvaW4oaG9tZSwgJy5jcm9zcycpOwpjb25z
dCBhcHBzUm9vdCA9IHBhdGguam9pbihzdGF0ZSwgJ2FwcHMnKTsKY29uc3QgY29tbWFuZCA9IHByb2Nlc3MuYXJndlsyXSB8fCAn
aGVscCc7CnRyeSB7CiAgaWYgKGNvbW1hbmQgPT09ICdzZXR1cCcpIHsKICAgIGF3YWl0IGZzLm1rZGlyKGFwcHNSb290LCB7IHJl
Y3Vyc2l2ZTogdHJ1ZSwgbW9kZTogMG83MDAgfSk7CiAgICBhd2FpdCBmcy5ta2RpcihwYXRoLmpvaW4oc3RhdGUsICdydW4nKSwg
eyByZWN1cnNpdmU6IHRydWUsIG1vZGU6IDBvNzAwIH0pOwogICAgdHJ5IHsgYXdhaXQgZnMuY29weUZpbGUocGF0aC5qb2luKGxv
Y2F0aW9uLCAnQUdFTlRTLm1kJyksIHBhdGguam9pbihzdGF0ZSwgJ0FHRU5UUy5tZCcpLCBmcy5jb25zdGFudHMuQ09QWUZJTEVf
RVhDTCk7IH0KICAgIGNhdGNoIChlcnJvcikgeyBpZiAoZXJyb3IuY29kZSAhPT0gJ0VFWElTVCcpIHRocm93IGVycm9yOyB9CiAg
ICBsZXQgaW5zdGFsbGVkID0gdHJ1ZTsKICAgIHRyeSB7IGF3YWl0IGZzLmxzdGF0KHBhdGguam9pbihhcHBzUm9vdCwgJ2ZpbGVz
JykpOyB9CiAgICBjYXRjaCAoZXJyb3IpIHsgaWYgKGVycm9yLmNvZGUgIT09ICdFTk9FTlQnKSB0aHJvdyBlcnJvcjsgaW5zdGFs
bGVkID0gZmFsc2U7IH0KICAgIGlmICghaW5zdGFsbGVkKSBhd2FpdCBmcy5jcChwYXRoLmpvaW4obG9jYXRpb24sICdmaWxlcycp
LCBwYXRoLmpvaW4oYXBwc1Jvb3QsICdmaWxlcycpLCB7IHJlY3Vyc2l2ZTogdHJ1ZSwgZXJyb3JPbkV4aXN0OiB0cnVlLCBmb3Jj
ZTogZmFsc2UgfSk7CiAgICBjb25zb2xlLmxvZyhgQ3Jvc3MgQXBwczogJHthcHBzUm9vdH1cbkZpbGVzOiBodHRwOi8vZmlsZXMu
bG9jYWxob3N0OiR7UE9SVH1gKTsKICB9IGVsc2UgaWYgKGNvbW1hbmQgPT09ICdzZXJ2ZScpIHsKICAgIGlmIChwcm9jZXNzLmdl
dHVpZD8uKCkgPT09IDApIHRocm93IG5ldyBFcnJvcignUnVuIENyb3NzIEFwcHMgYXMgY2hyb25vcywgbm90IHJvb3QnKTsKICAg
IGF3YWl0IGZzLm1rZGlyKHBhdGguam9pbihzdGF0ZSwgJ3J1bicpLCB7IHJlY3Vyc2l2ZTogdHJ1ZSwgbW9kZTogMG83MDAgfSk7
CiAgICBjb25zdCBzZXJ2ZXIgPSBjcmVhdGVBcHBzU2VydmVyKHsgaG9tZSwgYXBwc1Jvb3QgfSk7CiAgICBhd2FpdCBuZXcgUHJv
bWlzZSgocmVzb2x2ZSwgcmVqZWN0KSA9PiB7CiAgICAgIHNlcnZlci5vbmNlKCdlcnJvcicsIHJlamVjdCk7CiAgICAgIHNlcnZl
ci5saXN0ZW4oUE9SVCwgJzEyNy4wLjAuMScsIHJlc29sdmUpOwogICAgfSk7CiAgICBjb25zdCBwaWRGaWxlID0gcGF0aC5qb2lu
KHN0YXRlLCAncnVuL2FwcHMucGlkJyk7CiAgICBhd2FpdCBmcy53cml0ZUZpbGUocGlkRmlsZSwgYCR7cHJvY2Vzcy5waWR9XG5g
LCB7IG1vZGU6IDBvNjAwIH0pOwogICAgY29uc29sZS5sb2coYENyb3NzIEFwcHMgbGlzdGVuaW5nIG9uIDEyNy4wLjAuMToke1BP
UlR9ICgke2FwcHNSb290fSlgKTsKICAgIGxldCBzdG9wcGluZyA9IGZhbHNlOwogICAgY29uc3Qgc3RvcCA9IGFzeW5jICgpID0+
IHsKICAgICAgaWYgKHN0b3BwaW5nKSByZXR1cm47CiAgICAgIHN0b3BwaW5nID0gdHJ1ZTsKICAgICAgc2VydmVyLmNsb3NlKCk7
IHNlcnZlci5jbG9zZUFsbENvbm5lY3Rpb25zKCk7CiAgICAgIGF3YWl0IGZzLnJtKHBpZEZpbGUsIHsgZm9yY2U6IHRydWUgfSk7
CiAgICB9OwogICAgcHJvY2Vzcy5vbignU0lHVEVSTScsIHN0b3ApOyBwcm9jZXNzLm9uKCdTSUdJTlQnLCBzdG9wKTsKICB9IGVs
c2UgaWYgKGNvbW1hbmQgPT09ICdjcmVhdGUnKSB7CiAgICBjb25zdCBhbGlhcyA9IHByb2Nlc3MuYXJndlszXTsKICAgIGlmICgh
YWxpYXMgfHwgIUFMSUFTLnRlc3QoYWxpYXMpIHx8IGFsaWFzLmxlbmd0aCA+IDYzKSB0aHJvdyBuZXcgRXJyb3IoJ1VzYWdlOiBj
cm9zcy1hcHBzIGNyZWF0ZSA8bG93ZXJjYXNlLWFsaWFzPiBbZGlyZWN0b3J5XScpOwogICAgY29uc3QgdGFyZ2V0ID0gcGF0aC5y
ZXNvbHZlKHByb2Nlc3MuYXJndls0XSB8fCBhbGlhcyk7CiAgICBhd2FpdCBmcy5ta2Rpcih0YXJnZXQpOyAvLyBOZXZlciBvdmVy
d3JpdGUgYW4gZXhpc3RpbmcgcHJvamVjdC4KICAgIGF3YWl0IGZzLmNvcHlGaWxlKHBhdGguam9pbihsb2NhdGlvbiwgJ0FHRU5U
Uy5tZCcpLCBwYXRoLmpvaW4odGFyZ2V0LCAnQUdFTlRTLm1kJykpOwogICAgYXdhaXQgZnMud3JpdGVGaWxlKHBhdGguam9pbih0
YXJnZXQsICdwYWNrYWdlLmpzb24nKSwgSlNPTi5zdHJpbmdpZnkoeyBuYW1lOiBhbGlhcywgcHJpdmF0ZTogdHJ1ZSwgdHlwZTog
J21vZHVsZScsIHNjcmlwdHM6IHsgYnVpbGQ6ICd2aXRlIGJ1aWxkJywgZGV2OiAndml0ZScgfSwgZGV2RGVwZW5kZW5jaWVzOiB7
IHZpdGU6ICdeNy4zLjEnLCAndml0ZS1wbHVnaW4tY3Jvc3MnOiAnZmlsZTovdXNyL2xvY2FsL2xpYi92aXRlLXBsdWdpbi1jcm9z
cycgfSB9LCBudWxsLCAyKSArICdcbicpOwogICAgYXdhaXQgZnMud3JpdGVGaWxlKHBhdGguam9pbih0YXJnZXQsICcubnBtcmMn
KSwgJ2luc3RhbGwtbGlua3M9dHJ1ZVxuJyk7CiAgICBhd2FpdCBmcy53cml0ZUZpbGUocGF0aC5qb2luKHRhcmdldCwgJ3ZpdGUu
Y29uZmlnLmpzJyksIGBpbXBvcnQgeyBkZWZpbmVDb25maWcgfSBmcm9tICd2aXRlJztcbmltcG9ydCBjcm9zcyBmcm9tICd2aXRl
LXBsdWdpbi1jcm9zcyc7XG5leHBvcnQgZGVmYXVsdCBkZWZpbmVDb25maWcoeyBwbHVnaW5zOiBbY3Jvc3MoeyBhbGlhczogJHtK
U09OLnN0cmluZ2lmeShhbGlhcyl9LCBwZXJtaXNzaW9uczoge30gfSldIH0pO1xuYCk7CiAgICBhd2FpdCBmcy53cml0ZUZpbGUo
cGF0aC5qb2luKHRhcmdldCwgJ2luZGV4Lmh0bWwnKSwgYDwhZG9jdHlwZSBodG1sPjxodG1sIGxhbmc9ImphIj48aGVhZD48bWV0
YSBjaGFyc2V0PSJ1dGYtOCI+PG1ldGEgbmFtZT0idmlld3BvcnQiIGNvbnRlbnQ9IndpZHRoPWRldmljZS13aWR0aCxpbml0aWFs
LXNjYWxlPTEiPjx0aXRsZT4ke2FsaWFzfTwvdGl0bGU+PC9oZWFkPjxib2R5PjxoMT4ke2FsaWFzfTwvaDE+PHA+Q3Jvc3MgQXBw
PC9wPjxzY3JpcHQgdHlwZT0ibW9kdWxlIiBzcmM9Ii9zcmMvbWFpbi5qcyI+PC9zY3JpcHQ+PC9ib2R5PjwvaHRtbD5cbmApOwog
ICAgYXdhaXQgZnMubWtkaXIocGF0aC5qb2luKHRhcmdldCwgJ3NyYycpKTsKICAgIGF3YWl0IGZzLndyaXRlRmlsZShwYXRoLmpv
aW4odGFyZ2V0LCAnc3JjL21haW4uanMnKSwgYGltcG9ydCB7IGNyb3NzIH0gZnJvbSAndml0ZS1wbHVnaW4tY3Jvc3MvY2xpZW50
JztcbmNvbnNvbGUubG9nKGF3YWl0IGNyb3NzLmluZm8oKSk7XG5gKTsKICAgIGNvbnNvbGUubG9nKGBDcmVhdGVkICR7dGFyZ2V0
fVxuUnVuIG5wbSBpbnN0YWxsICYmIG5wbSBydW4gYnVpbGQgaW4gdGhhdCBkaXJlY3RvcnkuXG5PcGVuIGh0dHA6Ly8ke2FsaWFz
fS5sb2NhbGhvc3Q6JHtQT1JUfWApOwogIH0gZWxzZSBpZiAoY29tbWFuZCA9PT0gJ2xpc3QnKSB7CiAgICBmb3IgKGNvbnN0IGVu
dHJ5IG9mIGF3YWl0IGZzLnJlYWRkaXIoYXBwc1Jvb3QsIHsgd2l0aEZpbGVUeXBlczogdHJ1ZSB9KSkgewogICAgICBpZiAoZW50
cnkuaXNEaXJlY3RvcnkoKSAmJiBBTElBUy50ZXN0KGVudHJ5Lm5hbWUpKSBjb25zb2xlLmxvZyhgJHtlbnRyeS5uYW1lfVx0aHR0
cDovLyR7ZW50cnkubmFtZX0ubG9jYWxob3N0OiR7UE9SVH1gKTsKICAgIH0KICB9IGVsc2UgaWYgKGNvbW1hbmQgPT09ICdoZWxw
JyB8fCBjb21tYW5kID09PSAnLS1oZWxwJyB8fCBjb21tYW5kID09PSAnLWgnKSB7CiAgICBjb25zb2xlLmxvZygnVXNhZ2U6IGNy
b3NzLWFwcHMge2NyZWF0ZSBBTElBUyBbRElSRUNUT1JZXXxsaXN0fHNlcnZlfHNldHVwfVxuQ3Jvc3Mgc3RhcnRzIHRoZSBsb29w
YmFjayBBcHBzIGRhZW1vbiBhdXRvbWF0aWNhbGx5LiBBcHAgYnVpbGRzIGluc3RhbGwgaW50byB+Ly5jcm9zcy9hcHBzLzxhbGlh
cz4uJyk7CiAgfSBlbHNlIHRocm93IG5ldyBFcnJvcihgVW5rbm93biBjb21tYW5kOiAke2NvbW1hbmR9YCk7Cn0gY2F0Y2ggKGVy
cm9yKSB7CiAgY29uc29sZS5lcnJvcihgY3Jvc3MtYXBwczogJHtlcnJvci5tZXNzYWdlfWApOwogIHByb2Nlc3MuZXhpdENvZGUg
PSAxOwp9Cg==
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/package.json" >/dev/null
ewogICJuYW1lIjogIkBjcm9zcy9hcHBzIiwKICAidmVyc2lvbiI6ICIwLjEuMCIsCiAgInR5cGUiOiAibW9kdWxlIiwKICAicHJp
dmF0ZSI6IHRydWUsCiAgImJpbiI6IHsgImNyb3NzLWFwcHMiOiAiY2xpLm1qcyIgfSwKICAiZW5naW5lcyI6IHsgIm5vZGUiOiAi
Pj0yMi4xMi4wIiB9Cn0K
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/AGENTS.md" >/dev/null
IyBDcm9zcyBBcHAg44KS5a6f6KOF44GZ44KL44Kz44O844OH44Kj44Oz44Kw44Ko44O844K444Kn44Oz44OI44G4CgojIyDplovn
mbrjga7lp4vjgoHmlrkKCkNyb3NzIOWGheOBriBgY3Jvc3MtYXBwcyBjcmVhdGUgbXktYXBwYCDjgacgVml0ZSDjg5fjg63jgrjj
gqfjgq/jg4jjgpLkvZzmiJDjgZnjgovjgIIK44OX44Ot44K444Kn44Kv44OI5YaF44GnIGBucG0gaW5zdGFsbGDjgIFgbnBtIHJ1
biBidWlsZGAg44KS5a6f6KGM44GZ44KL44CCClNESyDjga/jg63jg7zjgqvjg6vjga4gYC91c3IvbG9jYWwvbGliL3ZpdGUtcGx1
Z2luLWNyb3NzYCDjgYvjgonliKnnlKjjgafjgY3jgovjgIIKYC5ucG1yY2Ag44GuIGBpbnN0YWxsLWxpbmtzPXRydWVgIOOCkuS/
neOBoeOAgeODkeODg+OCseODvOOCuOOCkuODl+ODreOCuOOCp+OCr+ODiOOBq+OCs+ODlOODvOOBl+OBpuWei+OBqCBwZWVyIGRl
cGVuZGVuY3kg44KS6Kej5rG644GZ44KL44CCCgrml6LlrZjjg5fjg63jgrjjgqfjgq/jg4jjgafjga/mrKHjga7jgojjgYbjgavo
qK3lrprjgZnjgovjgIIKCmBgYGpzCmltcG9ydCB7IGRlZmluZUNvbmZpZyB9IGZyb20gJ3ZpdGUnOwppbXBvcnQgY3Jvc3MgZnJv
bSAndml0ZS1wbHVnaW4tY3Jvc3MnOwoKZXhwb3J0IGRlZmF1bHQgZGVmaW5lQ29uZmlnKHsKICBwbHVnaW5zOiBbY3Jvc3Moewog
ICAgYWxpYXM6ICdteS1hcHAnLAogICAgbmFtZTogJ015IEFwcCcsCiAgICBwZXJtaXNzaW9uczogeyBmaWxlczogeyByb290OiAn
TXlGaWxlcycgfSB9CiAgfSldCn0pOwpgYGAKCmFsaWFzIOOBr+iLseWwj+aWh+Wtl+OBp+Wni+OBvuOCizYz5paH5a2X5Lul5LiL
44GuIEROUyDjg6njg5njg6vjgILoi7HlsI/mloflrZfjg7vmlbDlrZfjg7vlhoXpg6jjg4/jgqTjg5Xjg7Pjga7jgb/jgIIK44OT
44Or44OJ5oiQ5p6c54mp44Gv6Ieq5YuV55qE44GrIGB+Ly5jcm9zcy9hcHBzL215LWFwcC9gIOOBq+mFjee9ruOBleOCjOOAgQpg
aHR0cDovL215LWFwcC5sb2NhbGhvc3Q6MzIyMjFgIOOBp+mWi+OBkeOCi+OAguODluODqeOCpuOCtuODvOOBruOCpOODs+OCueOD
iOODvOODq+aTjeS9nOOBpyBQV0Eg44Go44GX44Gm6L+95Yqg44GZ44KL44CCClZpdGUg6ZaL55m644K144O844OQ44O844GuIE9y
aWdpbiDjga8gQVBJIOOBruioseWPr+WvvuixoeOBq+OBquOCieOBquOBhOOBruOBp+OAgeODjeOCpOODhuOCo+ODlumAo+aQuuOB
r+ODk+ODq+ODieW+jOOBriBVUkwg44Gn5qSc6Ki844GZ44KL44CCCuOCveODvOOCueOBr+mFjee9ruWFiOOBqOOBr+WIpeOBruOD
h+OCo+ODrOOCr+ODiOODquOBp+euoeeQhuOBmeOCi+OAggoKIyMg44ON44Kk44OG44Kj44OWIEFQSQoKYHZpdGUtcGx1Z2luLWNy
b3NzL2NsaWVudGAg44KS5L2/55So44GZ44KL44CCQVBJIOOBruWbuuWumiBVUkwg44GvIGBodHRwOi8vMTI3LjAuMC4xOjMyMjIx
L2FwaWDjgIIK44OW44Op44Km44K244O844GM5LuY44GR44KLIE9yaWdpbiDjgpLlgb3oo4XjgZfjgZ/jgorjgIHjgrXjg7zjg5Dj
g7zjga7mpJzoqLzjgpLnt6njgoHjgZ/jgorjgZfjgarjgYTjgIIKCmBgYGpzCmltcG9ydCB7IGNyb3NzLCBmaWxlcywgc3RkaW8g
fSBmcm9tICd2aXRlLXBsdWdpbi1jcm9zcy9jbGllbnQnOwphd2FpdCBjcm9zcy5pbmZvKCk7CmNvbnN0IGVudHJpZXMgPSBhd2Fp
dCBmaWxlcy5saXN0KCcnKTsKY29uc3QgdGV4dCA9IGF3YWl0IGZpbGVzLnJlYWQoJ25vdGVzLnR4dCcpOwphd2FpdCBmaWxlcy53
cml0ZSgnbm90ZXMudHh0JywgdGV4dCArICdcbicpOwphd2FpdCBmaWxlcy5ta2RpcignZHJhZnRzJyk7CmBgYAoK44OR44K544Gv
IGBwZXJtaXNzaW9ucy5maWxlcy5yb290YCDjgYvjgonjga7nm7jlr77jg5HjgrnjgIIKYHJvb3Q6ICcuJ2Ag44GvIEhPTUUg5YWo
5L2T44Gu5Y+v6KaW44OV44Kh44Kk44Or44G444Gu44Ki44Kv44K744K544KS5piO56S655qE44Gr5LiO44GI44KL44CCCuODleOC
oeOCpOODq+OBryBVVEYtOOOAgTEgTWlCIOS7peS4i+OAguODkOOCpOODiuODqueUqCBBUEkg44Gn44Gv44Gq44GE44CCCue1tuWv
vuODkeOCueOAgWAuLmDjgIHpmqDjgZfjg5HjgrnjgIHjgrfjg7Pjg5zjg6rjg4Pjgq/jg6rjg7Pjgq/jga/kvb/jgo/jgarjgYTj
gIIK5pei5a2Y44OV44Kh44Kk44Or44Gu5L+d5a2Y5YmN44Gr57eo6ZuG5YaF5a6544KS56K66KqN44GX44CB5pyq5L+d5a2Y44OH
44O844K/44KS5LiN55So5oSP44Gr5o2o44Gm44Gq44GE44CCCgpzdGRpbyDjgYzlv4XopoHjgarjgqLjg5fjg6rjgaDjgZEgYHBl
cm1pc3Npb25zOiB7IHN0ZGlvOiB0cnVlIH1gIOOCkuaMh+WumuOBmeOCi+OAggrjgZPjgozjga8gQ3Jvc3Mg44Om44O844K244O8
44Gu5Lu75oSP44Kz44Oe44Oz44OJ44KS5a6f6KGM44Gn44GN44KL5qip6ZmQ44Gn44GC44KK44CB44OV44Kh44Kk44OrIEFQSSDj
ga7nr4Tlm7LjgpLotorjgYjjgovjgIIK44Om44O844K244O85YWl5Yqb44KS44K344Kn44Or5paH5a2X5YiX44G46YCj57WQ44Gb
44Ga44CB44Kz44Oe44Oz44OJ44Go5byV5pWw6YWN5YiX44KS5Yil44CF44Gr5rih44GZ44CCCgpgYGBqcwpjb25zdCBwcm9jZXNz
ID0gYXdhaXQgc3RkaW8uc3Bhd24oJ2NhdCcpOwp0cnkgewogIGF3YWl0IHByb2Nlc3Mud3JpdGUoJ2hlbGxvXG4nLCB7IGVuZDog
dHJ1ZSB9KTsKICBsZXQgcmVzdWx0OwogIGRvIHsKICAgIHJlc3VsdCA9IGF3YWl0IHByb2Nlc3MucG9sbCgpOwogICAgZm9yIChj
b25zdCBldmVudCBvZiByZXN1bHQuZXZlbnRzKSBjb25zb2xlLmxvZyhldmVudC5zdHJlYW0sIGV2ZW50LmRhdGEpOwogICAgaWYg
KHJlc3VsdC50cnVuY2F0ZWQpIGNvbnNvbGUud2Fybign5Y+k44GE5Ye65Yqb44GM56C05qOE44GV44KM44G+44GX44GfJyk7CiAg
ICBpZiAocmVzdWx0LnJ1bm5pbmcpIGF3YWl0IG5ldyBQcm9taXNlKHJlc29sdmUgPT4gc2V0VGltZW91dChyZXNvbHZlLCAxMDAp
KTsKICB9IHdoaWxlIChyZXN1bHQucnVubmluZyk7Cn0gZmluYWxseSB7CiAgYXdhaXQgcHJvY2Vzcy5raWxsKCk7Cn0KYGBgCgpg
cG9sbCgpYCDjga8x44K744OD44K344On44Oz44Gr44Gk44GN6aCG5qyh5ZG844Gz5Ye644GZ44CC57WC5LqG5b6M44KCIGBraWxs
KClgIOOBp+OCu+ODg+OCt+ODp+ODs+OCkuino+aUvuOBmeOCi+OAggrlh7rlipvjg5Djg4Pjg5XjgqHjga8xIE1pQuOAgeOCouOD
l+ODquOBlOOBqOOBqzjjgrvjg4Pjgrfjg6fjg7Pjgb7jgafjgII15YiG6ZaT6YCa5L+h44GX44Gq44GE44K744OD44K344On44Oz
44GoMeaZgumWk+OCkui2iuOBiOOCi+OCu+ODg+OCt+ODp+ODs+OBr+egtOajhOOBleOCjOOCi+OAggrpgJrkv6HkuK3mlq3jg7vm
qKnpmZDmi5LlkKbjg7tDcm9zcyDlgZzmraLmmYLjga/jgIHjg6bjg7zjgrbjg7zjgavoqq3jgoHjgovjgqjjg6njg7zjgpLooajn
pLrjgZnjgovjgIIKCiMjIFBXQSDjgajjgrvjgq3jg6Xjg6rjg4bjgqMKCi0g44OX44Op44Kw44Kk44Oz44GMIG1hbmlmZXN044CB
MTkyLzUxMnB4IOOCouOCpOOCs+ODs+OAgVNlcnZpY2UgV29ya2VyIOOCkueUn+aIkOOBmeOCi+OAguS6iOe0hOODleOCoeOCpOOD
q+WQjeOCkuS4iuabuOOBjeOBl+OBquOBhOOAggotIEFQSSDjg6zjgrnjg53jg7PjgrnjgIHlgIvkurrjg5XjgqHjgqTjg6vjgIFz
dGRpbyDlh7rlipvjgpIgU2VydmljZSBXb3JrZXIg44Gr44Kt44Oj44OD44K344Ol44GX44Gq44GE44CCCi0g44K544Kv44Oq44OX
44OI44Gv5ZCM5LiAIE9yaWdpbiDjga7lpJbpg6jjg5XjgqHjgqTjg6vjgavnva7jgY/jgILjgqTjg7Pjg6njgqTjg7Pjgrnjgq/j
g6rjg5fjg4jjgIFldmFs44CBQ0ROIOOCueOCr+ODquODl+ODiOOBryBDU1Ag44Gn56aB5q2i44GV44KM44KL44CCCi0gSFRUUChT
KSDjga7liKXjgrXjgqTjg4jjgpJpZnJhbWXjgavln4vjgoHjgZ/jgorjgIHnrKzkuInogIXjgrnjgq/jg6rjg5fjg4jjgpLoqq3j
gb/ovrzjgpPjgaDjgorjgZfjgabjg43jgqTjg4bjgqPjg5bmqKnpmZDjgpLmuKHjgZXjgarjgYTjgIIKLSDjgqLjg5fjg6rjga/k
v6HpoLzjgZXjgozjgZ/jg63jg7zjgqvjg6vjgrPjg7zjg4njgIJPcmlnaW4g5qSc6Ki844Gv44OW44Op44Km44K244O844Gu5aSW
6YOo44K144Kk44OI44GL44KJ44Gu44Ki44Kv44K744K544KS6Ziy44GQ5LuV57WE44G/44Gn44CB5ZCM44GY44Om44O844K244O8
44Gu44Ot44O844Kr44Or44OX44Ot44Kw44Op44Og44KS6ZqU6Zui44GZ44KL5LuV57WE44G/44Gn44Gv44Gq44GE44CCCi0g56eY
5a+G44O7U1NIIOOCreODvOODu25vZGVfbW9kdWxlc+ODu+OCveODvOOCueODnuODg+ODl+ODu+mWi+eZuueUqOODleOCoeOCpOOD
q+OCkuWFrOmWi+ODh+OCo+ODrOOCr+ODiOODquOBq+mFjee9ruOBl+OBquOBhOOAggotIENJIOOBp+OBryBgZGVwbG95OiBmYWxz
ZWAg44KS5oyH5a6a44GX44CB5a6f6Zqb44GuIEhPTUUg44KS5aSJ5pu044GX44Gq44GE44CCCgrlpInmm7Tlvozjga/jg5Pjg6vj
g4njgIHlnovmpJzmn7vjgIHlr77osaHmqZ/og73jga7lrp/li5XkvZzjgpLnorroqo3jgZnjgovjgILphY3luIMgVVJMIOOBp+ih
qOekuuODu+S/neWtmOODu+OCqOODqeODvOihqOekuuOCkueiuuiqjeOBl+OAgUNocm9tZU9T44Gn44GuIFBXQSDjgqTjg7Pjgrnj
g4jjg7zjg6vjga7mnKrmpJzoqLzpg6jliIbjgpLmmI7npLrjgZnjgovjgIIK
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/vite-plugin-cross/index.mjs" >/dev/null
aW1wb3J0ICogYXMgZnMgZnJvbSAnbm9kZTpmcy9wcm9taXNlcyc7CmltcG9ydCBvcyBmcm9tICdub2RlOm9zJzsKaW1wb3J0IHBh
dGggZnJvbSAnbm9kZTpwYXRoJzsKaW1wb3J0IHsgcmFuZG9tVVVJRCwgY3JlYXRlSGFzaCB9IGZyb20gJ25vZGU6Y3J5cHRvJzsK
aW1wb3J0IHsgcHdhQXNzZXRzIH0gZnJvbSAnLi9wd2EubWpzJzsKCmNvbnN0IGFsaWFzUGF0dGVybiA9IC9eW2Etel1bYS16MC05
XSooPzotW2EtejAtOV0rKSokLzsKZXhwb3J0IGZ1bmN0aW9uIHZhbGlkYXRlT3B0aW9ucyhvcHRpb25zKSB7CiAgaWYgKCFvcHRp
b25zIHx8ICFhbGlhc1BhdHRlcm4udGVzdChvcHRpb25zLmFsaWFzKSB8fCBvcHRpb25zLmFsaWFzLmxlbmd0aCA+IDYzKSB0aHJv
dyBuZXcgRXJyb3IoJ0Nyb3NzIGFsaWFzIG11c3QgYmUgYSBsb3dlcmNhc2UgRE5TIGxhYmVsIGJlZ2lubmluZyB3aXRoIGEgbGV0
dGVyJyk7CiAgY29uc3QgcGVybWlzc2lvbnMgPSBvcHRpb25zLnBlcm1pc3Npb25zID8/IHt9OwogIGlmIChwZXJtaXNzaW9ucy5z
dGRpbyAhPT0gdW5kZWZpbmVkICYmIHR5cGVvZiBwZXJtaXNzaW9ucy5zdGRpbyAhPT0gJ2Jvb2xlYW4nKSB0aHJvdyBuZXcgRXJy
b3IoJ3Blcm1pc3Npb25zLnN0ZGlvIG11c3QgYmUgYSBib29sZWFuJyk7CiAgaWYgKHBlcm1pc3Npb25zLmZpbGVzICE9PSB1bmRl
ZmluZWQgJiYgcGVybWlzc2lvbnMuZmlsZXMgIT09IGZhbHNlKSB7CiAgICBjb25zdCByb290ID0gcGVybWlzc2lvbnMuZmlsZXM/
LnJvb3Q7CiAgICBpZiAodHlwZW9mIHJvb3QgIT09ICdzdHJpbmcnIHx8ICFyb290IHx8IChyb290ICE9PSAnLicgJiYgKHBhdGgu
aXNBYnNvbHV0ZShyb290KSB8fCByb290LmluY2x1ZGVzKCdcXCcpIHx8IHJvb3QuaW5jbHVkZXMoJ1wwJykgfHwgcm9vdC5zcGxp
dCgnLycpLnNvbWUocCA9PiAhcCB8fCBwLnN0YXJ0c1dpdGgoJy4nKSkpKSkgdGhyb3cgbmV3IEVycm9yKCdwZXJtaXNzaW9ucy5m
aWxlcy5yb290IG11c3QgYmUgYSB2aXNpYmxlIHBhdGggcmVsYXRpdmUgdG8gSE9NRSwgb3IgIi4iJyk7CiAgfQogIGlmIChPYmpl
Y3Qua2V5cyhwZXJtaXNzaW9ucykuc29tZShrZXkgPT4gIVsnZmlsZXMnLCAnc3RkaW8nXS5pbmNsdWRlcyhrZXkpKSkgdGhyb3cg
bmV3IEVycm9yKCdVbmtub3duIENyb3NzIHBlcm1pc3Npb24nKTsKICByZXR1cm4geyAuLi5vcHRpb25zLCBwZXJtaXNzaW9ucyB9
Owp9CgpleHBvcnQgYXN5bmMgZnVuY3Rpb24gZGVwbG95QXBwKHNvdXJjZSwgYXBwc0RpciwgYWxpYXMpIHsKICBpZiAoIWFsaWFz
UGF0dGVybi50ZXN0KGFsaWFzKSB8fCBhbGlhcy5sZW5ndGggPiA2MykgdGhyb3cgbmV3IEVycm9yKCdJbnZhbGlkIGFwcCBhbGlh
cycpOwogIHNvdXJjZSA9IHBhdGgucmVzb2x2ZShzb3VyY2UpOwogIGFwcHNEaXIgPSBwYXRoLnJlc29sdmUoYXBwc0Rpcik7CiAg
Y29uc3QgdGFyZ2V0ID0gcGF0aC5qb2luKGFwcHNEaXIsIGFsaWFzKTsKICBpZiAoc291cmNlID09PSBhcHBzRGlyIHx8IHNvdXJj
ZS5zdGFydHNXaXRoKGAke2FwcHNEaXJ9JHtwYXRoLnNlcH1gKSB8fCBhcHBzRGlyLnN0YXJ0c1dpdGgoYCR7c291cmNlfSR7cGF0
aC5zZXB9YCkpIHRocm93IG5ldyBFcnJvcignQnVpbGQgb3V0cHV0IGFuZCBhcHAgaW5zdGFsbGF0aW9uIG11c3QgYmUgc2VwYXJh
dGUgZGlyZWN0b3JpZXMnKTsKICBhd2FpdCBmcy5ta2RpcihhcHBzRGlyLCB7IHJlY3Vyc2l2ZTogdHJ1ZSwgbW9kZTogMG83MDAg
fSk7CiAgaWYgKChhd2FpdCBmcy5sc3RhdChhcHBzRGlyKSkuaXNTeW1ib2xpY0xpbmsoKSkgdGhyb3cgbmV3IEVycm9yKCdBcHAg
ZGlyZWN0b3J5IG11c3Qgbm90IGJlIGEgc3ltbGluaycpOwogIGNvbnN0IGxvY2sgPSBwYXRoLmpvaW4oYXBwc0RpciwgYC5sb2Nr
LSR7YWxpYXN9YCk7CiAgYXdhaXQgZnMubWtkaXIobG9jaywgeyBtb2RlOiAwbzcwMCB9KTsKICBjb25zdCBzdGFnaW5nID0gcGF0
aC5qb2luKGFwcHNEaXIsIGAuc3RhZ2UtJHthbGlhc30tJHtyYW5kb21VVUlEKCl9YCk7CiAgY29uc3QgcHJldmlvdXMgPSBwYXRo
LmpvaW4oYXBwc0RpciwgYC5wcmV2aW91cy0ke2FsaWFzfS0ke3JhbmRvbVVVSUQoKX1gKTsKICBsZXQgbW92ZWQgPSBmYWxzZTsK
ICB0cnkgewogICAgbGV0IHN0YXQ7CiAgICB0cnkgeyBzdGF0ID0gYXdhaXQgZnMubHN0YXQodGFyZ2V0KTsgfQogICAgY2F0Y2gg
KGVycm9yKSB7IGlmIChlcnJvci5jb2RlICE9PSAnRU5PRU5UJykgdGhyb3cgZXJyb3I7IH0KICAgIGlmIChzdGF0KSB7CiAgICAg
IGlmICghc3RhdC5pc0RpcmVjdG9yeSgpIHx8IHN0YXQuaXNTeW1ib2xpY0xpbmsoKSkgdGhyb3cgbmV3IEVycm9yKCdSZWZ1c2lu
ZyB0byByZXBsYWNlIGEgbm9uLWRpcmVjdG9yeSBvciBzeW1saW5rIGFwcCcpOwogICAgICBjb25zdCBtYW5pZmVzdCA9IEpTT04u
cGFyc2UoYXdhaXQgZnMucmVhZEZpbGUocGF0aC5qb2luKHRhcmdldCwgJ2Nyb3NzLWFwcC5qc29uJyksICd1dGY4JykpOwogICAg
ICBpZiAobWFuaWZlc3QuYWxpYXMgIT09IGFsaWFzKSB0aHJvdyBuZXcgRXJyb3IoJ1JlZnVzaW5nIHRvIHJlcGxhY2UgYW4gdW5t
YW5hZ2VkIGFwcCBkaXJlY3RvcnknKTsKICAgIH0KICAgIGF3YWl0IGZzLmNwKHNvdXJjZSwgc3RhZ2luZywgeyByZWN1cnNpdmU6
IHRydWUsIGRlcmVmZXJlbmNlOiBmYWxzZSwgZmlsdGVyOiBhc3luYyBlbnRyeSA9PiB7CiAgICAgIGlmICgoYXdhaXQgZnMubHN0
YXQoZW50cnkpKS5pc1N5bWJvbGljTGluaygpKSB0aHJvdyBuZXcgRXJyb3IoJ0FwcCBidW5kbGVzIG1heSBub3QgY29udGFpbiBz
eW1saW5rcycpOwogICAgICByZXR1cm4gdHJ1ZTsKICAgIH0gfSk7CiAgICBjb25zdCBtYW5pZmVzdCA9IEpTT04ucGFyc2UoYXdh
aXQgZnMucmVhZEZpbGUocGF0aC5qb2luKHN0YWdpbmcsICdjcm9zcy1hcHAuanNvbicpLCAndXRmOCcpKTsKICAgIGlmIChtYW5p
ZmVzdC5hbGlhcyAhPT0gYWxpYXMpIHRocm93IG5ldyBFcnJvcignQnVpbGQgbWFuaWZlc3QgYWxpYXMgbWlzbWF0Y2gnKTsKICAg
IHRyeSB7IGF3YWl0IGZzLnJlbmFtZSh0YXJnZXQsIHByZXZpb3VzKTsgbW92ZWQgPSB0cnVlOyB9CiAgICBjYXRjaCAoZXJyb3Ip
IHsgaWYgKGVycm9yLmNvZGUgIT09ICdFTk9FTlQnKSB0aHJvdyBlcnJvcjsgfQogICAgdHJ5IHsgYXdhaXQgZnMucmVuYW1lKHN0
YWdpbmcsIHRhcmdldCk7IH0KICAgIGNhdGNoIChlcnJvcikgeyBpZiAobW92ZWQpIHsgYXdhaXQgZnMucmVuYW1lKHByZXZpb3Vz
LCB0YXJnZXQpOyBtb3ZlZCA9IGZhbHNlOyB9IHRocm93IGVycm9yOyB9CiAgICBpZiAobW92ZWQpIGF3YWl0IGZzLnJtKHByZXZp
b3VzLCB7IHJlY3Vyc2l2ZTogdHJ1ZSwgZm9yY2U6IHRydWUgfSk7CiAgfSBmaW5hbGx5IHsKICAgIGF3YWl0IGZzLnJtKHN0YWdp
bmcsIHsgcmVjdXJzaXZlOiB0cnVlLCBmb3JjZTogdHJ1ZSB9KTsKICAgIGF3YWl0IGZzLnJtKGxvY2ssIHsgcmVjdXJzaXZlOiB0
cnVlLCBmb3JjZTogdHJ1ZSB9KTsKICB9Cn0KCmV4cG9ydCBkZWZhdWx0IGZ1bmN0aW9uIGNyb3NzKG9wdGlvbnMpIHsKICBjb25z
dCBjb25maWcgPSB2YWxpZGF0ZU9wdGlvbnMob3B0aW9ucyk7CiAgbGV0IHJlc29sdmVkOwogIHJldHVybiB7CiAgICBuYW1lOiAn
dml0ZS1wbHVnaW4tY3Jvc3MnLAogICAgZW5mb3JjZTogJ3Bvc3QnLAogICAgYXBwbHk6ICdidWlsZCcsCiAgICBjb25maWcoKSB7
IHJldHVybiB7IGJhc2U6ICcvJyB9OyB9LAogICAgY29uZmlnUmVzb2x2ZWQodmFsdWUpIHsKICAgICAgcmVzb2x2ZWQgPSB2YWx1
ZTsKICAgICAgaWYgKHZhbHVlLmJhc2UgIT09ICcvJyB8fCB2YWx1ZS5idWlsZC5zc3IgfHwgdmFsdWUuYnVpbGQubGliKSB0aHJv
dyBuZXcgRXJyb3IoJ0Nyb3NzIEFwcHMgcmVxdWlyZSBhIGNsaWVudCBIVE1MIGJ1aWxkIHdpdGggYmFzZSAiLyInKTsKICAgIH0s
CiAgICB0cmFuc2Zvcm1JbmRleEh0bWw6IHsKICAgICAgb3JkZXI6ICdwb3N0JywKICAgICAgaGFuZGxlcigpIHsgcmV0dXJuIFsK
ICAgICAgICB7IHRhZzogJ2xpbmsnLCBhdHRyczogeyByZWw6ICdtYW5pZmVzdCcsIGhyZWY6ICcvbWFuaWZlc3Qud2VibWFuaWZl
c3QnIH0sIGluamVjdFRvOiAnaGVhZCcgfSwKICAgICAgICB7IHRhZzogJ21ldGEnLCBhdHRyczogeyBuYW1lOiAndGhlbWUtY29s
b3InLCBjb250ZW50OiBjb25maWcudGhlbWVDb2xvciB8fCAnIzE5MzA0MicgfSwgaW5qZWN0VG86ICdoZWFkJyB9LAogICAgICAg
IHsgdGFnOiAnc2NyaXB0JywgYXR0cnM6IHsgc3JjOiAnL2Nyb3NzLXJlZ2lzdGVyLmpzJywgZGVmZXI6IHRydWUgfSwgaW5qZWN0
VG86ICdoZWFkJyB9CiAgICAgIF07IH0KICAgIH0sCiAgICBnZW5lcmF0ZUJ1bmRsZShfb3B0aW9ucywgYnVuZGxlKSB7CiAgICAg
IGlmICghYnVuZGxlWydpbmRleC5odG1sJ10pIHRocm93IG5ldyBFcnJvcignQ3Jvc3MgQXBwcyByZXF1aXJlIGFuIGluZGV4Lmh0
bWwgZW50cnknKTsKICAgICAgY29uc3QgaGFzaCA9IGNyZWF0ZUhhc2goJ3NoYTI1NicpOwogICAgICBmb3IgKGNvbnN0IG5hbWUg
b2YgT2JqZWN0LmtleXMoYnVuZGxlKS5zb3J0KCkpIHsKICAgICAgICBoYXNoLnVwZGF0ZShuYW1lKTsgaGFzaC51cGRhdGUoYnVu
ZGxlW25hbWVdLnR5cGUgPT09ICdhc3NldCcgPyBidW5kbGVbbmFtZV0uc291cmNlIDogYnVuZGxlW25hbWVdLmNvZGUpOwogICAg
ICB9CiAgICAgIGhhc2gudXBkYXRlKEpTT04uc3RyaW5naWZ5KGNvbmZpZykpOwogICAgICBjb25zdCBhc3NldHMgPSBwd2FBc3Nl
dHMoY29uZmlnLCBPYmplY3Qua2V5cyhidW5kbGUpLCBoYXNoLmRpZ2VzdCgnaGV4Jykuc2xpY2UoMCwgMTYpKTsKICAgICAgZm9y
IChjb25zdCBbZmlsZU5hbWUsIHNvdXJjZV0gb2YgT2JqZWN0LmVudHJpZXMoYXNzZXRzKSkgewogICAgICAgIGlmIChidW5kbGVb
ZmlsZU5hbWVdKSB0aHJvdyBuZXcgRXJyb3IoYFJlc2VydmVkIENyb3NzIGFzc2V0OiAke2ZpbGVOYW1lfWApOwogICAgICAgIHRo
aXMuZW1pdEZpbGUoeyB0eXBlOiAnYXNzZXQnLCBmaWxlTmFtZSwgc291cmNlIH0pOwogICAgICB9CiAgICB9LAogICAgYXN5bmMg
d3JpdGVCdW5kbGUob3V0cHV0KSB7CiAgICAgIGlmIChjb25maWcuZGVwbG95ID09PSBmYWxzZSkgcmV0dXJuOwogICAgICBjb25z
dCBzb3VyY2UgPSBvdXRwdXQuZGlyIHx8IHBhdGgucmVzb2x2ZShyZXNvbHZlZC5yb290LCByZXNvbHZlZC5idWlsZC5vdXREaXIp
OwogICAgICBhd2FpdCBkZXBsb3lBcHAoc291cmNlLCBjb25maWcuYXBwc0RpciB8fCBwYXRoLmpvaW4ob3MuaG9tZWRpcigpLCAn
LmNyb3NzL2FwcHMnKSwgY29uZmlnLmFsaWFzKTsKICAgICAgcmVzb2x2ZWQubG9nZ2VyLmluZm8oYENyb3NzIEFwcCBpbnN0YWxs
ZWQ6IGh0dHA6Ly8ke2NvbmZpZy5hbGlhc30ubG9jYWxob3N0OjMyMjIxYCk7CiAgICB9CiAgfTsKfQo=
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/vite-plugin-cross/index.d.ts" >/dev/null
aW1wb3J0IHR5cGUgeyBQbHVnaW4gfSBmcm9tICd2aXRlJzsKZXhwb3J0IGludGVyZmFjZSBDcm9zc1Blcm1pc3Npb25zIHsKICAv
KiogRXhwbGljaXQgYWNjZXNzIHRvIHZpc2libGUgVVRGLTggZmlsZXMgdW5kZXIgdGhpcyBIT01FLXJlbGF0aXZlIHJvb3QuICov
CiAgZmlsZXM/OiBmYWxzZSB8IHsgcm9vdDogc3RyaW5nIH07CiAgLyoqIEFyYml0cmFyeSBjb21tYW5kcyBydW4gYXMgdGhlIENy
b3NzIFVuaXggdXNlcjsgdGhpcyBncmFudHMgdGhhdCB1c2VyJ3MgYXV0aG9yaXR5LiAqLwogIHN0ZGlvPzogYm9vbGVhbjsKfQpl
eHBvcnQgaW50ZXJmYWNlIENyb3NzT3B0aW9ucyB7CiAgYWxpYXM6IHN0cmluZzsKICBuYW1lPzogc3RyaW5nOwogIGRlc2NyaXB0
aW9uPzogc3RyaW5nOwogIHBlcm1pc3Npb25zPzogQ3Jvc3NQZXJtaXNzaW9uczsKICB0aGVtZUNvbG9yPzogc3RyaW5nOwogIC8q
KiBJbnN0YWxsIG9uIGJ1aWxkIGJ5IGRlZmF1bHQuIFNldCBmYWxzZSBmb3IgQ0kgYXJ0aWZhY3RzLiAqLwogIGRlcGxveT86IGJv
b2xlYW47CiAgLyoqIERlZmF1bHRzIHRvIH4vLmNyb3NzL2FwcHMuICovCiAgYXBwc0Rpcj86IHN0cmluZzsKfQpleHBvcnQgZGVm
YXVsdCBmdW5jdGlvbiBjcm9zcyhvcHRpb25zOiBDcm9zc09wdGlvbnMpOiBQbHVnaW47CmV4cG9ydCBmdW5jdGlvbiB2YWxpZGF0
ZU9wdGlvbnMob3B0aW9uczogQ3Jvc3NPcHRpb25zKTogQ3Jvc3NPcHRpb25zICYgeyBwZXJtaXNzaW9uczogQ3Jvc3NQZXJtaXNz
aW9ucyB9OwpleHBvcnQgZnVuY3Rpb24gZGVwbG95QXBwKHNvdXJjZTogc3RyaW5nLCBhcHBzRGlyOiBzdHJpbmcsIGFsaWFzOiBz
dHJpbmcpOiBQcm9taXNlPHZvaWQ+Owo=
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/vite-plugin-cross/client.mjs" >/dev/null
Y29uc3QgQVBJID0gJ2h0dHA6Ly8xMjcuMC4wLjE6MzIyMjEvYXBpJzsKZXhwb3J0IGNsYXNzIENyb3NzRXJyb3IgZXh0ZW5kcyBF
cnJvciB7CiAgY29uc3RydWN0b3Ioc3RhdHVzLCBtZXNzYWdlKSB7IHN1cGVyKG1lc3NhZ2UpOyB0aGlzLm5hbWUgPSAnQ3Jvc3NF
cnJvcic7IHRoaXMuc3RhdHVzID0gc3RhdHVzOyB9Cn0KYXN5bmMgZnVuY3Rpb24gcmVxdWVzdChlbmRwb2ludCwgbWV0aG9kID0g
J0dFVCcsIGRhdGEsIHNpZ25hbCkgewogIGNvbnN0IHJlc3BvbnNlID0gYXdhaXQgZmV0Y2goYCR7QVBJfSR7ZW5kcG9pbnR9YCwg
eyBtZXRob2QsIG1vZGU6ICdjb3JzJywgY3JlZGVudGlhbHM6ICdvbWl0JywgY2FjaGU6ICduby1zdG9yZScsIGhlYWRlcnM6IG1l
dGhvZCA9PT0gJ0dFVCcgPyB7fSA6IHsgJ0NvbnRlbnQtVHlwZSc6ICdhcHBsaWNhdGlvbi9qc29uJyB9LCBib2R5OiBkYXRhID09
PSB1bmRlZmluZWQgPyB1bmRlZmluZWQgOiBKU09OLnN0cmluZ2lmeShkYXRhKSwgc2lnbmFsIH0pOwogIGNvbnN0IHJlc3VsdCA9
IGF3YWl0IHJlc3BvbnNlLmpzb24oKTsKICBpZiAoIXJlc3BvbnNlLm9rKSB0aHJvdyBuZXcgQ3Jvc3NFcnJvcihyZXNwb25zZS5z
dGF0dXMsIHJlc3VsdC5lcnJvciB8fCAnQ3Jvc3MgQVBJIHJlcXVlc3QgZmFpbGVkJyk7CiAgcmV0dXJuIHJlc3VsdDsKfQpleHBv
cnQgY29uc3QgZmlsZXMgPSB7CiAgYXN5bmMgbGlzdChwYXRoID0gJycsIG9wdGlvbnMgPSB7fSkgeyByZXR1cm4gKGF3YWl0IHJl
cXVlc3QoYC9maWxlcz9wYXRoPSR7ZW5jb2RlVVJJQ29tcG9uZW50KHBhdGgpfWAsICdHRVQnLCB1bmRlZmluZWQsIG9wdGlvbnMu
c2lnbmFsKSkuZW50cmllczsgfSwKICBhc3luYyByZWFkKHBhdGgsIG9wdGlvbnMgPSB7fSkgeyByZXR1cm4gKGF3YWl0IHJlcXVl
c3QoYC9maWxlcz9wYXRoPSR7ZW5jb2RlVVJJQ29tcG9uZW50KHBhdGgpfWAsICdHRVQnLCB1bmRlZmluZWQsIG9wdGlvbnMuc2ln
bmFsKSkuY29udGVudDsgfSwKICBhc3luYyB3cml0ZShwYXRoLCBjb250ZW50LCBvcHRpb25zID0ge30pIHsgYXdhaXQgcmVxdWVz
dChgL2ZpbGVzP3BhdGg9JHtlbmNvZGVVUklDb21wb25lbnQocGF0aCl9YCwgJ1BVVCcsIHsgY29udGVudCB9LCBvcHRpb25zLnNp
Z25hbCk7IH0sCiAgYXN5bmMgbWtkaXIocGF0aCwgb3B0aW9ucyA9IHt9KSB7IGF3YWl0IHJlcXVlc3QoJy9kaXJlY3Rvcmllcycs
ICdQT1NUJywgeyBwYXRoIH0sIG9wdGlvbnMuc2lnbmFsKTsgfQp9OwpleHBvcnQgY29uc3Qgc3RkaW8gPSB7CiAgYXN5bmMgc3Bh
d24oY29tbWFuZCwgYXJncyA9IFtdLCBvcHRpb25zID0ge30pIHsKICAgIGNvbnN0IHsgaWQgfSA9IGF3YWl0IHJlcXVlc3QoJy9z
dGRpbycsICdQT1NUJywgeyBjb21tYW5kLCBhcmdzLCBjd2Q6IG9wdGlvbnMuY3dkIH0sIG9wdGlvbnMuc2lnbmFsKTsKICAgIGxl
dCBjdXJzb3IgPSAwOwogICAgcmV0dXJuIHsKICAgICAgaWQsCiAgICAgIGFzeW5jIHdyaXRlKGRhdGEsIHsgZW5kID0gZmFsc2Us
IHNpZ25hbCB9ID0ge30pIHsgYXdhaXQgcmVxdWVzdChgL3N0ZGlvLyR7aWR9L3N0ZGluYCwgJ1BPU1QnLCB7IGRhdGEsIGVuZCB9
LCBzaWduYWwpOyB9LAogICAgICBhc3luYyBwb2xsKHsgc2lnbmFsIH0gPSB7fSkgewogICAgICAgIGNvbnN0IHJlc3VsdCA9IGF3
YWl0IHJlcXVlc3QoYC9zdGRpby8ke2lkfT9hZnRlcj0ke2N1cnNvcn1gLCAnR0VUJywgdW5kZWZpbmVkLCBzaWduYWwpOwogICAg
ICAgIGN1cnNvciA9IHJlc3VsdC5uZXh0OwogICAgICAgIHJldHVybiByZXN1bHQ7CiAgICAgIH0sCiAgICAgIGFzeW5jIGtpbGwo
eyBzaWduYWwgfSA9IHt9KSB7IGF3YWl0IHJlcXVlc3QoYC9zdGRpby8ke2lkfWAsICdERUxFVEUnLCB7fSwgc2lnbmFsKTsgfQog
ICAgfTsKICB9Cn07CmV4cG9ydCBjb25zdCBjcm9zcyA9IHsgaW5mbzogKG9wdGlvbnMgPSB7fSkgPT4gcmVxdWVzdCgnJywgJ0dF
VCcsIHVuZGVmaW5lZCwgb3B0aW9ucy5zaWduYWwpLCBmaWxlcywgc3RkaW8gfTsKZXhwb3J0IGRlZmF1bHQgY3Jvc3M7Cg==
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/vite-plugin-cross/client.d.ts" >/dev/null
aW1wb3J0IHR5cGUgeyBDcm9zc1Blcm1pc3Npb25zIH0gZnJvbSAnLi9pbmRleC5qcyc7CmV4cG9ydCBpbnRlcmZhY2UgUmVxdWVz
dE9wdGlvbnMgeyBzaWduYWw/OiBBYm9ydFNpZ25hbCB9CmV4cG9ydCBpbnRlcmZhY2UgRGlyZWN0b3J5RW50cnkgeyBuYW1lOiBz
dHJpbmc7IHR5cGU6ICdkaXJlY3RvcnknIHwgJ2ZpbGUnIHwgJ290aGVyJyB9CmV4cG9ydCBpbnRlcmZhY2UgT3V0cHV0RXZlbnQg
eyBzZXE6IG51bWJlcjsgc3RyZWFtOiAnc3Rkb3V0JyB8ICdzdGRlcnInOyBkYXRhOiBzdHJpbmcgfQpleHBvcnQgaW50ZXJmYWNl
IFN0ZGlvT3V0cHV0IHsgZXZlbnRzOiBPdXRwdXRFdmVudFtdOyBuZXh0OiBudW1iZXI7IHRydW5jYXRlZDogYm9vbGVhbjsgcnVu
bmluZzogYm9vbGVhbjsgZXhpdENvZGU6IG51bWJlciB8IG51bGw7IHNpZ25hbDogc3RyaW5nIHwgbnVsbCB9CmV4cG9ydCBpbnRl
cmZhY2UgU3RkaW9TZXNzaW9uIHsKICBpZDogc3RyaW5nOwogIHdyaXRlKGRhdGE6IHN0cmluZywgb3B0aW9ucz86IFJlcXVlc3RP
cHRpb25zICYgeyBlbmQ/OiBib29sZWFuIH0pOiBQcm9taXNlPHZvaWQ+OwogIHBvbGwob3B0aW9ucz86IFJlcXVlc3RPcHRpb25z
KTogUHJvbWlzZTxTdGRpb091dHB1dD47CiAga2lsbChvcHRpb25zPzogUmVxdWVzdE9wdGlvbnMpOiBQcm9taXNlPHZvaWQ+Owp9
CmV4cG9ydCBjbGFzcyBDcm9zc0Vycm9yIGV4dGVuZHMgRXJyb3IgeyBzdGF0dXM6IG51bWJlcjsgY29uc3RydWN0b3Ioc3RhdHVz
OiBudW1iZXIsIG1lc3NhZ2U6IHN0cmluZykgfQpleHBvcnQgY29uc3QgZmlsZXM6IHsKICBsaXN0KHBhdGg/OiBzdHJpbmcsIG9w
dGlvbnM/OiBSZXF1ZXN0T3B0aW9ucyk6IFByb21pc2U8RGlyZWN0b3J5RW50cnlbXT47CiAgcmVhZChwYXRoOiBzdHJpbmcsIG9w
dGlvbnM/OiBSZXF1ZXN0T3B0aW9ucyk6IFByb21pc2U8c3RyaW5nPjsKICB3cml0ZShwYXRoOiBzdHJpbmcsIGNvbnRlbnQ6IHN0
cmluZywgb3B0aW9ucz86IFJlcXVlc3RPcHRpb25zKTogUHJvbWlzZTx2b2lkPjsKICBta2RpcihwYXRoOiBzdHJpbmcsIG9wdGlv
bnM/OiBSZXF1ZXN0T3B0aW9ucyk6IFByb21pc2U8dm9pZD47Cn07CmV4cG9ydCBjb25zdCBzdGRpbzogeyBzcGF3bihjb21tYW5k
OiBzdHJpbmcsIGFyZ3M/OiBzdHJpbmdbXSwgb3B0aW9ucz86IFJlcXVlc3RPcHRpb25zICYgeyBjd2Q/OiBzdHJpbmcgfSk6IFBy
b21pc2U8U3RkaW9TZXNzaW9uPiB9OwpleHBvcnQgY29uc3QgY3Jvc3M6IHsKICBpbmZvKG9wdGlvbnM/OiBSZXF1ZXN0T3B0aW9u
cyk6IFByb21pc2U8eyBhbGlhczogc3RyaW5nOyB2ZXJzaW9uOiBudW1iZXI7IHBlcm1pc3Npb25zOiBDcm9zc1Blcm1pc3Npb25z
IH0+OwogIGZpbGVzOiB0eXBlb2YgZmlsZXM7CiAgc3RkaW86IHR5cGVvZiBzdGRpbzsKfTsKZXhwb3J0IGRlZmF1bHQgY3Jvc3M7
Cg==
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/vite-plugin-cross/pwa.mjs" >/dev/null
aW1wb3J0IHsgZGVmbGF0ZVN5bmMgfSBmcm9tICdub2RlOnpsaWInOwoKZnVuY3Rpb24gY3JjMzIoYnVmZmVyKSB7CiAgbGV0IGNy
YyA9IC0xOwogIGZvciAoY29uc3QgYnl0ZSBvZiBidWZmZXIpIHsKICAgIGNyYyBePSBieXRlOwogICAgZm9yIChsZXQgYml0ID0g
MDsgYml0IDwgODsgYml0KyspIGNyYyA9IChjcmMgPj4+IDEpIF4gKChjcmMgJiAxKSA/IDB4ZWRiODgzMjAgOiAwKTsKICB9CiAg
cmV0dXJuIChjcmMgXiAtMSkgPj4+IDA7Cn0KZnVuY3Rpb24gY2h1bmsodHlwZSwgZGF0YSkgewogIGNvbnN0IG5hbWUgPSBCdWZm
ZXIuZnJvbSh0eXBlKTsKICBjb25zdCBsZW5ndGggPSBCdWZmZXIuYWxsb2MoNCk7IGxlbmd0aC53cml0ZVVJbnQzMkJFKGRhdGEu
bGVuZ3RoKTsKICBjb25zdCBjcmMgPSBCdWZmZXIuYWxsb2MoNCk7IGNyYy53cml0ZVVJbnQzMkJFKGNyYzMyKEJ1ZmZlci5jb25j
YXQoW25hbWUsIGRhdGFdKSkpOwogIHJldHVybiBCdWZmZXIuY29uY2F0KFtsZW5ndGgsIG5hbWUsIGRhdGEsIGNyY10pOwp9CmV4
cG9ydCBmdW5jdGlvbiBpY29uKHNpemUpIHsKICBjb25zdCByb3dzID0gQnVmZmVyLmFsbG9jKChzaXplICogNCArIDEpICogc2l6
ZSk7CiAgZm9yIChsZXQgeSA9IDA7IHkgPCBzaXplOyB5KyspIGZvciAobGV0IHggPSAwOyB4IDwgc2l6ZTsgeCsrKSB7CiAgICBj
b25zdCBjcm9zcyA9ICh4ID4gc2l6ZSAqIC40MiAmJiB4IDwgc2l6ZSAqIC41OCAmJiB5ID4gc2l6ZSAqIC4yMiAmJiB5IDwgc2l6
ZSAqIC43OCkgfHwgKHkgPiBzaXplICogLjQyICYmIHkgPCBzaXplICogLjU4ICYmIHggPiBzaXplICogLjIyICYmIHggPCBzaXpl
ICogLjc4KTsKICAgIGNvbnN0IG9mZnNldCA9IHkgKiAoc2l6ZSAqIDQgKyAxKSArIDEgKyB4ICogNDsKICAgIHJvd3Muc2V0KGNy
b3NzID8gWzI1NSwgMjU1LCAyNTUsIDI1NV0gOiBbMjUsIDQ4LCA2NiwgMjU1XSwgb2Zmc2V0KTsKICB9CiAgY29uc3QgaGVhZGVy
ID0gQnVmZmVyLmFsbG9jKDEzKTsgaGVhZGVyLndyaXRlVUludDMyQkUoc2l6ZSk7IGhlYWRlci53cml0ZVVJbnQzMkJFKHNpemUs
IDQpOyBoZWFkZXJbOF0gPSA4OyBoZWFkZXJbOV0gPSA2OwogIHJldHVybiBCdWZmZXIuY29uY2F0KFtCdWZmZXIuZnJvbShbMTM3
LCA4MCwgNzgsIDcxLCAxMywgMTAsIDI2LCAxMF0pLCBjaHVuaygnSUhEUicsIGhlYWRlciksIGNodW5rKCdJREFUJywgZGVmbGF0
ZVN5bmMocm93cykpLCBjaHVuaygnSUVORCcsIEJ1ZmZlci5hbGxvYygwKSldKTsKfQpleHBvcnQgZnVuY3Rpb24gcHdhQXNzZXRz
KHsgYWxpYXMsIG5hbWUgPSBhbGlhcywgZGVzY3JpcHRpb24gPSAnJywgcGVybWlzc2lvbnMgPSB7fSwgdGhlbWVDb2xvciA9ICcj
MTkzMDQyJyB9LCBmaWxlcywgdmVyc2lvbikgewogIGNvbnN0IGNhY2hlID0gYGNyb3NzLSR7YWxpYXN9LSR7dmVyc2lvbn1gOwog
IGNvbnN0IHByZWNhY2hlID0gWy4uLm5ldyBTZXQoWycvJywgJy9pbmRleC5odG1sJywgJy9tYW5pZmVzdC53ZWJtYW5pZmVzdCcs
ICcvY3Jvc3MtaWNvbi0xOTIucG5nJywgJy9jcm9zcy1pY29uLTUxMi5wbmcnLCAuLi5maWxlcy5maWx0ZXIoZiA9PiAhZi5lbmRz
V2l0aCgnLm1hcCcpICYmIGYgIT09ICdjcm9zcy1hcHAuanNvbicgJiYgZiAhPT0gJ3N3LmpzJykubWFwKGYgPT4gYC8ke2Z9YCld
KV07CiAgcmV0dXJuIHsKICAgICdjcm9zcy1hcHAuanNvbic6IEpTT04uc3RyaW5naWZ5KHsgdmVyc2lvbjogMSwgYWxpYXMsIG5h
bWUsIHBlcm1pc3Npb25zIH0sIG51bGwsIDIpLAogICAgJ21hbmlmZXN0LndlYm1hbmlmZXN0JzogSlNPTi5zdHJpbmdpZnkoeyBp
ZDogJy8nLCBuYW1lLCBzaG9ydF9uYW1lOiBuYW1lLnNsaWNlKDAsIDI0KSwgZGVzY3JpcHRpb24sIHN0YXJ0X3VybDogJy8nLCBz
Y29wZTogJy8nLCBkaXNwbGF5OiAnc3RhbmRhbG9uZScsIGJhY2tncm91bmRfY29sb3I6IHRoZW1lQ29sb3IsIHRoZW1lX2NvbG9y
OiB0aGVtZUNvbG9yLCBpY29uczogWzE5MiwgNTEyXS5tYXAoc2l6ZSA9PiAoeyBzcmM6IGAvY3Jvc3MtaWNvbi0ke3NpemV9LnBu
Z2AsIHNpemVzOiBgJHtzaXplfXgke3NpemV9YCwgdHlwZTogJ2ltYWdlL3BuZycsIHB1cnBvc2U6ICdhbnkgbWFza2FibGUnIH0p
KSB9LCBudWxsLCAyKSwKICAgICdjcm9zcy1pY29uLTE5Mi5wbmcnOiBpY29uKDE5MiksCiAgICAnY3Jvc3MtaWNvbi01MTIucG5n
JzogaWNvbig1MTIpLAogICAgJ2Nyb3NzLXJlZ2lzdGVyLmpzJzogYGlmICgnc2VydmljZVdvcmtlcicgaW4gbmF2aWdhdG9yKSBu
YXZpZ2F0b3Iuc2VydmljZVdvcmtlci5yZWdpc3RlcignL3N3LmpzJykuY2F0Y2goY29uc29sZS5lcnJvcik7XG5gLAogICAgJ3N3
LmpzJzogYGNvbnN0IENBQ0hFID0gJHtKU09OLnN0cmluZ2lmeShjYWNoZSl9Owpjb25zdCBBU1NFVFMgPSAke0pTT04uc3RyaW5n
aWZ5KFsuLi5wcmVjYWNoZSwgJy9jcm9zcy1yZWdpc3Rlci5qcyddKX07CnNlbGYuYWRkRXZlbnRMaXN0ZW5lcignaW5zdGFsbCcs
IGV2ZW50ID0+IHsKICBldmVudC53YWl0VW50aWwoY2FjaGVzLm9wZW4oQ0FDSEUpLnRoZW4oY2FjaGUgPT4gY2FjaGUuYWRkQWxs
KEFTU0VUUykpLnRoZW4oKCkgPT4gc2VsZi5za2lwV2FpdGluZygpKSk7Cn0pOwpzZWxmLmFkZEV2ZW50TGlzdGVuZXIoJ2FjdGl2
YXRlJywgZXZlbnQgPT4gewogIGV2ZW50LndhaXRVbnRpbChjYWNoZXMua2V5cygpLnRoZW4oa2V5cyA9PiBQcm9taXNlLmFsbChr
ZXlzLmZpbHRlcihrZXkgPT4ga2V5LnN0YXJ0c1dpdGgoJHtKU09OLnN0cmluZ2lmeShgY3Jvc3MtJHthbGlhc30tYCl9KSAmJiBr
ZXkgIT09IENBQ0hFKS5tYXAoa2V5ID0+IGNhY2hlcy5kZWxldGUoa2V5KSkpKS50aGVuKCgpID0+IHNlbGYuY2xpZW50cy5jbGFp
bSgpKSk7Cn0pOwpzZWxmLmFkZEV2ZW50TGlzdGVuZXIoJ2ZldGNoJywgZXZlbnQgPT4gewogIGNvbnN0IHVybCA9IG5ldyBVUkwo
ZXZlbnQucmVxdWVzdC51cmwpOwogIC8vIE5hdGl2ZSBBUEkgcmVxdWVzdHMgbXVzdCBhbHdheXMgcmVhY2ggdGhlIGRhZW1vbjsg
bmV2ZXIgY2FjaGUgcmVzcG9uc2VzLgogIGlmIChldmVudC5yZXF1ZXN0Lm1ldGhvZCAhPT0gJ0dFVCcgfHwgdXJsLm9yaWdpbiAh
PT0gc2VsZi5sb2NhdGlvbi5vcmlnaW4gfHwgdXJsLnBhdGhuYW1lID09PSAnL2FwaScgfHwgdXJsLnBhdGhuYW1lLnN0YXJ0c1dp
dGgoJy9hcGkvJykpIHJldHVybjsKICBldmVudC5yZXNwb25kV2l0aChmZXRjaChldmVudC5yZXF1ZXN0KS50aGVuKHJlc3BvbnNl
ID0+IHsKICAgIGlmIChyZXNwb25zZS5vayAmJiBBU1NFVFMuaW5jbHVkZXModXJsLnBhdGhuYW1lKSkgewogICAgICBjb25zdCBj
b3B5ID0gcmVzcG9uc2UuY2xvbmUoKTsKICAgICAgZXZlbnQud2FpdFVudGlsKGNhY2hlcy5vcGVuKENBQ0hFKS50aGVuKGNhY2hl
ID0+IGNhY2hlLnB1dChldmVudC5yZXF1ZXN0LCBjb3B5KSkpOwogICAgfQogICAgcmV0dXJuIHJlc3BvbnNlOwogIH0pLmNhdGNo
KGFzeW5jICgpID0+IHsKICAgIGNvbnN0IGNhY2hlID0gYXdhaXQgY2FjaGVzLm9wZW4oQ0FDSEUpOwogICAgcmV0dXJuIGF3YWl0
IGNhY2hlLm1hdGNoKGV2ZW50LnJlcXVlc3QpIHx8IChldmVudC5yZXF1ZXN0Lm1vZGUgPT09ICduYXZpZ2F0ZScgPyBhd2FpdCBj
YWNoZS5tYXRjaCgnL2luZGV4Lmh0bWwnKSA6IHVuZGVmaW5lZCkgfHwgUmVzcG9uc2UuZXJyb3IoKTsKICB9KSk7Cn0pO1xuYAog
IH07Cn0K
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/vite-plugin-cross/package.json" >/dev/null
ewogICJuYW1lIjogInZpdGUtcGx1Z2luLWNyb3NzIiwKICAidmVyc2lvbiI6ICIwLjEuMCIsCiAgImRlc2NyaXB0aW9uIjogIkJ1
aWxkIGFuZCBkZXBsb3kgQ3Jvc3MgQXBwcyBQV0FzLCB3aXRoIGEgdHlwZWQgbG9jYWwgQVBJIGNsaWVudCIsCiAgInR5cGUiOiAi
bW9kdWxlIiwKICAiZmlsZXMiOiBbImluZGV4Lm1qcyIsICJpbmRleC5kLnRzIiwgImNsaWVudC5tanMiLCAiY2xpZW50LmQudHMi
LCAicHdhLm1qcyIsICJSRUFETUUubWQiLCAicGFja2FnZS5qc29uIl0sCiAgImV4cG9ydHMiOiB7CiAgICAiLiI6IHsgInR5cGVz
IjogIi4vaW5kZXguZC50cyIsICJpbXBvcnQiOiAiLi9pbmRleC5tanMiIH0sCiAgICAiLi9jbGllbnQiOiB7ICJ0eXBlcyI6ICIu
L2NsaWVudC5kLnRzIiwgImltcG9ydCI6ICIuL2NsaWVudC5tanMiIH0KICB9LAogICJwZWVyRGVwZW5kZW5jaWVzIjogeyAidml0
ZSI6ICJeNi4wLjAgfHwgXjcuMC4wIiB9LAogICJlbmdpbmVzIjogeyAibm9kZSI6ICI+PTIyLjEyLjAiIH0KfQo=
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/vite-plugin-cross/README.md" >/dev/null
IyB2aXRlLXBsdWdpbi1jcm9zcwoKQ3Jvc3MgQXBwcyDlkJHjgZHjga4gVml0ZSDjg5fjg6njgrDjgqTjg7PjgajjgIHjg63jg7zj
gqvjg6sgQVBJIOOBruODluODqeOCpuOCtuODvCBTREvjgIIKTm9kZS5qcyAyMi4xMiDku6XpmY3jgIFWaXRlIDYvNyDjgavlr77l
v5zjgZfjgb7jgZnjgIIKCkNyb3NzIOWGheOBpyBgY3Jvc3MtYXBwcyBjcmVhdGUgbXktYXBwYCDjgpLlrp/ooYzjgZnjgovjgajo
qK3lrprmuIjjgb/jga7jg5fjg63jgrjjgqfjgq/jg4jjgpLkvZzmiJDjgafjgY3jgb7jgZnjgIIK5pei5a2Y44OX44Ot44K444Kn
44Kv44OI44Gr44GvIGBucG0gaW5zdGFsbCAtLXNhdmUtZGV2IC0taW5zdGFsbC1saW5rcyB2aXRlIC91c3IvbG9jYWwvbGliL3Zp
dGUtcGx1Z2luLWNyb3NzYCDjgaflsI7lhaXjgafjgY3jgb7jgZnjgIIK44GT44Gu44OR44OD44Kx44O844K444GvIENyb3NzIOOC
pOODs+OCueODiOODvOODqeODvOOBq+WQjOaiseOBleOCjOOBvuOBmeOAgm5wbSDjg6zjgrjjgrnjg4jjg6rjg7zjgbjjga7lhazp
lovjga/kuI3opoHjgafjgZnjgIIKCmBgYGpzCi8vIHZpdGUuY29uZmlnLmpzCmltcG9ydCB7IGRlZmluZUNvbmZpZyB9IGZyb20g
J3ZpdGUnOwppbXBvcnQgY3Jvc3MgZnJvbSAndml0ZS1wbHVnaW4tY3Jvc3MnOwoKZXhwb3J0IGRlZmF1bHQgZGVmaW5lQ29uZmln
KHsKICBwbHVnaW5zOiBbY3Jvc3MoewogICAgYWxpYXM6ICdub3RlcycsCiAgICBuYW1lOiAnTm90ZXMnLAogICAgcGVybWlzc2lv
bnM6IHsgZmlsZXM6IHsgcm9vdDogJ015RmlsZXMnIH0gfQogIH0pXQp9KTsKYGBgCgpgdml0ZSBidWlsZGAg44GvIG1hbmlmZXN0
44CBUE5HIOOCouOCpOOCs+ODs+OAgeOCquODleODqeOCpOODsyBTZXJ2aWNlIFdvcmtlcuOAgeeZu+mMsuOCueOCr+ODquODl+OD
iOOAgQpgY3Jvc3MtYXBwLmpzb25gIOOCkueUn+aIkOOBl+OAgWB+Ly5jcm9zcy9hcHBzL25vdGVzL2Ag44Gr6YWN5biD54mp44KS
6YWN572u44GX44G+44GZ44CCCmBodHRwOi8vbm90ZXMubG9jYWxob3N0OjMyMjIxYCDjgpIgQ2hyb21lIOOBp+mWi+OBjeOAgVBX
QSDjgajjgZfjgabjgqTjg7Pjgrnjg4jjg7zjg6vjgZfjgabjgY/jgaDjgZXjgYTjgIIKQ0kg44Gn44GvIGBkZXBsb3k6IGZhbHNl
YCDjgpLoqK3lrprjgZfjgb7jgZnjgILphY3nva7lhYjjga8gYGFwcHNEaXJgIOOBp+WkieabtOWPr+iDveOBp+OBmeOAggrpgJrl
uLjjga4gVml0ZSDplovnmbrjgrXjg7zjg5Djg7zjgavjga/jg43jgqTjg4bjgqPjg5YgQVBJIOOBruaoqemZkOOCkuS4juOBiOOB
vuOBm+OCk+OAggoKYGBganMKaW1wb3J0IHsgZmlsZXMsIHN0ZGlvIH0gZnJvbSAndml0ZS1wbHVnaW4tY3Jvc3MvY2xpZW50JzsK
YXdhaXQgZmlsZXMud3JpdGUoJ25vdGVzLnR4dCcsICdIZWxsbyBDcm9zcycpOwpjb25zdCB0ZXh0ID0gYXdhaXQgZmlsZXMucmVh
ZCgnbm90ZXMudHh0Jyk7CmNvbnN0IGVudHJpZXMgPSBhd2FpdCBmaWxlcy5saXN0KCcnKTsKYXdhaXQgZmlsZXMubWtkaXIoJ2Ry
YWZ0cycpOwoKLy8gcGVybWlzc2lvbnMuc3RkaW86IHRydWUg44KS5oyH5a6a44GX44Gf5L+h6aC85riI44G/44Ki44OX44Oq44Gu
44G/44CCCmNvbnN0IHByb2Nlc3MgPSBhd2FpdCBzdGRpby5zcGF3bignY2F0Jyk7CnRyeSB7CiAgYXdhaXQgcHJvY2Vzcy53cml0
ZSgnaGVsbG9cbicsIHsgZW5kOiB0cnVlIH0pOwogIGxldCByZXN1bHQ7CiAgZG8gewogICAgcmVzdWx0ID0gYXdhaXQgcHJvY2Vz
cy5wb2xsKCk7CiAgICBmb3IgKGNvbnN0IGV2ZW50IG9mIHJlc3VsdC5ldmVudHMpIGNvbnNvbGUubG9nKGV2ZW50LnN0cmVhbSwg
ZXZlbnQuZGF0YSk7CiAgICBpZiAocmVzdWx0LnJ1bm5pbmcpIGF3YWl0IG5ldyBQcm9taXNlKHJlc29sdmUgPT4gc2V0VGltZW91
dChyZXNvbHZlLCAxMDApKTsKICB9IHdoaWxlIChyZXN1bHQucnVubmluZyk7Cn0gZmluYWxseSB7CiAgYXdhaXQgcHJvY2Vzcy5r
aWxsKCk7Cn0KYGBgCgrjg5XjgqHjgqTjg6vmqKnpmZDjga8gSE9NRSDnm7jlr77jga7jg4fjgqPjg6zjgq/jg4jjg6rjgpLmjIfl
rprjgZfjgb7jgZnjgIJgcm9vdDogJy4nYCDjga8gSE9NRSDlhajkvZPjga4K5Y+v6KaW44OV44Kh44Kk44Or44G444Gu44Ki44Kv
44K744K544KS6Kix5Y+v44GX44G+44GZ44CCc3RkaW8g44Gv5Lu75oSP44Kz44Oe44Oz44OJ5a6f6KGM44KS6Kix5Y+v44GZ44KL
44Gf44KB44CBCuOBneOBriBVbml4IOODpuODvOOCtuODvOWFqOS9k+OCkuS/oemgvOOBmeOCi+WgtOWQiOOBruOBv+acieWKueOB
q+OBl+OBvuOBmeOAguODh+ODleOCqeODq+ODiOOBp+OBr+S4oeaWueOBqOOCgueEoeWKueOBp+OBmeOAggoKQVBJIOOBryBgaHR0
cDovLzEyNy4wLjAuMTozMjIyMS9hcGlgIOOBq+WbuuWumuOBleOCjOOAgeeZu+mMsua4iOOBv+OCouODl+ODquOBruato+eiuuOB
qiBPcmlnaW4g44Gu44G/6Kix5Y+v44GX44G+44GZ44CCClNESyDjga8gQ29va2llIOOCkumAgeOCieOBmuOAgUFQSSDjgpLjgq3j
g6Pjg4Pjgrfjg6XjgZfjgb7jgZvjgpPjgILlkITmk43kvZzjgacgYHNpZ25hbGAg44Gr44KI44KL5Lit5pat44KC5oyH5a6a44Gn
44GN44G+44GZ44CCCmBDcm9zc0Vycm9yLnN0YXR1c2Ag44GnIEhUVFAg44Ko44Op44O844KS5omx44GI44G+44GZ44CC44ON44OD
44OI44Ov44O844Kv44Ko44Op44O844Gv6YCa5bi444GuIGZldGNoIOOCqOODqeODvOOBp+OBmeOAggo=
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/index.html" >/dev/null
PCFkb2N0eXBlIGh0bWw+CjxodG1sIGxhbmc9ImphIj4KICA8aGVhZD4KICAgIDxtZXRhIGNoYXJzZXQ9InV0Zi04Ij4KICAgIDxt
ZXRhIG5hbWU9InZpZXdwb3J0IiBjb250ZW50PSJ3aWR0aD1kZXZpY2Utd2lkdGgsaW5pdGlhbC1zY2FsZT0xIj4KICAgIDx0aXRs
ZT5Dcm9zcyBGaWxlczwvdGl0bGU+CiAgICA8bGluayByZWw9InN0eWxlc2hlZXQiIGhyZWY9Ii9zcmMvc3R5bGUuY3NzIj4KICA8
bGluayByZWw9Im1hbmlmZXN0IiBocmVmPSIvbWFuaWZlc3Qud2VibWFuaWZlc3QiPjxtZXRhIG5hbWU9InRoZW1lLWNvbG9yIiBj
b250ZW50PSIjMTkzMDQyIj48c2NyaXB0IHNyYz0iL2Nyb3NzLXJlZ2lzdGVyLmpzIiBkZWZlcj48L3NjcmlwdD48L2hlYWQ+CiAg
PGJvZHk+CiAgICA8aGVhZGVyPjxzcGFuIGNsYXNzPSJicmFuZCI+Q3Jvc3M8L3NwYW4+PGgxPkZpbGVzPC9oMT48cD7jg5vjg7zj
g6Djg4fjgqPjg6zjgq/jg4jjg6rjga7jg5XjgqHjgqTjg6vjgpLplovjgYTjgabnt6jpm4bjgZfjgb7jgZnjgII8L3A+PC9oZWFk
ZXI+CiAgICA8bWFpbj4KICAgICAgPGZvcm0gaWQ9Im5hdmlnYXRlIj48bGFiZWwgZm9yPSJkaXJlY3RvcnkiPuODleOCqeODq+OD
gOODvO+8iEhPTUXjgYvjgonjga7nm7jlr77jg5HjgrnvvIk8L2xhYmVsPjxkaXYgY2xhc3M9InJvdyI+PGlucHV0IGlkPSJkaXJl
Y3RvcnkiIHZhbHVlPSIiIHBsYWNlaG9sZGVyPSJNeUZpbGVzIj48YnV0dG9uPumWi+OBjzwvYnV0dG9uPjxidXR0b24gdHlwZT0i
YnV0dG9uIiBpZD0icGFyZW50Ij7kuIrjgbg8L2J1dHRvbj48L2Rpdj48L2Zvcm0+CiAgICAgIDxwIGlkPSJzdGF0dXMiIHJvbGU9
InN0YXR1cyIgYXJpYS1saXZlPSJwb2xpdGUiPuaOpee2muS4reKApjwvcD4KICAgICAgPGRpdiBjbGFzcz0icGFuZXMiPjxzZWN0
aW9uIGFyaWEtbGFiZWw9IuODleOCoeOCpOODq+S4gOimpyI+PHVsIGlkPSJlbnRyaWVzIj48L3VsPjwvc2VjdGlvbj48c2VjdGlv
biBhcmlhLWxhYmVsPSLjg4bjgq3jgrnjg4jjgqjjg4fjgqPjgr/jg7wiPjxmb3JtIGlkPSJlZGl0b3IiPjxsYWJlbCBmb3I9ImZp
bGVuYW1lIj7jg5XjgqHjgqTjg6vlkI08L2xhYmVsPjxpbnB1dCBpZD0iZmlsZW5hbWUiIHBsYWNlaG9sZGVyPSJub3Rlcy50eHQi
IHJlcXVpcmVkPjxsYWJlbCBmb3I9ImNvbnRlbnQiPuODhuOCreOCueODiO+8iFVURi0477yJPC9sYWJlbD48dGV4dGFyZWEgaWQ9
ImNvbnRlbnQiIHJvd3M9IjE4Ij48L3RleHRhcmVhPjxidXR0b24gaWQ9InNhdmUiPuS/neWtmDwvYnV0dG9uPjwvZm9ybT48L3Nl
Y3Rpb24+PC9kaXY+CiAgICA8L21haW4+CiAgICA8c2NyaXB0IHR5cGU9Im1vZHVsZSIgc3JjPSIvc3JjL21haW4uanMiPjwvc2Ny
aXB0PgogIDwvYm9keT4KPC9odG1sPgo=
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/src/main.js" >/dev/null
aW1wb3J0IHsgZmlsZXMgfSBmcm9tICcvY3Jvc3MtY2xpZW50LmpzJzsKCmNvbnN0IGRpcmVjdG9yeSA9IGRvY3VtZW50LnF1ZXJ5
U2VsZWN0b3IoJyNkaXJlY3RvcnknKTsKY29uc3QgZmlsZW5hbWUgPSBkb2N1bWVudC5xdWVyeVNlbGVjdG9yKCcjZmlsZW5hbWUn
KTsKY29uc3QgY29udGVudCA9IGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3IoJyNjb250ZW50Jyk7CmNvbnN0IHN0YXR1cyA9IGRvY3Vt
ZW50LnF1ZXJ5U2VsZWN0b3IoJyNzdGF0dXMnKTsKY29uc3QgZW50cmllcyA9IGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3IoJyNlbnRy
aWVzJyk7CmNvbnN0IGZ1bGxQYXRoID0gbmFtZSA9PiBbZGlyZWN0b3J5LnZhbHVlLnJlcGxhY2UoL1wvKyQvLCAnJyksIG5hbWVd
LmZpbHRlcihCb29sZWFuKS5qb2luKCcvJyk7CmxldCBkaXJ0eSA9IGZhbHNlOwpjb250ZW50LmFkZEV2ZW50TGlzdGVuZXIoJ2lu
cHV0JywgKCkgPT4geyBkaXJ0eSA9IHRydWU7IH0pOwpjb25zdCBjYW5MZWF2ZSA9ICgpID0+ICFkaXJ0eSB8fCB3aW5kb3cuY29u
ZmlybSgn5pyq5L+d5a2Y44Gu5aSJ5pu044KS56C05qOE44GX44G+44GZ44GL77yfJyk7CmFzeW5jIGZ1bmN0aW9uIHJlZnJlc2go
KSB7CiAgdHJ5IHsKICAgIGNvbnN0IGxpc3QgPSBhd2FpdCBmaWxlcy5saXN0KGRpcmVjdG9yeS52YWx1ZSk7CiAgICBlbnRyaWVz
LnJlcGxhY2VDaGlsZHJlbigpOwogICAgZm9yIChjb25zdCBlbnRyeSBvZiBsaXN0LnNvcnQoKGEsIGIpID0+IGEudHlwZS5sb2Nh
bGVDb21wYXJlKGIudHlwZSkgfHwgYS5uYW1lLmxvY2FsZUNvbXBhcmUoYi5uYW1lKSkpIHsKICAgICAgaWYgKGVudHJ5LnR5cGUg
PT09ICdvdGhlcicpIGNvbnRpbnVlOwogICAgICBjb25zdCBsaSA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ2xpJyk7CiAgICAg
IGNvbnN0IGJ1dHRvbiA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ2J1dHRvbicpOwogICAgICBidXR0b24udHlwZSA9ICdidXR0
b24nOwogICAgICBidXR0b24udGV4dENvbnRlbnQgPSBgJHtlbnRyeS50eXBlID09PSAnZGlyZWN0b3J5JyA/ICfwn5OBJyA6ICfw
n5OEJ30gJHtlbnRyeS5uYW1lfWA7CiAgICAgIGJ1dHRvbi5vbmNsaWNrID0gYXN5bmMgKCkgPT4gewogICAgICAgIGlmICghY2Fu
TGVhdmUoKSkgcmV0dXJuOwogICAgICAgIHRyeSB7CiAgICAgICAgICBpZiAoZW50cnkudHlwZSA9PT0gJ2RpcmVjdG9yeScpIHsg
ZGlyZWN0b3J5LnZhbHVlID0gZnVsbFBhdGgoZW50cnkubmFtZSk7IGRpcnR5ID0gZmFsc2U7IGZpbGVuYW1lLnZhbHVlID0gJyc7
IGNvbnRlbnQudmFsdWUgPSAnJzsgYXdhaXQgcmVmcmVzaCgpOyB9CiAgICAgICAgICBlbHNlIHsgY29uc3QgdGV4dCA9IGF3YWl0
IGZpbGVzLnJlYWQoZnVsbFBhdGgoZW50cnkubmFtZSkpOyBmaWxlbmFtZS52YWx1ZSA9IGVudHJ5Lm5hbWU7IGNvbnRlbnQudmFs
dWUgPSB0ZXh0OyBkaXJ0eSA9IGZhbHNlOyBzdGF0dXMudGV4dENvbnRlbnQgPSBgJHtlbnRyeS5uYW1lfSDjgpLplovjgY3jgb7j
gZfjgZ9gOyB9CiAgICAgICAgfSBjYXRjaCAoZXJyb3IpIHsgc3RhdHVzLnRleHRDb250ZW50ID0gZXJyb3IubWVzc2FnZTsgfQog
ICAgICB9OwogICAgICBsaS5hcHBlbmQoYnV0dG9uKTsgZW50cmllcy5hcHBlbmQobGkpOwogICAgfQogICAgc3RhdHVzLnRleHRD
b250ZW50ID0gYCR7bGlzdC5sZW5ndGh9IOS7tiDCtyBIT01FLyR7ZGlyZWN0b3J5LnZhbHVlfWA7CiAgfSBjYXRjaCAoZXJyb3Ip
IHsgc3RhdHVzLnRleHRDb250ZW50ID0gYOaOpee2muOBp+OBjeOBvuOBm+OCkzogJHtlcnJvci5tZXNzYWdlfeOAgkNyb3Nz44GM
6LW35YuV44GX44Gm44GE44KL44GT44Go44KS56K66KqN44GX44Gm44GP44Gg44GV44GE44CCYDsgfQp9CmRvY3VtZW50LnF1ZXJ5
U2VsZWN0b3IoJyNuYXZpZ2F0ZScpLm9uc3VibWl0ID0gZXZlbnQgPT4geyBldmVudC5wcmV2ZW50RGVmYXVsdCgpOyBpZiAoY2Fu
TGVhdmUoKSkgeyBkaXJ0eSA9IGZhbHNlOyBmaWxlbmFtZS52YWx1ZSA9ICcnOyBjb250ZW50LnZhbHVlID0gJyc7IHZvaWQgcmVm
cmVzaCgpOyB9IH07CmRvY3VtZW50LnF1ZXJ5U2VsZWN0b3IoJyNwYXJlbnQnKS5vbmNsaWNrID0gKCkgPT4geyBpZiAoY2FuTGVh
dmUoKSkgeyBkaXJlY3RvcnkudmFsdWUgPSBkaXJlY3RvcnkudmFsdWUuc3BsaXQoJy8nKS5maWx0ZXIoQm9vbGVhbikuc2xpY2Uo
MCwgLTEpLmpvaW4oJy8nKTsgZGlydHkgPSBmYWxzZTsgZmlsZW5hbWUudmFsdWUgPSAnJzsgY29udGVudC52YWx1ZSA9ICcnOyB2
b2lkIHJlZnJlc2goKTsgfSB9Owpkb2N1bWVudC5xdWVyeVNlbGVjdG9yKCcjZWRpdG9yJykub25zdWJtaXQgPSBhc3luYyBldmVu
dCA9PiB7CiAgZXZlbnQucHJldmVudERlZmF1bHQoKTsKICBpZiAoIWZpbGVuYW1lLnZhbHVlIHx8IC9bL1xcXS8udGVzdChmaWxl
bmFtZS52YWx1ZSkpIHsgc3RhdHVzLnRleHRDb250ZW50ID0gJ+ODleOCoeOCpOODq+WQjeOBq+OBr+WMuuWIh+OCiuaWh+Wtl+OC
kuS9v+OBiOOBvuOBm+OCkyc7IHJldHVybjsgfQogIGNvbnN0IGJ1dHRvbiA9IGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3IoJyNzYXZl
Jyk7IGJ1dHRvbi5kaXNhYmxlZCA9IHRydWU7CiAgdHJ5IHsgYXdhaXQgZmlsZXMud3JpdGUoZnVsbFBhdGgoZmlsZW5hbWUudmFs
dWUpLCBjb250ZW50LnZhbHVlKTsgZGlydHkgPSBmYWxzZTsgYXdhaXQgcmVmcmVzaCgpOyBzdGF0dXMudGV4dENvbnRlbnQgPSBg
JHtmaWxlbmFtZS52YWx1ZX0g44KS5L+d5a2Y44GX44G+44GX44GfYDsgfQogIGNhdGNoIChlcnJvcikgeyBzdGF0dXMudGV4dENv
bnRlbnQgPSBg5L+d5a2Y44Gn44GN44G+44Gb44KTOiAke2Vycm9yLm1lc3NhZ2V9YDsgfQogIGZpbmFsbHkgeyBidXR0b24uZGlz
YWJsZWQgPSBmYWxzZTsgfQp9Owp3aW5kb3cuYWRkRXZlbnRMaXN0ZW5lcignYmVmb3JldW5sb2FkJywgZXZlbnQgPT4geyBpZiAo
ZGlydHkpIGV2ZW50LnByZXZlbnREZWZhdWx0KCk7IH0pOwp2b2lkIHJlZnJlc2goKTsK
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/src/style.css" >/dev/null
OnJvb3QgeyBmb250LWZhbWlseTogc3lzdGVtLXVpLCBzYW5zLXNlcmlmOyBjb2xvcjogIzE5MzA0MjsgYmFja2dyb3VuZDogI2Y0
ZjdmODsgfQoqIHsgYm94LXNpemluZzogYm9yZGVyLWJveDsgfQpib2R5IHsgbWFyZ2luOiAwOyB9CmhlYWRlciwgbWFpbiB7IG1h
eC13aWR0aDogMTEwMHB4OyBtYXJnaW46IGF1dG87IHBhZGRpbmc6IDI0cHg7IH0KaGVhZGVyIHsgcGFkZGluZy10b3A6IDQwcHg7
IH0KLmJyYW5kIHsgZm9udC13ZWlnaHQ6IDcwMDsgbGV0dGVyLXNwYWNpbmc6IC4wOGVtOyBjb2xvcjogIzUzNzQ4NTsgfQpoMSB7
IGZvbnQtc2l6ZTogMi40cmVtOyBtYXJnaW46IDhweCAwOyB9CmhlYWRlciBwLCAjc3RhdHVzIHsgY29sb3I6ICM1Mzc0ODU7IH0K
LnBhbmVzIHsgZGlzcGxheTogZ3JpZDsgZ3JpZC10ZW1wbGF0ZS1jb2x1bW5zOiAxZnIgMmZyOyBnYXA6IDI0cHg7IH0Kc2VjdGlv
biB7IGJhY2tncm91bmQ6IHdoaXRlOyBib3JkZXI6IDFweCBzb2xpZCAjZDhlMmU3OyBib3JkZXItcmFkaXVzOiAxMnB4OyBwYWRk
aW5nOiAxOHB4OyBtaW4td2lkdGg6IDA7IH0KLnJvdyB7IGRpc3BsYXk6IGZsZXg7IGdhcDogOHB4OyB9CmlucHV0LCB0ZXh0YXJl
YSB7IHdpZHRoOiAxMDAlOyBwYWRkaW5nOiAxMnB4OyBib3JkZXI6IDFweCBzb2xpZCAjYjdjOWQzOyBib3JkZXItcmFkaXVzOiA2
cHg7IGZvbnQ6IGluaGVyaXQ7IGJhY2tncm91bmQ6IHdoaXRlOyBjb2xvcjogaW5oZXJpdDsgfQp0ZXh0YXJlYSB7IGZvbnQtZmFt
aWx5OiB1aS1tb25vc3BhY2UsIG1vbm9zcGFjZTsgcmVzaXplOiB2ZXJ0aWNhbDsgfQpsYWJlbCB7IGRpc3BsYXk6IGJsb2NrOyBt
YXJnaW46IDEycHggMCA2cHg7IGZvbnQtd2VpZ2h0OiA2MDA7IH0KYnV0dG9uIHsgY3Vyc29yOiBwb2ludGVyOyBib3JkZXI6IDA7
IGJvcmRlci1yYWRpdXM6IDZweDsgYmFja2dyb3VuZDogIzE5MzA0MjsgY29sb3I6IHdoaXRlOyBwYWRkaW5nOiAxMnB4IDE4cHg7
IHdoaXRlLXNwYWNlOiBub3dyYXA7IGZvbnQ6IGluaGVyaXQ7IH0KYnV0dG9uOmRpc2FibGVkIHsgb3BhY2l0eTogLjU7IGN1cnNv
cjogd2FpdDsgfQp1bCB7IGxpc3Qtc3R5bGU6IG5vbmU7IHBhZGRpbmc6IDA7IG1hcmdpbjogMDsgfQpsaSBidXR0b24geyB3aWR0
aDogMTAwJTsgdGV4dC1hbGlnbjogbGVmdDsgY29sb3I6ICMxOTMwNDI7IGJhY2tncm91bmQ6IHRyYW5zcGFyZW50OyBvdmVyZmxv
dy13cmFwOiBhbnl3aGVyZTsgd2hpdGUtc3BhY2U6IG5vcm1hbDsgfQpsaSBidXR0b246aG92ZXIgeyBiYWNrZ3JvdW5kOiAjZWVm
NGY2OyB9Cjpmb2N1cy12aXNpYmxlIHsgb3V0bGluZTogM3B4IHNvbGlkICMzMjhhYTg7IG91dGxpbmUtb2Zmc2V0OiAzcHg7IH0K
QG1lZGlhIChtYXgtd2lkdGg6IDY1MHB4KSB7IC5wYW5lcyB7IGdyaWQtdGVtcGxhdGUtY29sdW1uczogMWZyOyB9IGhlYWRlciwg
bWFpbiB7IHBhZGRpbmc6IDE2cHg7IH0gfQo=
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/cross-client.js" >/dev/null
Y29uc3QgQVBJID0gJ2h0dHA6Ly8xMjcuMC4wLjE6MzIyMjEvYXBpJzsKZXhwb3J0IGNsYXNzIENyb3NzRXJyb3IgZXh0ZW5kcyBF
cnJvciB7CiAgY29uc3RydWN0b3Ioc3RhdHVzLCBtZXNzYWdlKSB7IHN1cGVyKG1lc3NhZ2UpOyB0aGlzLm5hbWUgPSAnQ3Jvc3NF
cnJvcic7IHRoaXMuc3RhdHVzID0gc3RhdHVzOyB9Cn0KYXN5bmMgZnVuY3Rpb24gcmVxdWVzdChlbmRwb2ludCwgbWV0aG9kID0g
J0dFVCcsIGRhdGEsIHNpZ25hbCkgewogIGNvbnN0IHJlc3BvbnNlID0gYXdhaXQgZmV0Y2goYCR7QVBJfSR7ZW5kcG9pbnR9YCwg
eyBtZXRob2QsIG1vZGU6ICdjb3JzJywgY3JlZGVudGlhbHM6ICdvbWl0JywgY2FjaGU6ICduby1zdG9yZScsIGhlYWRlcnM6IG1l
dGhvZCA9PT0gJ0dFVCcgPyB7fSA6IHsgJ0NvbnRlbnQtVHlwZSc6ICdhcHBsaWNhdGlvbi9qc29uJyB9LCBib2R5OiBkYXRhID09
PSB1bmRlZmluZWQgPyB1bmRlZmluZWQgOiBKU09OLnN0cmluZ2lmeShkYXRhKSwgc2lnbmFsIH0pOwogIGNvbnN0IHJlc3VsdCA9
IGF3YWl0IHJlc3BvbnNlLmpzb24oKTsKICBpZiAoIXJlc3BvbnNlLm9rKSB0aHJvdyBuZXcgQ3Jvc3NFcnJvcihyZXNwb25zZS5z
dGF0dXMsIHJlc3VsdC5lcnJvciB8fCAnQ3Jvc3MgQVBJIHJlcXVlc3QgZmFpbGVkJyk7CiAgcmV0dXJuIHJlc3VsdDsKfQpleHBv
cnQgY29uc3QgZmlsZXMgPSB7CiAgYXN5bmMgbGlzdChwYXRoID0gJycsIG9wdGlvbnMgPSB7fSkgeyByZXR1cm4gKGF3YWl0IHJl
cXVlc3QoYC9maWxlcz9wYXRoPSR7ZW5jb2RlVVJJQ29tcG9uZW50KHBhdGgpfWAsICdHRVQnLCB1bmRlZmluZWQsIG9wdGlvbnMu
c2lnbmFsKSkuZW50cmllczsgfSwKICBhc3luYyByZWFkKHBhdGgsIG9wdGlvbnMgPSB7fSkgeyByZXR1cm4gKGF3YWl0IHJlcXVl
c3QoYC9maWxlcz9wYXRoPSR7ZW5jb2RlVVJJQ29tcG9uZW50KHBhdGgpfWAsICdHRVQnLCB1bmRlZmluZWQsIG9wdGlvbnMuc2ln
bmFsKSkuY29udGVudDsgfSwKICBhc3luYyB3cml0ZShwYXRoLCBjb250ZW50LCBvcHRpb25zID0ge30pIHsgYXdhaXQgcmVxdWVz
dChgL2ZpbGVzP3BhdGg9JHtlbmNvZGVVUklDb21wb25lbnQocGF0aCl9YCwgJ1BVVCcsIHsgY29udGVudCB9LCBvcHRpb25zLnNp
Z25hbCk7IH0sCiAgYXN5bmMgbWtkaXIocGF0aCwgb3B0aW9ucyA9IHt9KSB7IGF3YWl0IHJlcXVlc3QoJy9kaXJlY3Rvcmllcycs
ICdQT1NUJywgeyBwYXRoIH0sIG9wdGlvbnMuc2lnbmFsKTsgfQp9OwpleHBvcnQgY29uc3Qgc3RkaW8gPSB7CiAgYXN5bmMgc3Bh
d24oY29tbWFuZCwgYXJncyA9IFtdLCBvcHRpb25zID0ge30pIHsKICAgIGNvbnN0IHsgaWQgfSA9IGF3YWl0IHJlcXVlc3QoJy9z
dGRpbycsICdQT1NUJywgeyBjb21tYW5kLCBhcmdzLCBjd2Q6IG9wdGlvbnMuY3dkIH0sIG9wdGlvbnMuc2lnbmFsKTsKICAgIGxl
dCBjdXJzb3IgPSAwOwogICAgcmV0dXJuIHsKICAgICAgaWQsCiAgICAgIGFzeW5jIHdyaXRlKGRhdGEsIHsgZW5kID0gZmFsc2Us
IHNpZ25hbCB9ID0ge30pIHsgYXdhaXQgcmVxdWVzdChgL3N0ZGlvLyR7aWR9L3N0ZGluYCwgJ1BPU1QnLCB7IGRhdGEsIGVuZCB9
LCBzaWduYWwpOyB9LAogICAgICBhc3luYyBwb2xsKHsgc2lnbmFsIH0gPSB7fSkgewogICAgICAgIGNvbnN0IHJlc3VsdCA9IGF3
YWl0IHJlcXVlc3QoYC9zdGRpby8ke2lkfT9hZnRlcj0ke2N1cnNvcn1gLCAnR0VUJywgdW5kZWZpbmVkLCBzaWduYWwpOwogICAg
ICAgIGN1cnNvciA9IHJlc3VsdC5uZXh0OwogICAgICAgIHJldHVybiByZXN1bHQ7CiAgICAgIH0sCiAgICAgIGFzeW5jIGtpbGwo
eyBzaWduYWwgfSA9IHt9KSB7IGF3YWl0IHJlcXVlc3QoYC9zdGRpby8ke2lkfWAsICdERUxFVEUnLCB7fSwgc2lnbmFsKTsgfQog
ICAgfTsKICB9Cn07CmV4cG9ydCBjb25zdCBjcm9zcyA9IHsgaW5mbzogKG9wdGlvbnMgPSB7fSkgPT4gcmVxdWVzdCgnJywgJ0dF
VCcsIHVuZGVmaW5lZCwgb3B0aW9ucy5zaWduYWwpLCBmaWxlcywgc3RkaW8gfTsKZXhwb3J0IGRlZmF1bHQgY3Jvc3M7Cg==
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/cross-app.json" >/dev/null
ewogICJ2ZXJzaW9uIjogMSwKICAiYWxpYXMiOiAiZmlsZXMiLAogICJuYW1lIjogIkNyb3NzIEZpbGVzIiwKICAicGVybWlzc2lv
bnMiOiB7CiAgICAiZmlsZXMiOiB7CiAgICAgICJyb290IjogIi4iCiAgICB9CiAgfQp9
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/manifest.webmanifest" >/dev/null
ewogICJpZCI6ICIvIiwKICAibmFtZSI6ICJDcm9zcyBGaWxlcyIsCiAgInNob3J0X25hbWUiOiAiQ3Jvc3MgRmlsZXMiLAogICJk
ZXNjcmlwdGlvbiI6ICIiLAogICJzdGFydF91cmwiOiAiLyIsCiAgInNjb3BlIjogIi8iLAogICJkaXNwbGF5IjogInN0YW5kYWxv
bmUiLAogICJiYWNrZ3JvdW5kX2NvbG9yIjogIiMxOTMwNDIiLAogICJ0aGVtZV9jb2xvciI6ICIjMTkzMDQyIiwKICAiaWNvbnMi
OiBbCiAgICB7CiAgICAgICJzcmMiOiAiL2Nyb3NzLWljb24tMTkyLnBuZyIsCiAgICAgICJzaXplcyI6ICIxOTJ4MTkyIiwKICAg
ICAgInR5cGUiOiAiaW1hZ2UvcG5nIiwKICAgICAgInB1cnBvc2UiOiAiYW55IG1hc2thYmxlIgogICAgfSwKICAgIHsKICAgICAg
InNyYyI6ICIvY3Jvc3MtaWNvbi01MTIucG5nIiwKICAgICAgInNpemVzIjogIjUxMng1MTIiLAogICAgICAidHlwZSI6ICJpbWFn
ZS9wbmciLAogICAgICAicHVycG9zZSI6ICJhbnkgbWFza2FibGUiCiAgICB9CiAgXQp9
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/cross-icon-192.png" >/dev/null
iVBORw0KGgoAAAANSUhEUgAAAMAAAADACAYAAABS3GwHAAADO0lEQVR4nO3TUQ0CQBBDQWzgAg349wQmmiyl02T+75J9j+fr/YFV
j+sHwCUBME0ATBMA0wTANAEwTQBMEwDTBMA0ATBNAEwTANMEwDQBME0ATBMA0wTANAEwTQBMEwDTBMA0ATBNAEwTANMEwDQBME0A
TBMA0wTANAEwTQBMEwDTBMA0ATBNAEwTANMEwDQBME0ATBMA0wTANAEwTQABl7v+ezsBBAiglwACBNBLAAEC6CWAAAH0EkCAAHoJ
IEAAvQQQIIBeAggQQC8BBAiglwACBNBLAAEC6CWAAAH0EkCAAHoJIEAAvQQQIIBeAggQQC8BBAiglwACBNBLAAEC6CWAAAH0EkCA
AHoJIEAAvQQQIIBeAggQQC8BBAiglwACBNBLAAEC6CWAAAH0EkCAAHoJIEAAvQQQIIBeAggQQC8BBAiglwACBNBLAAEC6CWAAAH0
EkCAAHpVBWA9u74VAdjprm9FAHa661sRgJ3u+lYEYKe7vhUB2Omub0UAdrrrWxGAne76VgRgp7u+FQHY6a5vRQB2uutbEYCd7vpW
BGCnu74VAdjprm9FAHa661sRgJ3u+lYEYKe7vhUB2Omub0UAdrrrWxGAne76VgRgp7u+FQHY6a5vRQB2uutbEYCd7vpWBGCnu74V
Adjprm9FAHa661sRgJ3u+lYEYKe7vhUB2Omub0UAdrrrW/nLAH6VQ+slgAAB9BJAgAB6CSBAAL0EECCAXgIIEEAvAQQIoJcAAgTQ
SwABAuglgAAB9BJAgAB6CSBAAL0EECCAXgIIEEAvAQQIoJcAAgTQSwABAuglgAAB9BJAgAB6CSBAAL0EECCAXgIIEEAvAQQIoJcA
AgTQSwABAuglgAAB9BJAgAB6CSBAAL0EECCAXgIIEEAvAQQIoJcAAgTQSwABAuglgAAB9BJAgAB6CSBAAL0EECCAXgIIEEAvATBN
AEwTANMEwDQBME0ATBMA0wTANAEwTQBMEwDTBMA0ATBNAEwTANMEwDQBME0ATBMA0wTANAEwTQBMEwDTBMA0ATBNAEwTANMEwDQB
ME0ATBMA0wTANAEwTQBMEwDTBMA0ATBNAEwTANMEwDQBME0ATPsC6DvgYKI/hAoAAAAASUVORK5CYII=
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/cross-icon-512.png" >/dev/null
iVBORw0KGgoAAAANSUhEUgAAAgAAAAIACAYAAAD0eNT6AAAOFUlEQVR4nO3WwWkFMBBDwd9GukgN6b+npAjhCLTzYO6GBaPP1/fP
LwBwy6f9AADg/xkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkA
AHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQ
AQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAA
BxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkA
AHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQ
AQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAA
BxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAABxkAAHCQAQAPKa99Q1hlAMBDymvf
EFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDw
kPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeE
VQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADyk
vPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGV
AQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymv
fUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUA
wEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvf
EFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDw
kPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeE
VQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADyk
vPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGV
AQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQbAAElq1P77yBgAAySp
UfvvI2MADJCkRu2/j4wBMECSGrX/PjIGwABJatT++8gYAAMkqVH77yNjAAyQpEbtv4+MATBAkhq1/z4yBsAASWrU/vvIGAADJKlR
++8jYwAMkKRG7b+PjAEwQJIatf8+MgbAAElq1P77yBgAAySpUfvvI2MADJCkRu2/j4wBMECSGrX/PjIGwABJatT++8gYAAMkqVH7
7yNjAAyQpEbtv4+MATBAkhq1/z4yBsAASWrU/vvIGAADJKlR++8jYwAMkKRG7b+PjAEwQJIatf8+MgbAAElq1P77yBgAAySpUfvv
I2MADJCkRu2/j4wBMECSGrX/PjIGwABJatT++8gYAAMkqVH77yNjAAyQpEbtv4+MATBAkhq1/z4yBsAASWrU/vvIGAADJKlR++8j
YwAMkKRG7b+PjAEwQJIatf8+MgbAAElq1P77yBgAAySpUfvvI2MADJCkRu2/j4wBMECSGrX/PjIGwABJatT++8gYAAMkqVH77yNj
AAyQpEbtv4+MATBAkhq1/z4yBsAASWrU/vvIGAADJKlR++8jYwAMkKRG7b+PjAEwQJIatf8+MgbAAElq1P77yBgAAySpUfvvI2MA
DJCkRu2/j4wBMECSGrX/PjIGwABJatT++8gYAAMkqVH77yNjAAyQpEbtv4+MATBAkhq1/z4yBsAASWrU/vvIGAADJKlR++8jYwAM
kKRG7b+PjAEwQJIatf8+MgbAAElq1P77yBgAAySpUfvvI2MADJCkRu2/j4wBMECSGrX/PjIGwABJatT++8gYAAMkqVH77yNjAAyQ
pEbtv4+MATBAkhq1/z4yBsAASWrU/vvIGAADJKlR++8jYwAMkKRG7b+PjAEwQJIatf8+MgbAAElq1P77yBgAAySpUfvvI2MADJCk
Ru2/j4wBMECSGrX/PjIGwABJatT++8gYAAMkqVH77yNjAAyQpEbtv4+MATBAkhq1/z4yBsAASWrU/vvIGADwkPLaN4RVBgA8pLz2
DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEA
DymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31D
WGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBD
ymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBW
GQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy
2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUG
ADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2
DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEA
DymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31D
WGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBWGQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBD
ymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAwEPKa98QVhkA8JDy2jeEVQYAPKS89g1hlQEADymvfUNYZQDAQ8pr3xBW
GQDwkPLaN4RVBgA8pLz2DWGVAQAPKa99Q1hlAMBDymvfEFYZAPCQ8to3hFUGADykvPYNYZUBAA8pr31DWGUAAMBBBgAAHGQAAMBB
BgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAA
HGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQA
AMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBB
BgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAA
HGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQA
AMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBB
BgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHGQAAMBBBgAAHPQHg6LjVmbhxy8AAAAASUVORK5CYII=
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/cross-register.js" >/dev/null
aWYgKCdzZXJ2aWNlV29ya2VyJyBpbiBuYXZpZ2F0b3IpIG5hdmlnYXRvci5zZXJ2aWNlV29ya2VyLnJlZ2lzdGVyKCcvc3cuanMn
KS5jYXRjaChjb25zb2xlLmVycm9yKTsK
CROSS_APPS_ASSET
  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT/usr/local/lib/cross-apps/files/sw.js" >/dev/null
Y29uc3QgQ0FDSEUgPSAiY3Jvc3MtZmlsZXMtNGEzYTg5ODZjY2Y4NzM4MiI7CmNvbnN0IEFTU0VUUyA9IFsiLyIsIi9pbmRleC5o
dG1sIiwiL21hbmlmZXN0LndlYm1hbmlmZXN0IiwiL2Nyb3NzLWljb24tMTkyLnBuZyIsIi9jcm9zcy1pY29uLTUxMi5wbmciLCIv
c3JjL21haW4uanMiLCIvc3JjL3N0eWxlLmNzcyIsIi9jcm9zcy1jbGllbnQuanMiLCIvY3Jvc3MtcmVnaXN0ZXIuanMiXTsKc2Vs
Zi5hZGRFdmVudExpc3RlbmVyKCdpbnN0YWxsJywgZXZlbnQgPT4gewogIGV2ZW50LndhaXRVbnRpbChjYWNoZXMub3BlbihDQUNI
RSkudGhlbihjYWNoZSA9PiBjYWNoZS5hZGRBbGwoQVNTRVRTKSkudGhlbigoKSA9PiBzZWxmLnNraXBXYWl0aW5nKCkpKTsKfSk7
CnNlbGYuYWRkRXZlbnRMaXN0ZW5lcignYWN0aXZhdGUnLCBldmVudCA9PiB7CiAgZXZlbnQud2FpdFVudGlsKGNhY2hlcy5rZXlz
KCkudGhlbihrZXlzID0+IFByb21pc2UuYWxsKGtleXMuZmlsdGVyKGtleSA9PiBrZXkuc3RhcnRzV2l0aCgiY3Jvc3MtZmlsZXMt
IikgJiYga2V5ICE9PSBDQUNIRSkubWFwKGtleSA9PiBjYWNoZXMuZGVsZXRlKGtleSkpKSkudGhlbigoKSA9PiBzZWxmLmNsaWVu
dHMuY2xhaW0oKSkpOwp9KTsKc2VsZi5hZGRFdmVudExpc3RlbmVyKCdmZXRjaCcsIGV2ZW50ID0+IHsKICBjb25zdCB1cmwgPSBu
ZXcgVVJMKGV2ZW50LnJlcXVlc3QudXJsKTsKICAvLyBOYXRpdmUgQVBJIHJlcXVlc3RzIG11c3QgYWx3YXlzIHJlYWNoIHRoZSBk
YWVtb247IG5ldmVyIGNhY2hlIHJlc3BvbnNlcy4KICBpZiAoZXZlbnQucmVxdWVzdC5tZXRob2QgIT09ICdHRVQnIHx8IHVybC5v
cmlnaW4gIT09IHNlbGYubG9jYXRpb24ub3JpZ2luIHx8IHVybC5wYXRobmFtZSA9PT0gJy9hcGknIHx8IHVybC5wYXRobmFtZS5z
dGFydHNXaXRoKCcvYXBpLycpKSByZXR1cm47CiAgZXZlbnQucmVzcG9uZFdpdGgoZmV0Y2goZXZlbnQucmVxdWVzdCkudGhlbihy
ZXNwb25zZSA9PiB7CiAgICBpZiAocmVzcG9uc2Uub2sgJiYgQVNTRVRTLmluY2x1ZGVzKHVybC5wYXRobmFtZSkpIHsKICAgICAg
Y29uc3QgY29weSA9IHJlc3BvbnNlLmNsb25lKCk7CiAgICAgIGV2ZW50LndhaXRVbnRpbChjYWNoZXMub3BlbihDQUNIRSkudGhl
bihjYWNoZSA9PiBjYWNoZS5wdXQoZXZlbnQucmVxdWVzdCwgY29weSkpKTsKICAgIH0KICAgIHJldHVybiByZXNwb25zZTsKICB9
KS5jYXRjaChhc3luYyAoKSA9PiB7CiAgICBjb25zdCBjYWNoZSA9IGF3YWl0IGNhY2hlcy5vcGVuKENBQ0hFKTsKICAgIHJldHVy
biBhd2FpdCBjYWNoZS5tYXRjaChldmVudC5yZXF1ZXN0KSB8fCAoZXZlbnQucmVxdWVzdC5tb2RlID09PSAnbmF2aWdhdGUnID8g
YXdhaXQgY2FjaGUubWF0Y2goJy9pbmRleC5odG1sJykgOiB1bmRlZmluZWQpIHx8IFJlc3BvbnNlLmVycm9yKCk7CiAgfSkpOwp9
KTsK
CROSS_APPS_ASSET
  sudo chown -R root:root "$CROSS_ROOT/usr/local/lib/cross-apps" "$CROSS_ROOT/usr/local/lib/vite-plugin-cross"
  sudo chmod -R u=rwX,go=rX "$CROSS_ROOT/usr/local/lib/cross-apps" "$CROSS_ROOT/usr/local/lib/vite-plugin-cross"
  printf '#!/bin/sh\nexec /usr/bin/node /usr/local/lib/cross-apps/cli.mjs "$@"\n' | sudo tee "$CROSS_ROOT/usr/local/bin/cross-apps" >/dev/null
  sudo chown root:root "$CROSS_ROOT/usr/local/bin/cross-apps"
  sudo chmod 0755 "$CROSS_ROOT/usr/local/bin/cross-apps"
  printf '%s\n' "Cross Apps enabled" | sudo tee "$CROSS_ROOT/etc/cross-apps-enabled" >/dev/null
  sudo chown root:root "$CROSS_ROOT/etc/cross-apps-enabled"
  sudo chmod 0644 "$CROSS_ROOT/etc/cross-apps-enabled"
}
# END GENERATED CROSS APPS

write_ssh_service() {
  info "Writing localhost OpenSSH service and crosh client"
  local uid gid host_home ssh_dir client_key client_pub server_pub
  uid="$(id -u)"; gid="$(id -g)"; host_home="${HOME:-/home/chronos/user}"
  ssh_dir="$CROSS_ETC/ssh"
  client_key="$ssh_dir/cross_client_ed25519"
  client_pub="$client_key.pub"
  sudo mkdir -p "$ssh_dir" "$CROSS_ROOT/etc/ssh" "$CROSS_ROOT/usr/local/libexec" \
    "$CROSS_ROOT/usr/local/bin" "$CROSS_ROOT/run" "$CROSS_ROOT/var/log" \
    "$CROSS_WORK/chronos"
  sudo chown "$uid:$gid" "$ssh_dir" "$CROSS_WORK/chronos"
  sudo chmod 0700 "$ssh_dir"

  if [[ ! -s "$CROSS_ROOT/etc/ssh/ssh_host_ed25519_key" ]]; then
    sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/bin/ssh-keygen \
      -q -t ed25519 -N '' -C cross-local-host \
      -f /etc/ssh/ssh_host_ed25519_key
  fi
  sudo chmod 0600 "$CROSS_ROOT/etc/ssh/ssh_host_ed25519_key"
  sudo chmod 0644 "$CROSS_ROOT/etc/ssh/ssh_host_ed25519_key.pub"

  if [[ ! -s "$client_key" || ! -s "$client_pub" ]]; then
    sudo rm -f "$CROSS_ROOT/etc/ssh/.cross-client-key" \
      "$CROSS_ROOT/etc/ssh/.cross-client-key.pub"
    sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/bin/ssh-keygen \
      -q -t ed25519 -N '' -C cross-local-client \
      -f /etc/ssh/.cross-client-key
    sudo cp -f "$CROSS_ROOT/etc/ssh/.cross-client-key" "$client_key"
    sudo cp -f "$CROSS_ROOT/etc/ssh/.cross-client-key.pub" "$client_pub"
    sudo rm -f "$CROSS_ROOT/etc/ssh/.cross-client-key" \
      "$CROSS_ROOT/etc/ssh/.cross-client-key.pub"
  fi
  sudo chown "$uid:$gid" "$client_key" "$client_pub"
  sudo chmod 0600 "$client_key"
  sudo chmod 0644 "$client_pub"

  awk '{print $1, $2}' "$client_pub" | sudo tee \
    "$CROSS_ROOT/etc/ssh/cross_authorized_keys" >/dev/null
  sudo chown root:root "$CROSS_ROOT/etc/ssh/cross_authorized_keys"
  sudo chmod 0644 "$CROSS_ROOT/etc/ssh/cross_authorized_keys"

  # No per-tool HOME restrictions or forced cache relocation. The executable
  # HOME bind mount applies to Cargo targets, VS Code CLI, npm/npx and others.
  cat <<SESSION | sudo tee "$CROSS_ROOT/usr/local/libexec/cross-session" >/dev/null
#!/bin/bash
set -Eeuo pipefail

export HOME=$(printf '%q' "$host_home")
export USER=chronos
export LOGNAME=chronos
export SHELL=/bin/bash
export CROSS_WORK=$(printf '%q' "$CROSS_WORK/chronos")
export PATH="\$HOME/.local/bin:\$HOME/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
export GIT_SSL_CAINFO=/etc/ssl/certs/ca-certificates.crt
export CROSS_SESSION=1
export XDG_RUNTIME_DIR=/run/user/$uid
export LANG="\${LANG:-C.UTF-8}"
: "\${LC_ALL:=}"
export LC_ALL
: "\${TZ:=}"
export TZ
: "\${TERM:=dumb}"
export TERM
umask 022

resolve_cross_tool() {
  case "\$1" in
    apk)              printf '%s\n' "$APK_COMPAT_CHROOT" ;;
    bash)             printf '%s\n' /bin/bash ;;
    sh)               printf '%s\n' /bin/sh ;;
    git)              printf '%s\n' /usr/bin/git ;;
    git-upload-pack)  printf '%s\n' /usr/bin/git-upload-pack ;;
    git-receive-pack) printf '%s\n' /usr/bin/git-receive-pack ;;
    curl)             printf '%s\n' /usr/bin/curl ;;
    wget)             printf '%s\n' /usr/bin/wget ;;
    ssh)              printf '%s\n' /usr/bin/ssh ;;
    scp)              printf '%s\n' /usr/bin/scp ;;
    cc)               printf '%s\n' /usr/bin/cc ;;
    c++)              printf '%s\n' /usr/bin/c++ ;;
    gcc)              printf '%s\n' /usr/bin/gcc ;;
    g++)              printf '%s\n' /usr/bin/g++ ;;
    cpp)              printf '%s\n' /usr/bin/cpp ;;
    ar)               printf '%s\n' /usr/bin/ar ;;
    as)               printf '%s\n' /usr/bin/as ;;
    ld)               printf '%s\n' /usr/bin/ld ;;
    nm)               printf '%s\n' /usr/bin/nm ;;
    objdump)          printf '%s\n' /usr/bin/objdump ;;
    ranlib)           printf '%s\n' /usr/bin/ranlib ;;
    strip)            printf '%s\n' /usr/bin/strip ;;
    make)             printf '%s\n' /usr/bin/make ;;
    cmake)            printf '%s\n' /usr/bin/cmake ;;
    ninja)            printf '%s\n' /usr/bin/ninja ;;
    meson)            printf '%s\n' /usr/bin/meson ;;
    pkg-config)       printf '%s\n' /usr/bin/pkg-config ;;
    autoconf)         printf '%s\n' /usr/bin/autoconf ;;
    autoheader)       printf '%s\n' /usr/bin/autoheader ;;
    automake)         printf '%s\n' /usr/bin/automake ;;
    aclocal)          printf '%s\n' /usr/bin/aclocal ;;
    libtoolize)       printf '%s\n' /usr/bin/libtoolize ;;
    m4)               printf '%s\n' /usr/bin/m4 ;;
    rustup)           printf '%s\n' /usr/local/bin/rustup ;;
    rustc)            printf '%s\n' /usr/bin/rustc ;;
    cargo)            printf '%s\n' /usr/bin/cargo ;;
    rustfmt)          printf '%s\n' /usr/bin/rustfmt ;;
    clippy-driver)    printf '%s\n' /usr/bin/clippy-driver ;;
    node)             printf '%s\n' /usr/bin/node ;;
    npm)              printf '%s\n' /usr/bin/npm ;;
    npx)              printf '%s\n' /usr/bin/npx ;;
    python3)          printf '%s\n' /usr/bin/python3 ;;
    xdg-open)         printf '%s\n' /usr/local/bin/xdg-open ;;
    sudo)             printf '%s\n' /usr/bin/sudo ;;
    *) return 1 ;;
  esac
}

safe_cd() {
  local requested="\$1"
  case "\$requested" in
    "\$HOME"|"\$HOME"/*|"\$CROSS_WORK"|"\$CROSS_WORK"/*)
      cd -- "\$requested" 2>/dev/null || cd -- "\$HOME"
      ;;
    *) cd -- "\$HOME" ;;
  esac
}

if [[ -z "\${SSH_ORIGINAL_COMMAND:-}" ]]; then
  cd -- "\$HOME"
  exec /bin/bash -l
fi

eval "set -- \$SSH_ORIGINAL_COMMAND"
[[ "\${1:-}" == cross-session-v1 ]] || {
  echo "cross-session: invalid client protocol" >&2
  exit 126
}
shift
(( \$# >= 2 )) || {
  echo "cross-session: incomplete client protocol" >&2
  exit 126
}
requested_cwd="\$1"
mode="\$2"
shift 2
safe_cd "\$requested_cwd"
case "\$mode" in
  shell)
    (( \$# == 0 )) || exit 126
    exec /bin/bash -l
    ;;
  exec)
    (( \$# > 0 )) || exit 126
    command_name="\$1"
    shift
    case "\$command_name" in
      */*) exec "\$command_name" "\$@" ;;
      *)
        resolved="\$(resolve_cross_tool "\$command_name" 2>/dev/null || true)"
        if [[ -n "\$resolved" ]]; then exec "\$resolved" "\$@"; fi
        exec "\$command_name" "\$@"
        ;;
    esac
    ;;
  *) echo "cross-session: unknown mode" >&2; exit 126 ;;
esac
SESSION
  sudo chown root:root "$CROSS_ROOT/usr/local/libexec/cross-session"
  sudo chmod 0755 "$CROSS_ROOT/usr/local/libexec/cross-session"

  cat <<SSHD | sudo tee "$CROSS_ROOT/etc/ssh/sshd_config_cross" >/dev/null
Port $CROSS_SSH_PORT
ListenAddress 127.0.0.1
AddressFamily inet
PidFile /run/cross-sshd.pid
HostKey /etc/ssh/ssh_host_ed25519_key
PermitRootLogin no
AllowUsers chronos
PubkeyAuthentication yes
AuthenticationMethods publickey
AuthorizedKeysFile /etc/ssh/cross_authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
StrictModes yes
ForceCommand /usr/local/libexec/cross-session
DisableForwarding yes
X11Forwarding no
PermitTunnel no
PermitUserRC no
GatewayPorts no
PermitTTY yes
AcceptEnv LANG LC_* TZ HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy
UseDNS no
PrintMotd no
LoginGraceTime 15
MaxAuthTries 3
MaxSessions 16
ClientAliveInterval 60
ClientAliveCountMax 3
LogLevel VERBOSE
SSHD
  sudo chown root:root "$CROSS_ROOT/etc/ssh/sshd_config_cross"
  sudo chmod 0600 "$CROSS_ROOT/etc/ssh/sshd_config_cross"

  server_pub="$(sudo awk '{print $1, $2}' "$CROSS_ROOT/etc/ssh/ssh_host_ed25519_key.pub")"
  printf 'cross-local %s\n' "$server_pub" > "$ssh_dir/known_hosts"
  chmod 0600 "$ssh_dir/known_hosts"
  cat > "$ssh_dir/config" <<SSHCFG
Host cross-local
  HostName 127.0.0.1
  Port $CROSS_SSH_PORT
  User chronos
  IdentityFile $client_key
  IdentitiesOnly yes
  HostKeyAlias cross-local
  UserKnownHostsFile $ssh_dir/known_hosts
  GlobalKnownHostsFile /dev/null
  StrictHostKeyChecking yes
  UpdateHostKeys no
  BatchMode yes
  PasswordAuthentication no
  KbdInteractiveAuthentication no
  PreferredAuthentications publickey
  SendEnv LANG LC_* TZ HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy
  ClearAllForwardings yes
  ConnectTimeout 5
  ConnectionAttempts 1
  LogLevel ERROR
SSHCFG
  chmod 0600 "$ssh_dir/config"

  {
    printf 'CROSS_ROOT=%q\n' "$CROSS_ROOT"
    printf 'CROSS_WORK=%q\n' "$CROSS_WORK"
    printf 'HOST_HOME=%q\n' "$host_home"
    printf 'HOST_UID=%q\n' "$uid"
    printf 'HOST_GID=%q\n' "$gid"
    printf 'CHROOT_BIN=%q\n' "$CHROOT_BIN"
    printf 'HOST_SSH_BIN=%q\n' "$HOST_SSH_BIN"
    printf 'CROSS_SSH_PORT=%q\n' "$CROSS_SSH_PORT"
  } | sudo tee "$CROSS_ETC/cross.conf" >/dev/null
  sudo chown root:root "$CROSS_ETC/cross.conf"
  sudo chmod 0644 "$CROSS_ETC/cross.conf"

  cat > "$CROSS_BIN/cross-service" <<'SERVICE'
#!/bin/bash
set -Eeuo pipefail

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PREFIX="$(dirname -- "$SELF_DIR")"
CONFIG="$PREFIX/etc/cross.conf"
[[ -r "$CONFIG" ]] || { echo "cross-service: missing $CONFIG" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONFIG"

PID_FILE="$CROSS_ROOT/run/cross-sshd.pid"
LOG_FILE="$CROSS_ROOT/var/log/cross-sshd.log"
DNS_WATCH_PID="$PREFIX/run/dns-watch.pid"
OP_LOCK="$PREFIX/run/operation.lock"
COMMAND_NAME="${CROSS_COMMAND_NAME:-cross-service}"
info() { printf '%s: %s\n' "$COMMAND_NAME" "$*"; }
warn() { printf '%s: WARN: %s\n' "$COMMAND_NAME" "$*" >&2; }
die()  { printf '%s: ERROR: %s\n' "$COMMAND_NAME" "$*" >&2; exit 1; }

acquire_operation_lock() {
  local owner=""
  if ! mkdir "$OP_LOCK" 2>/dev/null; then
    [[ -r "$OP_LOCK/pid" ]] && read -r owner < "$OP_LOCK/pid" || true
    if [[ "$owner" =~ ^[0-9]+$ ]] && ! kill -0 "$owner" 2>/dev/null; then
      rm -rf -- "$OP_LOCK"
      mkdir "$OP_LOCK" || die "cannot acquire operation lock"
    else
      die "another Cross operation is active${owner:+ (pid $owner)}"
    fi
  fi
  printf '%s\n' "$$" > "$OP_LOCK/pid"
  trap 'rm -rf -- "$OP_LOCK"' EXIT
}

is_mounted() {
  awk -v target="$1" '$2 == target {found=1} END {exit !found}' /proc/mounts
}

mount_options() {
  awk -v target="$1" '$2 == target {opts=$4} END {print opts}' /proc/mounts
}

mount_bind() {
  local source="$1" target="$2" recursive="${3:-0}"
  sudo mkdir -p "$target"
  if ! is_mounted "$target"; then
    if [[ "$recursive" == 1 ]]; then
      sudo mount --rbind "$source" "$target"
      sudo mount --make-rslave "$target" 2>/dev/null || true
    else
      sudo mount --bind "$source" "$target"
    fi
  fi
}

mount_file_bind() {
  local source="$1" target="$2"

  [[ -S "$source" ]] \
    || die "bind-mount source is not a socket: $source"

  sudo mkdir -p -- "$(dirname -- "$target")"

  if ! is_mounted "$target"; then
    [[ ! -L "$target" ]] \
      || die "refusing symlinked bind-mount target: $target"

    if [[ ! -e "$target" ]]; then
      sudo touch -- "$target"
    fi

    [[ -f "$target" ]] \
      || die "bind-mount target is not a regular file: $target"

    sudo mount --bind "$source" "$target" \
      || die "failed to bind-mount $source to $target"
    sudo mount -o remount,bind,ro,nosuid,nodev,noexec "$target" \
      || die "failed to harden bind-mounted socket $target"
  fi

  [[ -S "$target" ]] \
    || die "bind-mounted target is not a socket: $target"
}

mount_proc() {
  local target="$1"
  sudo mkdir -p "$target"
  if ! is_mounted "$target"; then sudo mount -t proc proc "$target"; fi
}

ensure_vt2_context() {
  local nnp
  nnp="$(awk '/^NoNewPrivs:/ {print $2}' /proc/self/status 2>/dev/null || true)"
  if (( EUID != 0 )); then
    [[ "$nnp" != 1 ]] || die "start/stop must run from VT-2, not browser crosh"
  fi
  command -v sudo >/dev/null 2>&1 || die "sudo is required"
  sudo true
}

ensure_chroot_exec() {
  local security_mnt="/sys/kernel/security"
  local policy_file="$security_mnt/chromiumos/inode_security_policies/allow_symlink"
  local mounted_here=0 remounted_rw=0 security_opts=""
  if sudo "$CHROOT_BIN" "$CROSS_ROOT" /bin/busybox true >/dev/null 2>&1; then
    return 0
  fi
  sudo mkdir -p "$security_mnt"
  if ! is_mounted "$security_mnt"; then
    sudo mount -t securityfs -o nodev,noexec,nosuid securityfs "$security_mnt" \
      || die "cannot mount ChromeOS securityfs"
    mounted_here=1
  fi
  security_opts="$(mount_options "$security_mnt")"
  if [[ ",$security_opts," == *,ro,* ]]; then
    sudo mount -o remount,rw "$security_mnt" || die "cannot remount securityfs read-write"
    remounted_rw=1
  fi
  [[ -e "$policy_file" ]] || die "ChromeOS allow_symlink policy interface unavailable"
  printf '%s' '/mnt/stateful_partition/dev_image' | sudo tee "$policy_file" >/dev/null
  if ! sudo "$CHROOT_BIN" "$CROSS_ROOT" /bin/busybox true >/dev/null 2>&1; then
    warn "Narrow dev_image policy insufficient; enabling stateful symlinks until reboot"
    printf '%s' '/mnt/stateful_partition' | sudo tee "$policy_file" >/dev/null
  fi
  (( remounted_rw == 0 )) || sudo mount -o remount,ro "$security_mnt" >/dev/null 2>&1 || true
  (( mounted_here == 0 )) || sudo umount "$security_mnt" >/dev/null 2>&1 || true
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /bin/busybox true >/dev/null 2>&1 \
    || die "ChromeOS still denies execution inside Alpine rootfs"
}

# NEW: change only the VFS flags on the *Alpine-facing* HOME bind mount.
# Do not change the original ChromeOS HOME mount. Keep nosuid,nodev.
# All names resolve inside the same mount namespace, so this also creates a
# host-accessible executable alias under CROSS_ROOT; see EULA.
mount_home_executable() {
  local target="$CROSS_ROOT$HOST_HOME" opts
  mount_bind "$HOST_HOME" "$target" 0
  opts="$(mount_options "$target")"
  [[ -n "$opts" ]] || die "missing Alpine HOME bind mount: $target"

  if [[ ",$opts," == *,nosymfollow,* ]]; then
    sudo mount -o remount,bind,exec,symfollow,nosuid,nodev \
      "$HOST_HOME" "$target" \
      || die "unable to enable exec/symfollow on Alpine HOME bind mount"
  else
    sudo mount -o remount,bind,exec,nosuid,nodev \
      "$HOST_HOME" "$target" \
      || die "unable to enable exec on Alpine HOME bind mount"
  fi

  opts="$(mount_options "$target")"
  [[ -n "$opts" ]] || die "HOME bind mount disappeared"
  case ",$opts," in
    *,noexec,*|*,nosymfollow,*)
      die "HOME bind remains execution/symlink restricted: $opts" ;;
  esac
  [[ ",$opts," == *,nosuid,* && ",$opts," == *,nodev,* ]] \
    || die "HOME bind unexpectedly lacks nosuid or nodev: $opts"
  info "HOME bind executable (exec,nosuid,nodev): $target"
}

# Generic OS-level probe. Runs with chronos UID *inside Alpine* and attempts
# to execute an actual ELF copied into HOME, with or without a symlink.
probe_home_exec() {
  local mode="$1"
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /sbin/su-exec chronos /bin/sh -c '
    set -eu
    h="$1"; mode="$2"
    d="$(mktemp -d "$h/.cross-home-exec.XXXXXXXX")"
    trap '\''rm -rf -- "$d"'\'' EXIT
    # BusyBox dispatches by argv[0]; retain the basename "busybox".
    cp /bin/busybox "$d/busybox"
    chmod 0700 "$d/busybox"
    "$d/busybox" true
    if [ "$mode" = symlink ]; then
      mkdir "$d/link"
      ln -s ../busybox "$d/link/busybox"
      "$d/link/busybox" true
    fi
  ' cross-home-probe "$HOST_HOME" "$mode"
}

# ChromeOS LSM's inode policy differs from a Linux nosymfollow mount option.
# Only touch it if an executable symlink probe actually fails. The scope is
# HOME, not the full stateful partition. Failure is a hard error, not success.
allow_home_symlinks_if_needed() {
  local security_mnt="/sys/kernel/security"
  local policy_file="$security_mnt/chromiumos/inode_security_policies/allow_symlink"
  local mounted_here=0 remounted_rw=0 opts=""
  if probe_home_exec symlink >/dev/null 2>&1; then
    info "HOME ELF and symlink execution verified"
    return 0
  fi
  warn "HOME ELF works, but symlink execution failed; trying narrow ChromeOS LSM exception"
  sudo mkdir -p "$security_mnt"
  if ! is_mounted "$security_mnt"; then
    sudo mount -t securityfs -o nodev,noexec,nosuid securityfs "$security_mnt" \
      || die "cannot mount securityfs for HOME symlink policy"
    mounted_here=1
  fi
  opts="$(mount_options "$security_mnt")"
  if [[ ",$opts," == *,ro,* ]]; then
    sudo mount -o remount,rw "$security_mnt" || die "cannot remount securityfs rw"
    remounted_rw=1
  fi
  if [[ ! -e "$policy_file" ]]; then
    (( remounted_rw == 0 )) || sudo mount -o remount,ro "$security_mnt" >/dev/null 2>&1 || true
    (( mounted_here == 0 )) || sudo umount "$security_mnt" >/dev/null 2>&1 || true
    die "ChromeOS HOME symlink policy interface unavailable"
  fi
  # This may be rejected on some ChromeOS builds; never silently broaden to
  # the entire stateful filesystem to fix HOME symlinks.
  local wrote=0
  if printf '%s' "$HOST_HOME" | sudo tee "$policy_file" >/dev/null; then
    wrote=1
  fi
  (( remounted_rw == 0 )) || sudo mount -o remount,ro "$security_mnt" >/dev/null 2>&1 || true
  (( mounted_here == 0 )) || sudo umount "$security_mnt" >/dev/null 2>&1 || true
  (( wrote )) || die "ChromeOS rejected the narrow HOME symlink exception"
  probe_home_exec symlink >/dev/null 2>&1 \
    || die "HOME symlink execution still denied after narrow LSM exception"
  info "HOME symlink execution verified with narrow ChromeOS LSM exception"
}

sync_runtime_dns() {
  local source="" candidate="" target="" temp=""
  target="$CROSS_ROOT/etc/resolv.conf"
  for candidate in \
    /run/dns-proxy/resolv.conf \
    /run/shill/resolv.conf \
    /etc/resolv.conf \
    /run/systemd/resolve/resolv.conf; do
    [[ -f "$candidate" && -r "$candidate" && -s "$candidate" ]] || continue
    if awk '
      $1 == "nameserver" && NF >= 2 && $2 !~ /^#/ &&
      $2 != "0.0.0.0" && $2 != "::" {found=1}
      END {exit !found}
    ' "$candidate"; then source="$candidate"; break; fi
  done
  [[ -n "$source" ]] || die "ChromeOS DNS unavailable"
  if sudo cmp -s -- "$source" "$target" 2>/dev/null; then
    return 0
  fi
  sudo mkdir -p "$CROSS_ROOT/etc"
  temp="$(sudo mktemp "$CROSS_ROOT/etc/.resolv.conf.cross.XXXXXXXX")"
  if ! sudo cp -L -- "$source" "$temp"; then
    sudo rm -f "$temp"
    die "cannot copy DNS from $source"
  fi
  sudo chown root:root "$temp"
  sudo chmod 0644 "$temp"
  sudo mv -f -- "$temp" "$target"
  info "DNS synchronized from $source"
}

start_dns_watch() {
  local pid="" watcher_pid log_file="$PREFIX/log/dns-watch.log"
  if [[ -r "$DNS_WATCH_PID" ]]; then
    read -r pid < "$DNS_WATCH_PID" || true
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && return 0
  fi
  [[ ! -L "$log_file" ]] || die "refusing symlinked DNS watcher log: $log_file"
  if [[ -e "$log_file" && ! -f "$log_file" ]]; then
    die "DNS watcher log is not a regular file: $log_file"
  fi
  sudo touch "$log_file"
  sudo chown "$HOST_UID:$HOST_GID" "$log_file"
  sudo chmod 0644 "$log_file"
  (
    trap 'exit 0' TERM INT
    while :; do
      sync_runtime_dns >/dev/null 2>&1 || true
      sleep 5 & wait $!
    done
  ) </dev/null >>"$log_file" 2>&1 &
  watcher_pid=$!
  printf '%s\n' "$watcher_pid" > "$DNS_WATCH_PID"
  sleep 0.05
  if ! kill -0 "$watcher_pid" 2>/dev/null; then
    rm -f "$DNS_WATCH_PID"
    die "DNS watcher failed to start; inspect $log_file"
  fi
}

stop_dns_watch() {
  local pid=""
  if [[ -r "$DNS_WATCH_PID" ]]; then
    read -r pid < "$DNS_WATCH_PID" || true
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      kill -TERM "$pid" >/dev/null 2>&1 || true
    fi
  fi
  rm -f "$DNS_WATCH_PID"
}

prepare_mounts() {
  sync_runtime_dns
  if [[ -f /etc/hosts ]]; then sudo cp -L -f /etc/hosts "$CROSS_ROOT/etc/hosts"; fi
  mount_bind /dev "$CROSS_ROOT/dev" 1
  mount_proc "$CROSS_ROOT/proc"
  mount_bind /sys "$CROSS_ROOT/sys" 1
  sudo mount -o remount,bind,ro,nosuid,nodev,noexec "$CROSS_ROOT/sys" \
    || warn "could not make Alpine /sys view read-only"
  mount_home_executable
  mount_bind "$CROSS_WORK" "$CROSS_ROOT$CROSS_WORK" 0
  sudo mkdir -p "$CROSS_ROOT/var/log" "$CROSS_ROOT/run/sshd" \
    "$CROSS_ROOT/run/openrc" "$CROSS_ROOT/run/user"
  sudo chown root:root "$CROSS_ROOT/run/user"
  sudo chmod 0755 "$CROSS_ROOT/run/user"
  sudo install -d -o "$HOST_UID" -g "$HOST_GID" -m 0700 \
    "$CROSS_ROOT/run/user/$HOST_UID"
  sudo touch "$CROSS_ROOT/run/openrc/softlevel"
  [[ -S /run/dbus/system_bus_socket ]] \
    || die "ChromeOS system D-Bus socket is unavailable"
  mount_file_bind /run/dbus/system_bus_socket \
    "$CROSS_ROOT/run/dbus/system_bus_socket"
  [[ -S "$CROSS_ROOT/run/dbus/system_bus_socket" ]] \
    || die "ChromeOS system D-Bus socket bind mount failed"
  ensure_chroot_exec
  if ! probe_home_exec direct >/dev/null 2>&1; then
    die "HOME ELF execution failed despite exec bind mount. Check ChromeOS LSM, filesystem and mount flags"
  fi
  allow_home_symlinks_if_needed
}

master_pid() {
  [[ -r "$PID_FILE" ]] || return 1
  local pid
  read -r pid < "$PID_FILE" || return 1
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  sudo kill -0 "$pid" >/dev/null 2>&1 || return 1
  [[ "$(sudo cat "/proc/$pid/comm" 2>/dev/null || true)" == sshd ]] || return 1
  [[ "$(sudo readlink "/proc/$pid/root" 2>/dev/null || true)" == "$CROSS_ROOT" ]] || return 1
  printf '%s\n' "$pid"
}

chroot_pids() {
  local proc pid root
  for proc in /proc/[0-9]*; do
    pid="${proc##*/}"
    root="$(sudo readlink "$proc/root" 2>/dev/null || true)"
    [[ "$root" == "$CROSS_ROOT" ]] && printf '%s\n' "$pid"
  done
}

unmount_runtime() {
  local target
  for target in \
    "$CROSS_ROOT$CROSS_WORK" \
    "$CROSS_ROOT$HOST_HOME" \
    "$CROSS_ROOT/run/dbus/system_bus_socket" \
    "$CROSS_ROOT/run" \
    "$CROSS_ROOT/sys" \
    "$CROSS_ROOT/proc" \
    "$CROSS_ROOT/dev"; do
    is_mounted "$target" && sudo umount -l "$target" >/dev/null 2>&1 || true
  done
}

auth_probe_error_file() {
  if (( EUID == 0 )); then
    printf '%s\n' "$PREFIX/etc/cross-auth-probe.log"
  else
    printf '%s\n' "$PREFIX/run/cross-auth-probe.log"
  fi
}

auth_probe() {
  local remote quoted err_file status
  err_file="$(auth_probe_error_file)"
  [[ ! -L "$err_file" ]] || die "refusing symlinked authentication log: $err_file"
  printf -v quoted '%q' "$HOST_HOME"
  remote="cross-session-v1 $quoted exec /bin/true"
  : > "$err_file"
  set +e
  "$HOST_SSH_BIN" -F "$PREFIX/etc/ssh/config" -T cross-local "$remote" \
    </dev/null >/dev/null 2>"$err_file"
  status=$?
  set -e
  return "$status"
}

show_auth_failure() {
  local err_file
  err_file="$(auth_probe_error_file)"
  printf '%s: localhost SSH authentication probe failed\n' "$COMMAND_NAME" >&2
  [[ ! -s "$err_file" ]] || sed 's/^/client: /' "$err_file" >&2
  [[ ! -r "$LOG_FILE" ]] \
    || sudo tail -n 80 "$LOG_FILE" | sed 's/^/sshd: /' >&2 || true
}

apps_pid() {
  local pid command_line
  [[ -r "$HOST_HOME/.cross/run/apps.pid" ]] || return 1
  read -r pid < "$HOST_HOME/.cross/run/apps.pid" || return 1
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  sudo kill -0 "$pid" >/dev/null 2>&1 || return 1
  [[ "$(sudo readlink "/proc/$pid/root" 2>/dev/null || true)" == "$CROSS_ROOT" ]] || return 1
  command_line="$(sudo cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' ' ')"
  [[ "$command_line" == *'/usr/local/lib/cross-apps/cli.mjs serve'* ]] || return 1
  printf '%s\n' "$pid"
}

start_apps() {
  [[ -f "$CROSS_ROOT/etc/cross-apps-enabled" ]] || return 0
  local pid i log_file="$PREFIX/log/apps.log"
  if pid="$(apps_pid 2>/dev/null)"; then
    info "Apps running (pid $pid, 127.0.0.1:32221)"
    return 0
  fi
  [[ ! -L "$log_file" ]] || { warn "refusing symlinked Apps log"; return 1; }
  sudo touch "$log_file" || return 1
  sudo chown "$HOST_UID:$HOST_GID" "$log_file" || return 1
  sudo chmod 0600 "$log_file" || return 1
  local -a launch=(sudo "$CHROOT_BIN" "$CROSS_ROOT" /sbin/su-exec "$HOST_UID:$HOST_GID"
    /usr/bin/env -i "HOME=$HOST_HOME" USER=chronos LOGNAME=chronos
    "PATH=$HOST_HOME/.local/bin:$HOST_HOME/bin:/usr/local/bin:/usr/bin:/bin"
    LANG=C.UTF-8 CROSS_SESSION=1 "XDG_RUNTIME_DIR=/run/user/$HOST_UID"
    /usr/bin/node /usr/local/lib/cross-apps/cli.mjs)
  "${launch[@]}" setup >>"$log_file" 2>&1 || return 1
  rm -f "$HOST_HOME/.cross/run/apps.pid" || return 1
  nohup "${launch[@]}" serve </dev/null >>"$log_file" 2>&1 &
  for ((i=1; i<=50; i++)); do
    if pid="$(apps_pid 2>/dev/null)"; then
      info "Apps started (pid $pid, http://files.localhost:32221)"
      return 0
    fi
    sleep 0.1
  done
  warn "Apps failed to start; inspect $log_file (port 32221 may be in use)"
  return 1
}

start_service() {
  ensure_vt2_context
  local pid i
  if pid="$(master_pid 2>/dev/null)"; then
    if auth_probe; then
      start_apps || die "Cross Apps could not start"
      info "running and authenticated (pid $pid, 127.0.0.1:$CROSS_SSH_PORT)"
      return 0
    fi
    show_auth_failure
    die "sshd running but public-key authentication failed; rerun cross.sh"
  fi
  sudo rm -f "$PID_FILE"
  prepare_mounts
  start_dns_watch
  if ! sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/sbin/sshd -t -f /etc/ssh/sshd_config_cross; then
    stop_dns_watch
    unmount_runtime
    die "sshd configuration validation failed"
  fi
  if ! sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/sbin/sshd \
      -f /etc/ssh/sshd_config_cross -E /var/log/cross-sshd.log; then
    stop_dns_watch
    unmount_runtime
    die "sshd launch failed"
  fi
  for ((i=1; i<=30; i++)); do
    if pid="$(master_pid 2>/dev/null)" && auth_probe; then
      if ! start_apps; then
        stop_service >/dev/null 2>&1 || true
        die "Cross Apps could not start"
      fi
      info "started and authenticated (pid $pid, 127.0.0.1:$CROSS_SSH_PORT)"
      return 0
    fi
    sleep 0.1
  done
  show_auth_failure
  stop_service >/dev/null 2>&1 || true
  die "sshd did not pass public-key authentication probe"
}

stop_service() {
  ensure_vt2_context
  local pid pids i
  stop_dns_watch
  if pid="$(master_pid 2>/dev/null)"; then
    sudo kill -TERM "$pid" >/dev/null 2>&1 || true
  fi
  pids="$(chroot_pids || true)"
  if [[ -n "$pids" ]]; then
    # shellcheck disable=SC2086
    sudo kill -TERM $pids >/dev/null 2>&1 || true
    for ((i=1; i<=50; i++)); do
      sleep 0.1
      pids="$(chroot_pids || true)"
      [[ -n "$pids" ]] || break
    done
    if [[ -n "$pids" ]]; then
      # shellcheck disable=SC2086
      sudo kill -KILL $pids >/dev/null 2>&1 || true
    fi
  fi
  sudo rm -f "$PID_FILE"
  unmount_runtime
  info "stopped"
}

status_service() {
  local pid
  if pid="$(master_pid 2>/dev/null)"; then
    info "running (pid $pid, 127.0.0.1:$CROSS_SSH_PORT)"
    if [[ ! -f "$CROSS_ROOT/etc/cross-apps-enabled" ]]; then
      info "Apps not installed"
    elif pid="$(apps_pid 2>/dev/null)"; then
      info "Apps running (pid $pid, 127.0.0.1:32221)"
    else
      warn "Apps stopped; run cross start from VT-2"
      return 3
    fi
  else
    info "stopped"
    return 3
  fi
}

doctor_service() {
  ensure_vt2_context
  local client_blob auth_blob mode owner opts
  printf 'Host kernel: %s\n' "$(uname -srmo)"
  printf 'ChromeOS release: '
  awk -F= '$1 == "CHROMEOS_RELEASE_VERSION" {gsub(/"/, "", $2); print $2; found=1} END {if (!found) print "unknown"}' /etc/lsb-release
  printf 'Alpine release: '
  sudo cat "$CROSS_ROOT/etc/alpine-release" 2>/dev/null || echo missing
  printf 'Storage: '
  sudo du -sh "$PREFIX" 2>/dev/null | awk '{print $1}' || echo unknown
  df -h "$PREFIX" | tail -n 1
  printf 'Boot job: '
  if [[ -f /etc/init/cross-service.conf ]]; then echo installed; else echo unavailable; fi
  printf 'D-Bus bridge: '
  if [[ -S "$CROSS_ROOT/run/dbus/system_bus_socket" ]]; then echo mounted; else echo unavailable; fi
  printf 'DNS: '
  if sudo test -s "$CROSS_ROOT/etc/resolv.conf"; then echo configured; else echo missing; fi
  printf 'Service: '; status_service || true
  opts="$(mount_options "$CROSS_ROOT$HOST_HOME")"
  printf 'HOME bind options: %s\n' "${opts:-not mounted}"
  if [[ -n "$opts" ]]; then
    if probe_home_exec direct; then
      echo 'HOME ELF execution: yes'
    else
      echo 'HOME ELF execution: no'
    fi
    if probe_home_exec symlink; then
      echo 'HOME symlink execution: yes'
    else
      echo 'HOME symlink execution: no'
    fi
  fi
  client_blob="$(awk 'NF >= 2 {print $2; exit}' "$PREFIX/etc/ssh/cross_client_ed25519.pub" 2>/dev/null || true)"
  auth_blob="$(sudo awk 'NF >= 2 {print $2; exit}' "$CROSS_ROOT/etc/ssh/cross_authorized_keys" 2>/dev/null || true)"
  mode="$(sudo stat -c '%a' "$CROSS_ROOT/etc/ssh/cross_authorized_keys" 2>/dev/null || true)"
  owner="$(sudo stat -c '%U:%G' "$CROSS_ROOT/etc/ssh/cross_authorized_keys" 2>/dev/null || true)"
  printf 'AuthorizedKeys: owner=%s mode=%s readable-as-chronos=' "${owner:-missing}" "${mode:-missing}"
  if sudo -u "#$HOST_UID" test -r "$CROSS_ROOT/etc/ssh/cross_authorized_keys" 2>/dev/null; then
    echo yes
  else
    echo no
  fi
  [[ -n "$client_blob" && "$client_blob" == "$auth_blob" ]] && echo 'Key match: yes' || echo 'Key match: no'
  echo 'Effective SSH settings:'
  sudo "$CHROOT_BIN" "$CROSS_ROOT" /usr/sbin/sshd -T \
    -f /etc/ssh/sshd_config_cross \
    -C user=chronos,host=localhost,addr=127.0.0.1 2>/dev/null \
    | grep -E '^(port|listenaddress|allowusers|pubkeyauthentication|authenticationmethods|authorizedkeysfile|strictmodes|forcecommand) ' \
    || true
  if master_pid >/dev/null 2>&1; then
    if auth_probe; then
      echo 'Authentication: success'
    else
      echo 'Authentication: failed'
      show_auth_failure
      return 1
    fi
  else
    echo 'Authentication: not tested (service stopped)'
  fi
}

disk_service() {
  printf 'Cross storage:\n'
  sudo du -sh "$PREFIX" 2>/dev/null || true
  printf 'Filesystem:\n'
  df -h "$PREFIX"
  printf 'Cache: '
  du -sh "$PREFIX/cache" 2>/dev/null | awk '{print $1}' || echo unknown
}

service_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" | awk '{print $NF}'
  else
    die "sha256sum or openssl is required"
  fi
}

prune_service() {
  ensure_vt2_context
  find "$PREFIX/cache" -maxdepth 1 -type f -mtime +14 -delete
  sudo find "$PREFIX/log" "$CROSS_ROOT/var/log" -maxdepth 1 -type f \
    -size +10M -exec sh -c 'for f do tail -c 5242880 "$f" > "$f.tmp" && cat "$f.tmp" > "$f" && rm -f "$f.tmp"; done' sh {} +
  info "old download cache entries removed and large logs capped"
}

backup_service() {
  ensure_vt2_context
  local output="${1:-}" was_running=0 digest
  [[ "$output" == /* ]] || die "usage: $COMMAND_NAME backup /absolute/path.tar.gz"
  case "$output" in "$PREFIX"|"$PREFIX"/*) die "backup must be stored outside $PREFIX" ;; esac
  [[ ! -e "$output" ]] || die "refusing to overwrite existing backup: $output"
  [[ ! -e "$output.sha256" ]] || die "refusing to overwrite existing digest: $output.sha256"
  master_pid >/dev/null 2>&1 && was_running=1
  stop_service
  if ! sudo tar -czf "$output" -C "$PREFIX" .; then
    (( was_running == 0 )) || start_service || true
    die "backup creation failed"
  fi
  sudo chown "$HOST_UID:$HOST_GID" "$output"
  chmod 0600 "$output"
  digest="$(service_sha256 "$output")"
  printf '%s  %s\n' "$digest" "${output##*/}" > "$output.sha256"
  chmod 0600 "$output.sha256"
  (( was_running == 0 )) || start_service
  info "backup created: $output (contains the private localhost SSH key)"
}

restore_service() {
  ensure_vt2_context
  local archive="${1:-}" parent stage previous failed list expected actual
  [[ "$archive" == /* && -r "$archive" ]] \
    || die "usage: $COMMAND_NAME restore /absolute/path.tar.gz"
  [[ -r "$archive.sha256" ]] || die "backup digest is missing: $archive.sha256"
  expected="$(awk 'NF {print $1; exit}' "$archive.sha256")"
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || die "backup digest is invalid"
  actual="$(service_sha256 "$archive")"
  [[ "${actual,,}" == "${expected,,}" ]] || die "backup SHA-256 verification failed"
  list="$(mktemp "$PREFIX/run/restore-list.XXXXXXXX")"
  if ! sudo tar -tzf "$archive" > "$list"; then
    rm -f -- "$list"
    die "backup archive is unreadable"
  fi
  if awk '
      /^\// || /(^|\/)\.\.($|\/)/ { bad=1 }
      END { exit bad ? 0 : 1 }
    ' "$list"; then
    rm -f -- "$list"
    die "backup contains an unsafe path"
  fi
  rm -f -- "$list"
  parent="$(dirname -- "$PREFIX")"
  stage="$parent/.cross-restore-$$"
  previous="$PREFIX.replaced-$(date +%Y%m%d-%H%M%S)"
  [[ ! -e "$stage" && ! -e "$previous" ]] || die "restore staging path already exists"
  stop_service
  sudo mkdir -m 0700 "$stage"
  if ! sudo tar -xzf "$archive" -C "$stage" \
      || ! sudo test -f "$stage/.alpine-cross-managed" \
      || ! sudo test -f "$stage/alpine/etc/alpine-release" \
      || ! sudo test -f "$stage/etc/cross.conf"; then
    sudo rm -rf -- "$stage"
    die "backup validation failed"
  fi
  sudo mv -- "$PREFIX" "$previous"
  if ! sudo mv -- "$stage" "$PREFIX"; then
    sudo mv -- "$previous" "$PREFIX" || true
    die "restore switch failed"
  fi
  info "backup restored; previous installation retained at $previous"
  rm -rf -- "$OP_LOCK"
  trap - EXIT
  if ! "$PREFIX/bin/cross-service" start; then
    failed="$PREFIX.failed-restore-$(date +%Y%m%d-%H%M%S)"
    warn "restored installation did not start; reverting to the previous installation"
    sudo mv -- "$PREFIX" "$failed"
    sudo mv -- "$previous" "$PREFIX"
    rm -rf -- "$PREFIX/run/operation.lock"
    "$PREFIX/bin/cross-service" start >/dev/null 2>&1 || true
    die "restore validation failed; failed tree retained at $failed"
  fi
}

remove_profile_block() {
  local file="$1" tmp
  [[ -f "$file" ]] || return 0
  tmp="$(mktemp "${file}.cross.XXXXXXXX")"
  awk '
    $0 == "# >>> cross-alpine >>>" { skip=1; next }
    $0 == "# <<< cross-alpine <<<" { skip=0; next }
    !skip { print }
  ' "$file" > "$tmp"
  chmod --reference="$file" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
  mv -f -- "$tmp" "$file"
}

uninstall_service() {
  ensure_vt2_context
  [[ "${1:-}" == --yes ]] \
    || die "uninstall is destructive; rerun: $COMMAND_NAME uninstall --yes"
  local retired="$PREFIX.uninstalled-$(date +%Y%m%d-%H%M%S)"
  [[ ! -e "$retired" ]] || die "uninstall destination already exists: $retired"
  stop_service
  if [[ -e /etc/init/cross-service.conf ]] \
      && sudo grep -Fqx '# Cross Alpine SSH service. Generated by cross.sh.' /etc/init/cross-service.conf; then
    sudo rm -f /etc/init/cross-service.conf
    sudo initctl reload-configuration >/dev/null 2>&1 || true
  fi
  remove_profile_block "$HOST_HOME/.bashrc"
  remove_profile_block "$HOST_HOME/.bash_profile"
  rm -rf -- "$OP_LOCK"
  trap - EXIT
  sudo mv -- "$PREFIX" "$retired"
  printf '%s\n' "Cross was disabled and moved to $retired"
  printf '%s\n' "Delete that directory only after confirming the backup you need."
  printf '%s\n' "If verified boot was disabled by an older Cross release, use ChromeOS recovery to restore the verified system image."
}

case "${1:-status}" in
  start) acquire_operation_lock; start_service ;;
  stop) acquire_operation_lock; stop_service ;;
  restart) acquire_operation_lock; stop_service; start_service ;;
  status) status_service ;;
  doctor) doctor_service ;;
  log) sudo tail -n "${2:-80}" "$LOG_FILE" ;;
  disk) disk_service ;;
  prune) acquire_operation_lock; prune_service ;;
  backup) acquire_operation_lock; shift; backup_service "$@" ;;
  restore) acquire_operation_lock; shift; restore_service "$@" ;;
  uninstall) acquire_operation_lock; shift; uninstall_service "$@" ;;
  *) die "usage: $COMMAND_NAME {start|stop|restart|status|doctor|log [lines]|disk|prune|backup FILE|restore FILE|uninstall --yes}" ;;
esac
SERVICE
  chmod 0755 "$CROSS_BIN/cross-service"

  cat > "$CROSS_BIN/cross" <<'CLIENT'
#!/bin/bash
set -Eeuo pipefail

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PREFIX="$(dirname -- "$SELF_DIR")"
CONFIG="$PREFIX/etc/cross.conf"
SSH_CONFIG="$PREFIX/etc/ssh/config"
[[ -r "$CONFIG" ]] || { echo "cross: missing $CONFIG; rerun cross.sh" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONFIG"

# Service management is part of the cross CLI. Prefixing a command with `--`
# bypasses this dispatch, so an Alpine command with the same name remains
# reachable (for example, `cross -- start`).
case "${1:-}" in
  start|stop|restart|status|doctor|log|disk|prune|backup|restore|uninstall)
    service_command="$1"
    shift
    export CROSS_COMMAND_NAME=cross
    exec "$SELF_DIR/cross-service" "$service_command" "$@"
    ;;
esac

[[ -x "$HOST_SSH_BIN" ]] || { echo "cross: host ssh unavailable: $HOST_SSH_BIN" >&2; exit 1; }
[[ -r "$SSH_CONFIG" ]] || { echo "cross: missing SSH client configuration" >&2; exit 1; }

pty=auto
case "${1:-}" in
  -t) pty=yes; shift ;;
  -T) pty=no; shift ;;
  --) shift ;;
esac
case "$PWD" in
  "$HOST_HOME"|"$HOST_HOME"/*|"$CROSS_WORK/chronos"|"$CROSS_WORK/chronos"/*)
    remote_cwd="$PWD" ;;
  *) remote_cwd="$HOST_HOME" ;;
esac
remote='cross-session-v1'
printf -v quoted '%q' "$remote_cwd"
remote+=" $quoted"
if (( $# == 0 )); then
  remote+=' shell'
  if [[ "$pty" == auto ]]; then
    if [[ -t 0 && -t 1 ]]; then pty=yes; else pty=no; fi
  fi
else
  remote+=' exec'
  for arg in "$@"; do
    printf -v quoted '%q' "$arg"
    remote+=" $quoted"
  done
  [[ "$pty" != auto ]] || pty=no
fi
ssh_args=(-F "$SSH_CONFIG")
case "$pty" in
  yes) ssh_args+=(-t) ;;
  no) ssh_args+=(-T) ;;
esac
err_file="$(mktemp "$PREFIX/run/cross-client.XXXXXX")"
trap 'rm -f "$err_file"' EXIT
set +e
"$HOST_SSH_BIN" "${ssh_args[@]}" cross-local "$remote" 2>"$err_file"
status=$?
set -e
[[ ! -s "$err_file" ]] || cat "$err_file" >&2
if (( status == 255 )); then
  if grep -Fq 'Permission denied (publickey)' "$err_file"; then
    cat >&2 <<MESSAGE
cross: SSH public-key authentication failed.
From VT-2: $PREFIX/bin/cross doctor
Rerun cross.sh if key permissions need repair.
MESSAGE
  else
    cat >&2 <<MESSAGE
cross: VT-2 service unreachable.
From VT-2: $PREFIX/bin/cross start
MESSAGE
  fi
fi
exit "$status"
CLIENT
  chmod 0755 "$CROSS_BIN/cross"

  if (( INSTALL_XPRA_CROSS )); then
    cat > "$CROSS_BIN/xpra-cross" <<'XPRA_CROSS'
#!/bin/sh
set -eu

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec "$SELF_DIR/cross" /usr/local/bin/xpra-cross "$@"
XPRA_CROSS
    chmod 0755 "$CROSS_BIN/xpra-cross"
  else
    rm -f "$CROSS_BIN/xpra-cross"
  fi

  local spec cmd remote_path
  local wrapper_specs=(
    'apk:/usr/local/libexec/cross-apk2'
    'git:/usr/bin/git'
    'git-upload-pack:/usr/bin/git-upload-pack'
    'git-receive-pack:/usr/bin/git-receive-pack'
    'ssh:/usr/bin/ssh'
    'scp:/usr/bin/scp'
    'cc:/usr/bin/cc'
    'c++:/usr/bin/c++'
    'gcc:/usr/bin/gcc'
    'g++:/usr/bin/g++'
    'cpp:/usr/bin/cpp'
    'ar:/usr/bin/ar'
    'as:/usr/bin/as'
    'ld:/usr/bin/ld'
    'nm:/usr/bin/nm'
    'objdump:/usr/bin/objdump'
    'ranlib:/usr/bin/ranlib'
    'strip:/usr/bin/strip'
    'make:/usr/bin/make'
    'cmake:/usr/bin/cmake'
    'ninja:/usr/bin/ninja'
    'meson:/usr/bin/meson'
    'pkg-config:/usr/bin/pkg-config'
    'autoconf:/usr/bin/autoconf'
    'autoheader:/usr/bin/autoheader'
    'automake:/usr/bin/automake'
    'aclocal:/usr/bin/aclocal'
    'libtoolize:/usr/bin/libtoolize'
    'm4:/usr/bin/m4'
    'rustup:/usr/local/bin/rustup'
    'rustc:/usr/bin/rustc'
    'cargo:/usr/bin/cargo'
    'rustfmt:/usr/bin/rustfmt'
    'clippy-driver:/usr/bin/clippy-driver'
    'node:/usr/bin/node'
    'npm:/usr/bin/npm'
    'npx:/usr/bin/npx'
    'python3:/usr/bin/python3'
    'xdg-open:/usr/local/bin/xdg-open'
  )
  if (( INSTALL_CROSS_APPS )); then
    wrapper_specs+=('cross-apps:/usr/local/bin/cross-apps')
  else
    rm -f "$CROSS_BIN/cross-apps"
  fi

  # These commands are part of the host-side bootstrap path. Shadowing them
  # makes `curl .../cross.sh | bash` run the installer inside Alpine and makes
  # updates depend on the service that the installer must stop. Remove files
  # left by releases that generated wrappers for them.
  rm -f "$CROSS_BIN/bash" "$CROSS_BIN/sh" "$CROSS_BIN/curl" "$CROSS_BIN/wget"

  # Corepack is not part of the default toolset. Remove the host wrapper left
  # by releases that exposed it even though Alpine's npm package does not.
  rm -f "$CROSS_BIN/corepack"

  for spec in "${wrapper_specs[@]}"; do
    cmd="${spec%%:*}"
    remote_path="${spec#*:}"
    cat > "$CROSS_BIN/$cmd" <<WRAPPER
#!/bin/sh
exec "$CROSS_BIN/cross" "$remote_path" "\$@"
WRAPPER
    chmod 0755 "$CROSS_BIN/$cmd"
  done

  # A previous version installed a special npx helper and moved npm caches
  # away from HOME. They are no longer needed with the executable HOME bind.
  sudo rm -f "$CROSS_ROOT/usr/local/bin/npx"

  cat > "$CROSS_BIN/nvm" <<'NVM_NOTICE'
#!/bin/sh
echo "nvm is not packaged by Alpine. Node.js and npm are supplied by apk." >&2
echo "Inside cross: sudo apk upgrade nodejs npm" >&2
exit 2
NVM_NOTICE
  chmod 0755 "$CROSS_BIN/nvm"
}

# Cross never changes verified-boot settings. A persistent Upstart job is used
# only when an administrator-managed image already exposes writable /etc/init.
ensure_boot_autostart_prerequisites() {
  info "Checking ChromeOS boot autostart prerequisites"
  BOOT_AUTOSTART_AVAILABLE=0
  if ! have initctl; then
    warn "Boot autostart unavailable: ChromeOS Upstart initctl was not found."
    warn "Continuing setup without boot autostart."
    return 0
  fi
  if sudo test -d /etc/init && sudo test -w /etc/init; then
    BOOT_AUTOSTART_AVAILABLE=1
    return 0
  fi

  # Cross must never weaken verified boot as a side effect of installing a
  # development environment. Autostart is enabled only on images where the
  # administrator has already made /etc/init writable for another reason.
  warn "Boot autostart unavailable: /etc/init is read-only."
  warn "Cross will not disable ChromeOS rootfs verification; use manual startup after boot."
  return 0
}

# Install the ChromeOS Upstart boot job after the prerequisite check has made
# /etc/init writable. Any failure is reported to the caller so setup can fall
# back to manual service startup.
install_boot_autostart() {
  info "Configuring ChromeOS boot autostart"
  local job="/etc/init/cross-service.conf"
  local stored="$CROSS_ETC/cross-service.upstart.conf"
  local helper="$CROSS_ETC/cross-boot-start"
  local boot_service="$CROSS_ETC/cross-service-boot"
  local boot_log="$CROSS_LOG/boot.log"

  if [[ -L "$helper" || -L "$boot_service" || -L "$stored" || -L "$job" ]]; then
    warn "Boot autostart not installed: a protected autostart path is a symlink."
    return 1
  fi

  # Upstart runs this chain as root. Snapshot the generated service controller
  # below the root-owned etc directory instead of executing its user-writable
  # command in bin directly.
  if ! sudo install -o root -g root -m 0755 \
      "$CROSS_BIN/cross-service" "$boot_service"; then
    warn "Boot autostart not installed: could not secure the boot service."
    return 1
  fi
  if [[ -L "$boot_log" || ( -e "$boot_log" && ! -f "$boot_log" ) ]]; then
    warn "Boot autostart not installed: refusing unsafe boot log $boot_log."
    return 1
  fi
  if ! sudo touch "$boot_log" \
      || ! sudo chown root:root "$boot_log" \
      || ! sudo chmod 0644 "$boot_log"; then
    warn "Boot autostart not installed: could not secure $boot_log."
    return 1
  fi

  # The user's encrypted HOME might be absent until login. Upstart must not
  # block system startup; this small watchdog runs independently of the UI.
  if ! cat <<'BOOT_HELPER' | sudo tee "$helper" >/dev/null; then
#!/bin/bash
set -Eeuo pipefail
SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PREFIX="$(dirname -- "$SELF_DIR")"
[[ -r "$PREFIX/etc/cross.conf" ]] || exit 0
# shellcheck disable=SC1090
. "$PREFIX/etc/cross.conf"
[[ -f "$PREFIX/.alpine-cross-complete" ]] || exit 0
# A login may be needed to unlock ChromeOS cryptohome; do not attempt to
# bind the empty pre-login placeholder as HOME.
while :; do
  if [[ -d "$HOST_HOME" && -f "$HOST_HOME/.bashrc" ]]; then
    if "$PREFIX/etc/cross-service-boot" start; then
      exit 0
    fi
    echo "cross-boot-start: start failed; retrying after 15 seconds" >&2
    sleep 15
  else
    sleep 5
  fi
done
BOOT_HELPER
    warn "Boot autostart not installed: could not write $helper."
    return 1
  fi
  if ! sudo chown root:root "$helper" || ! sudo chmod 0755 "$helper"; then
    warn "Boot autostart not installed: could not secure $helper."
    return 1
  fi

  if ! cat <<UPSTART | sudo tee "$stored" >/dev/null; then
# Cross Alpine SSH service. Generated by cross.sh.
# Installed after setup has made /etc/init writable.
description "Cross Alpine localhost SSH autostart"
start on started system-services
stop on stopping system-services
task
script
  exec $(printf '%q' "$helper") >> $(printf '%q' "$boot_log") 2>&1
end script
UPSTART
    warn "Boot autostart not installed: could not write $stored."
    return 1
  fi
  if ! sudo chown root:root "$stored" || ! sudo chmod 0644 "$stored"; then
    warn "Boot autostart not installed: could not secure $stored."
    return 1
  fi

  if [[ -e "$job" ]] \
      && ! sudo grep -Fqx '# Cross Alpine SSH service. Generated by cross.sh.' "$job"; then
    warn "Boot autostart not installed: existing $job is not Cross-managed."
    return 1
  fi
  if ! sudo test -d /etc/init || ! sudo test -w /etc/init; then
    warn "Boot autostart not installed: /etc/init is not writable."
    return 1
  fi
  if ! sudo install -o root -g root -m 0644 "$stored" "$job" \
      || ! sudo cmp -s "$stored" "$job"; then
    warn "Boot autostart not installed: could not install or verify $job."
    return 1
  fi
  if ! sudo initctl reload-configuration; then
    warn "Boot autostart not installed: Upstart rejected $job."
    return 1
  fi
  info "Boot autostart installed: $job (starts after HOME is unlocked)"
}

write_profile() {
  info "Updating shell profile"
  local bashrc="${HOME:-/home/chronos/user}/.bashrc"
  local profile="${HOME:-/home/chronos/user}/.bash_profile"
  local begin='# >>> cross-alpine >>>'
  local end='# <<< cross-alpine <<<'
  local tmp
  touch "$bashrc" "$profile"
  [[ -e "$bashrc.cross-before-first-install" ]] || cp -p -- "$bashrc" "$bashrc.cross-before-first-install"
  [[ -e "$profile.cross-before-first-install" ]] || cp -p -- "$profile" "$profile.cross-before-first-install"
  tmp="$(mktemp "${bashrc}.cross.XXXXXXXX")"
  awk -v begin="$begin" -v end="$end" '
    $0 == begin {skip=1; next}
    $0 == end {skip=0; next}
    !skip {print}
  ' "$bashrc" > "$tmp"
  {
    printf '\n# >>> cross-alpine >>>\n'
    printf 'export CROSS_PREFIX=%q\n' "$CROSS_PREFIX"
    printf 'export CROSS_WORK=%q\n' "$CROSS_WORK/chronos"
    cat <<'PROFILE'
if [ -n "${CROSS_SESSION:-}" ]; then
  case $- in
    *i*)
      PS1='\[\e[1;32m\]cross@localhost\[\e[0m\] \[\e[1;34m\]\W\[\e[0m\] $ '
      ;;
  esac
else
  export PATH="$CROSS_PREFIX/bin:$PATH"
fi
# <<< cross-alpine <<<
PROFILE
  } >> "$tmp"
  chmod --reference="$bashrc" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
  mv -f -- "$tmp" "$bashrc"

  tmp="$(mktemp "${profile}.cross.XXXXXXXX")"
  awk -v begin="$begin" -v end="$end" '
    $0 == begin {skip=1; next}
    $0 == end {skip=0; next}
    !skip {print}
  ' "$profile" > "$tmp"
  cat >> "$tmp" <<'PROFILE'

# >>> cross-alpine >>>
[ -f "$HOME/.bashrc" ] && . "$HOME/.bashrc"
# ChromeOS starts a login shell on VT-2. Start Cross once HOME is unlocked.
# The service command is idempotent when the Upstart job has already started it.
case $- in
  *i*)
    if [ -z "${CROSS_SESSION:-}" ] && [ -n "${CROSS_PREFIX:-}" ] &&
       [ "$(tty)" = /dev/tty2 ] &&
       [ -x "$CROSS_PREFIX/bin/cross" ] &&
       [ -f "$CROSS_PREFIX/.alpine-cross-complete" ]; then
      "$CROSS_PREFIX/bin/cross" start ||
        printf 'Cross could not start; retry with: cross start\n' >&2
    fi
    ;;
esac
# <<< cross-alpine <<<
PROFILE
  chmod --reference="$profile" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
  mv -f -- "$tmp" "$profile"
  PROFILE_CHANGED=1
}

validate_dns() {
  info "Validating Alpine DNS"
  "$CROSS_BIN/cross" /bin/sh -c '
    test -s /etc/resolv.conf || exit 1
    grep -Eq "^[[:space:]]*nameserver[[:space:]]+" /etc/resolv.conf || exit 1
    getent ahosts dl-cdn.alpinelinux.org >/dev/null 2>&1
  ' || die "Alpine DNS resolution failed"
  info "Alpine DNS resolution OK"
}

# Generic validation without Cargo-specific or VS Code-specific exceptions.
validate_home_execution() {
  info "Validating ELF and symlink execution from HOME"
  # Pass one complete -c argument instead of nesting a heredoc. This stays
  # robust when cross.sh itself is delivered through a stdin pipe.
  "$CROSS_BIN/cross" /bin/sh -c '
    set -eu
    dir="$(mktemp -d "$HOME/.cross-exec-probe.XXXXXXXX")"
    trap '\''rm -rf -- "$dir"'\'' EXIT
    cp /bin/busybox "$dir/busybox"
    chmod 0700 "$dir/busybox"
    "$dir/busybox" true
    mkdir "$dir/link"
    ln -s ../busybox "$dir/link/busybox"
    "$dir/link/busybox" true
    printf "HOME ELF execution: OK\nHOME symlink execution: OK\n"
  '
}

validate() {
  info "Validating Alpine environment over localhost SSH"
  local testdir
  "$CROSS_BIN/cross" status
  [[ -x "$CROSS_BIN/xdg-open" ]] || die "xdg-open host wrapper is missing"
  if (( INSTALL_CROSS_APPS )); then
    [[ -x "$CROSS_BIN/cross-apps" ]] || die "cross-apps host wrapper is missing"
    "$CROSS_BIN/cross-apps" --help >/dev/null
    "$CROSS_BIN/cross" test -f /etc/cross-apps-enabled
    "$CROSS_BIN/cross" /usr/bin/curl --fail --silent \
      --resolve files.localhost:32221:127.0.0.1 http://files.localhost:32221/ >/dev/null
    "$CROSS_BIN/cross" /usr/bin/curl --fail --silent \
      -H 'Origin: http://files.localhost:32221' http://127.0.0.1:32221/api >/dev/null
  else
    [[ ! -e "$CROSS_BIN/cross-apps" ]] || die "cross-apps host wrapper was not removed"
    "$CROSS_BIN/cross" /bin/sh -eu -c '
      test ! -e /etc/cross-apps-enabled
      test ! -e /usr/local/bin/cross-apps
      test ! -e /usr/local/lib/cross-apps
      test ! -e /usr/local/lib/vite-plugin-cross
    '
  fi
  "$CROSS_BIN/cross" /bin/sh -c '
    test -x /usr/local/libexec/cross-apk2
    for cli in git curl nano vim ffmpeg gcc make abuild rustup rustc cargo node npm npx xdg-open dbus-send openrc rc-service gpgv; do
      command -v "$cli" >/dev/null 2>&1 || exit 1
    done
    test -f /usr/share/keyrings/debian-archive-keyring.gpg
    test -f /run/openrc/softlevel
    test "$(command -v xdg-open)" = /usr/local/bin/xdg-open || exit 1
    test -x /usr/bin/xdg-open || exit 1
    xdg-open --help >/dev/null || exit 1
    xdg-open --manual >/dev/null || exit 1
    xdg-open --version >/dev/null || exit 1
    if xdg-open >/dev/null 2>&1; then exit 1; else test "$?" -eq 1 || exit 1; fi
    missing=/tmp/.cross-xdg-open-missing-$$
    test ! -e "$missing" || exit 1
    if xdg-open "$missing" >/dev/null 2>&1; then exit 1; else test "$?" -eq 2 || exit 1; fi
    test -S /run/dbus/system_bus_socket
    for cli in gimp; do
      ! command -v "$cli" >/dev/null 2>&1 || exit 1
    done
    test ! -e /usr/local/libexec/cross-desktop
    test ! -e /usr/local/bin/cross_desktop
  '
  if (( INSTALL_XPRA_CROSS )); then
    [[ -x "$CROSS_BIN/xpra-cross" ]] || die "xpra-cross host wrapper is missing"
    "$CROSS_BIN/xpra-cross" --help >/dev/null
    "$CROSS_BIN/cross" /bin/sh -c '
      test -f /etc/cross-xpra-enabled
      command -v xpra >/dev/null
      test "$(command -v xpra-cross)" = /usr/local/bin/xpra-cross
      command -v vlc >/dev/null
      command -v xterm >/dev/null
      test -f /usr/share/xpra/www/index.html
      grep -q "def map_all_keynames" \
        /usr/lib/python*/site-packages/xpra/x11/server/keyboard_config.py
      xpra-cross --help >/dev/null
      test "$XDG_RUNTIME_DIR" = "/run/user/$(id -u)"
      test -d "$XDG_RUNTIME_DIR"
      test -w "$XDG_RUNTIME_DIR"
    '
  else
    [[ ! -e "$CROSS_BIN/xpra-cross" ]] || die "xpra-cross wrapper was not removed"
    "$CROSS_BIN/cross" /bin/sh -c '
      test ! -e /etc/cross-xpra-enabled
      for cli in xpra xpra-cross vlc xterm; do
        ! command -v "$cli" >/dev/null 2>&1 || exit 1
      done
    '
  fi
  "$CROSS_BIN/cross" /bin/sh -c '
    test "$CROSS_SESSION" = 1
    test -z "${DISPLAY:-}"
    test -z "${XAUTHORITY:-}"
  '
  "$CROSS_BIN/cross" /bin/sh -c '
    case "$(uname -m)" in
      x86_64)
        multiarch=x86_64-linux-gnu
        loader=/lib64/ld-linux-x86-64.so.2
        ;;
      aarch64)
        multiarch=aarch64-linux-gnu
        loader=/lib/ld-linux-aarch64.so.1
        ;;
      *) exit 1 ;;
    esac
    test "$(cat "/usr/lib/$multiarch/.cross-glibc-version")" = '"$GLIBC_DEBIAN_VERSION"'
    test -e "$loader"
    "$loader" --library-path "/usr/lib/$multiarch" \
      "/usr/lib/$multiarch/libc.so.6" \
      | grep -Fq "stable release version '"$GLIBC_VERSION"'"
    test -z "${LD_PRELOAD:-}"
  '
  "$CROSS_BIN/cross" /bin/sh -c 'test "$(command -v npx)" = /usr/bin/npx'
  [[ "$("$CROSS_BIN/cross" sudo -n /usr/bin/id -u)" == 0 ]] \
    || die "Alpine sudo did not elevate chronos to uid 0"

  validate_home_execution

  testdir="$CROSS_WORK/chronos/.cross-smoke-test.$$"
  mkdir -p "$testdir"
  cat > "$testdir/hello.c" <<'C_SOURCE'
#include <stdio.h>
int main(void) { puts("cross-alpine-ok"); return 0; }
C_SOURCE
  "$CROSS_BIN/cross" /bin/sh -c "cd '$testdir' && cc hello.c -o hello && ./hello"
  rm -rf "$testdir"

}

main() {
  local xpra_summary apps_summary
  show_ascii_banner
  require_vt2_eula_context
  show_eula_and_require_acceptance
  prompt_cross_apps_install
  prompt_xpra_cross_install
  enable_logging
  SETUP_STARTED=1
  preflight
  acquire_setup_lock
  [[ ! -f "$CROSS_COMPLETE" ]] || HAD_COMPLETE_INSTALL=1
  prompt_pre_update_rollback
  ensure_boot_autostart_prerequisites
  reset_or_prepare_prefix
  quiesce_existing_service
  recover_legacy_rollback
  begin_transaction
  download_and_extract_rootfs
  configure_rootfs
  install_alpine_packages
  configure_base_runtime
  remove_legacy_gui_components
  configure_xpra_cross
  configure_xpra_keyboard_compat
  install_glibc_runtime
  configure_chronos_user
  configure_cross_sudo
  configure_xdg_open
  configure_cross_apps
  write_ssh_service
  write_profile
  if (( BOOT_AUTOSTART_AVAILABLE )); then
    if ! install_boot_autostart; then
      BOOT_AUTOSTART_AVAILABLE=0
      warn "Continuing setup without boot autostart."
    fi
  else
    warn "Boot autostart is unavailable; continuing with manual service startup."
  fi

  # Set-up binds must be released before the service installs long-lived binds.
  release_setup_mounts
  "$CROSS_BIN/cross" restart

  validate_dns
  validate
  printf '%s\n' "$SCRIPT_VERSION" | sudo tee "$CROSS_COMPLETE" >/dev/null
  sudo chown root:root "$CROSS_COMPLETE"
  sudo chmod 0644 "$CROSS_COMPLETE"
  commit_transaction

  info "Setup complete"
  if (( INSTALL_CROSS_APPS )); then
    apps_summary="enabled (http://files.localhost:32221; create: cross-apps create my-app)"
  else
    apps_summary="not installed (default-No selection; ~/.cross data preserved)"
  fi
  if (( INSTALL_XPRA_CROSS )); then
    xpra_summary="enabled (run: xpra-cross start --start=vlc)"
  else
    xpra_summary="not installed (default-No selection)"
  fi
  cat <<SUMMARY

No third-party source packages were built. System tools and musl libraries came
from Alpine ${ALPINE_BRANCH}. Signed Debian ${GLIBC_DEBIAN_SUITE} metadata resolved
${GLIBC_DEBIAN_VERSION}, providing a limited GNU libc ${GLIBC_VERSION} runtime
aid alongside musl. This does not guarantee arbitrary glibc binary compatibility.
Transactions use Alpine apk-tools v2 static from ${APK_COMPAT_BRANCH} because
the current ChromeOS kernel rejects apk v3 memfd hooks.

Transport:
  crosh cross -> host ssh -> Cross service -> Alpine chroot

Optional Xpra integration:
  $xpra_summary

Cross Apps:
  $apps_summary

Open URLs in ChromeOS:
  xdg-open https://example.com

Activate wrappers:
  source ~/.bashrc

Boot autostart:
  Logging in to VT-2 starts Cross automatically after each reboot. When
  supported, an Upstart boot job also starts it once encrypted HOME is available.

Service management from VT-2:
  cross status
  cross start
  cross stop
  cross restart
  cross doctor
  cross disk
  cross backup /absolute/path.tar.gz
  cross restore /absolute/path.tar.gz
  cross uninstall --yes

Examples:
  cross
  apk info
  git --version
  cc --version
  cross sudo apk upgrade
  cross sudo -n id

ChromeOS HOME is bind-mounted at the same pathname inside Alpine. The *bind
mount* is set to exec,nosuid,nodev; ChromeOS' original HOME mount flags stay
unchanged. This is a security trade-off: because no mount namespace is used,
programs on the host can also reach the executable alias under the chroot.
Root inside Cross may have host-root-equivalent impact; Cross is not a sandbox.

ELF and symlink execution from HOME are tested independently of any tool.
You can keep Cargo build outputs, rustup toolchains, and npm/npx caches under
HOME without project-specific directory overrides. The suggested alternate
build-output directory still exists at:
  $CROSS_WORK/chronos

VS Code CLI is not an Alpine system package installed by this script. If you
installed it separately, the executable HOME bind removes one possible EACCES
cause; other runtime incompatibilities or ChromeOS policies may still apply.

Log: $LOG_FILE
SUMMARY
}

main "$@"

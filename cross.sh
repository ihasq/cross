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

SCRIPT_VERSION="2026-12-24.80-glibc-fallback"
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

start_service() {
  ensure_vt2_context
  local pid i
  if pid="$(master_pid 2>/dev/null)"; then
    if auth_probe; then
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
  local xpra_summary
  show_ascii_banner
  require_vt2_eula_context
  show_eula_and_require_acceptance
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

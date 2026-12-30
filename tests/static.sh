#!/bin/bash
set -Eeuo pipefail

unset CDPATH
repo="$(cd -- "$(dirname -- "$0")/.." && pwd)"
script="$repo/cross.sh"
readme="$repo/README.md"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
must_have() { grep -Fq -- "$1" "$2" || fail "$2 lacks: $1"; }
must_not_have() { ! grep -Fq -- "$1" "$2" || fail "$2 contains forbidden text: $1"; }

bash -n "$script"
(cd "$repo" && sha256sum -c SHA256SUMS)

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
for marker in SERVICE CLIENT SESSION XPRA_CROSS XPRA_CROSS_SERVER XDG_OPEN BOOT_HELPER; do
  awk -v quoted="<<'${marker}'" -v expanding="<<${marker}" -v end="$marker" '
    index($0, quoted) || index($0, expanding) { emit=1; next }
    emit && $0 == end { exit }
    emit { print }
  ' "$script" > "$tmp/$marker.sh"
  [[ -s "$tmp/$marker.sh" ]] || fail "could not extract generated $marker script"
  bash -n "$tmp/$marker.sh"
done
must_not_have '`' "$tmp/SESSION.sh"

must_have 'ALPINE_MINIROOTFS_SHA256_X86_64=' "$script"
must_have 'ALPINE_MINIROOTFS_SHA256_AARCH64=' "$script"
must_have 'debian-archive-keyring' "$script"
must_have '/usr/bin/gpgv' "$script"
must_have 'APK_COMPAT_CHROOT="/usr/local/libexec/cross-apk2"' "$script"
must_have 'TRANSACTION_DIR="${CROSS_PREFIX}.rollback-' "$script"
must_have 'begin_transaction' "$script"
must_have 'rollback_transaction' "$script"
must_have 'backup_service' "$script"
must_have 'restore_service' "$script"
must_have 'uninstall_service' "$script"
must_have 'acquire_operation_lock' "$script"
must_have 'Install optional xpra-cross integration? [y/N]:' "$script"
must_have 'Create a pre-update rollback snapshot? [Y/n]:' "$script"
must_have 'CREATE_PRE_UPDATE_ROLLBACK=1' "$script"
must_have 'sudo chown "$HOST_UID:$HOST_GID" "$log_file"' "$tmp/SERVICE.sh"
must_have 'DNS watcher failed to start; inspect $log_file' "$tmp/SERVICE.sh"
must_have "cat > \"\$CROSS_BIN/xpra-cross\" <<'XPRA_CROSS'" "$script"
must_have 'exec "$SELF_DIR/cross" /usr/local/bin/xpra-cross "$@"' "$tmp/XPRA_CROSS.sh"
must_have '--bind-tcp="127.0.0.1:$HTTP_PORT"' "$tmp/XPRA_CROSS_SERVER.sh"
must_have '--tcp-auth=none' "$tmp/XPRA_CROSS_SERVER.sh"
must_have 'Xpra option is managed by xpra-cross' "$tmp/XPRA_CROSS_SERVER.sh"
must_have '/usr/local/bin/xdg-open "$URL"' "$tmp/XPRA_CROSS_SERVER.sh"
must_have '--html=/usr/share/xpra/www' "$tmp/XPRA_CROSS_SERVER.sh"
must_have '/etc/cross-xpra-enabled' "$script"
must_not_have 'ssh://chronos@cross-local/' "$script"
must_not_have 'native Xpra client is required' "$script"
must_not_have '--remove_rootfs_verification' "$script"
must_not_have 'apk_chroot() { sudo "$CHROOT_BIN" "$CROSS_ROOT" /sbin/apk.static' "$script"
must_not_have 'curl https://cross-sh.pages.dev/cross.sh | bash' "$readme"
must_have 'configure_cross_apps' "$script"
must_have 'Install optional Cross Apps? [y/N]:' "$script"
must_have 'INSTALL_CROSS_APPS=0' "$script"
must_have '[[ -f "$CROSS_ROOT/etc/cross-apps-enabled" ]] || return 0' "$tmp/SERVICE.sh"
must_have '/usr/local/lib/cross-apps/cli.mjs' "$tmp/SERVICE.sh"
must_have '/sbin/su-exec "$HOST_UID:$HOST_GID"' "$tmp/SERVICE.sh"
must_have 'Apps running (pid $pid, 127.0.0.1:32221)' "$tmp/SERVICE.sh"
must_have "'cross-apps:/usr/local/bin/cross-apps'" "$script"

xpra_prefix="$tmp/xpra-prefix"
mkdir -p "$xpra_prefix/bin"
cp "$tmp/XPRA_CROSS.sh" "$xpra_prefix/bin/xpra-cross"
chmod 0755 "$xpra_prefix/bin/xpra-cross"
printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > "$xpra_prefix/bin/cross"
chmod 0755 "$xpra_prefix/bin/cross"
"$xpra_prefix/bin/xpra-cross" start --start=vlc \
  > "$tmp/xpra-args"
cat > "$tmp/xpra-expected" <<EXPECTED_XPRA_ARGS
/usr/local/bin/xpra-cross
start
--start=vlc
EXPECTED_XPRA_ARGS
cmp -s "$tmp/xpra-expected" "$tmp/xpra-args" \
  || fail 'host xpra-cross did not forward to the Alpine session manager'
bash "$tmp/XPRA_CROSS_SERVER.sh" --help >/dev/null
if bash "$tmp/XPRA_CROSS_SERVER.sh" start --bind-tcp=0.0.0.0:9999 \
    >"$tmp/xpra-server.out" 2>"$tmp/xpra-server.err"; then
  fail 'xpra-cross accepted an override of its loopback listener'
fi
grep -Fq 'Xpra option is managed by xpra-cross' "$tmp/xpra-server.err" \
  || fail 'xpra-cross did not explain the rejected listener override'

for file in LICENSE SECURITY.md COMPATIBILITY.md THIRD_PARTY.md CHANGELOG.md; do
  [[ -s "$repo/$file" ]] || fail "missing $file"
done
[[ -x "$repo/scripts/generate-sbom.sh" ]] || fail 'SBOM generator is missing or not executable'
[[ -s "$repo/.github/workflows/release.yml" ]] || fail 'signed release workflow is missing'

printf 'static checks: OK\n'

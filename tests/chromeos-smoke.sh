#!/bin/bash
set -Eeuo pipefail

[[ -f /etc/lsb-release ]] || { echo 'run on ChromeOS' >&2; exit 1; }
[[ "$(id -un)" == chronos ]] || { echo 'run as chronos' >&2; exit 1; }

cross_bin="${CROSS_PREFIX:-/usr/local/cross}/bin/cross"
[[ -x "$cross_bin" ]] || { echo 'Cross is not installed' >&2; exit 1; }

"$cross_bin" status
"$cross_bin" doctor
if "$cross_bin" test -f /etc/cross-apps-enabled; then
  "$cross_bin" cross-apps --help >/dev/null
  if [[ -d "$HOME/.cross/apps/files" ]] || "$cross_bin" test -d /usr/local/lib/cross-apps/files; then
    "$cross_bin" curl --fail --silent --resolve files.localhost:32221:127.0.0.1 \
      http://files.localhost:32221/ >/dev/null
    "$cross_bin" curl --fail --silent -H 'Origin: http://files.localhost:32221' \
      http://127.0.0.1:32221/api | grep -q '"alias":"files"'
  fi
  [[ "$("$cross_bin" curl --silent -o /dev/null -w '%{http_code}' \
    http://127.0.0.1:32221/api)" == 403 ]]
else
  [[ ! -e "${cross_bin%/*}/cross-apps" ]]
  "$cross_bin" test ! -e /usr/local/bin/cross-apps
fi
"$cross_bin" /bin/sh -eu -c '
  test "$CROSS_SESSION" = 1
  test -x /usr/local/libexec/cross-apk2
  test -f /usr/share/keyrings/debian-archive-keyring.gpg
  test -f /run/openrc/softlevel
  test -S /run/dbus/system_bus_socket
  getent ahosts dl-cdn.alpinelinux.org >/dev/null
'

if [[ -x "${cross_bin%/*}/xpra-cross" ]]; then
  "${cross_bin%/*}/xpra-cross" --help >/dev/null
  "$cross_bin" /bin/sh -eu -c '
    test -f /etc/cross-xpra-enabled
    command -v xpra >/dev/null
    test "$(command -v xpra-cross)" = /usr/local/bin/xpra-cross
    command -v vlc >/dev/null
    test -f /usr/share/xpra/www/index.html
    grep -q "def map_all_keynames" \
      /usr/lib/python*/site-packages/xpra/x11/server/keyboard_config.py
    xpra-cross --help >/dev/null
    test "$XDG_RUNTIME_DIR" = "/run/user/$(id -u)"
    test -w "$XDG_RUNTIME_DIR"
  '
fi

probe="${CROSS_WORK:-/usr/local/cross/work/chronos}/.release-smoke-$$"
mkdir -p "$probe"
trap 'rm -rf -- "$probe"' EXIT
printf '#include <stdio.h>\nint main(void){puts("ok");}\n' > "$probe/main.c"
(cd "$probe" && "$cross_bin" cc main.c -o main && "$cross_bin" ./main) \
  | grep -qx ok

printf 'ChromeOS real-device smoke test: OK\n'

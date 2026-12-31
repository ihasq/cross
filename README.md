# Cross

Cross is a privileged Alpine Linux CLI development environment for ChromeOS
Developer Mode. It uses a chroot reached through a localhost-only OpenSSH
service. It is not a container, virtual machine, mount namespace, or security
boundary.

The ChromeOS home directory appears at the same path inside Alpine, so projects
can be edited on ChromeOS and built with Alpine tools without copying them.

## Security model

Cross shares the ChromeOS kernel, PID namespace, network namespace and selected
host kernel interfaces. The `chronos` account has passwordless root inside the
chroot. Root inside Cross can therefore have host-root-equivalent impact. Do not
run untrusted privileged code.

Cross does not disable ChromeOS rootfs verification. After each reboot, logging
in as `chronos` on VT-2 automatically runs `cross start`. On images where
`/etc/init` is already writable, an Upstart job can also start the service after
the encrypted home directory becomes available.

Read [SECURITY.md](SECURITY.md) and [COMPATIBILITY.md](COMPATIBILITY.md) before
installation.

## Requirements

- ChromeOS Developer Mode and VT-2 access as `chronos`
- `x86_64` or `aarch64`
- Host `sudo`, `tar`, OpenSSH, and curl or wget (`base64` also required for Cross Apps)
- At least 2.4 GiB free on the filesystem containing `/usr/local/cross`
- Network access to the Alpine and Debian repositories

Cross currently supports one `chronos` environment per installation. It does
not support other ChromeOS users or multiple simultaneous rootfs versions.

## Verified installation

Download the installer and its release checksum as separate files. Do not pipe
an unverified network response into a shell.

```bash
cd ~/Downloads
curl --fail --location --proto '=https' --tlsv1.2 \
  -o cross.sh https://cross-sh.pages.dev/cross.sh
curl --fail --location --proto '=https' --tlsv1.2 \
  -o SHA256SUMS https://cross-sh.pages.dev/SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
bash cross.sh
```

The checksum must also be published through a trusted release channel. A hash
downloaded only from the same potentially compromised origin is not an
independent authenticity proof. Use the checksum for the exact distribution
you downloaded. Tagged GitHub releases attach GitHub OIDC build provenance.
Verify the GitHub release installer with
`gh attestation verify cross.sh --repo <owner>/<repository>`.

The installer displays an EULA and must run interactively from VT-2, not as
root, from browser Crosh, or from inside Cross. It then offers Cross Apps and
the optional `xpra-cross` integration in separate default-No `[y/N]` prompts.
Both prompts are shown again during updates. Choosing No for Cross Apps removes
its runtime, SDK and wrappers while preserving apps and data under `~/.cross`.
Choosing No for `xpra-cross` removes its optional packages and wrapper.

After setup, reload the shell integration:

```bash
source ~/.bashrc
cross
```

After reboot, log in on VT-2 to start Cross automatically. If startup fails,
retry from VT-2:

```bash
/usr/local/cross/bin/cross start
```

## Installed environment

Cross installs Alpine 3.24 packages with apk signature verification, including:

- Bash, Git, curl, OpenSSH, Nano, Vim, FFmpeg and GNU CLI utilities
- Alpine SDK, GCC, binutils, CMake, Meson, Samurai and Autotools
- Rust, Cargo, rustup, rustfmt and Clippy
- Node.js, npm and npx
- OpenRC scripts, timezone data and log rotation tools
- Common development headers and libraries
- A limited Debian glibc runtime aid from experimental or unstable
- An `xdg-open` bridge to the ChromeOS URL handler
- Optionally, Cross Apps and the `vite-plugin-cross` SDK, plus Files in the Pages installer
- Optionally, an Xpra HTML5 server, VLC GUI, and `xpra-cross` session manager

The Alpine minirootfs SHA-256 digest is pinned in the reviewed installer.
Debian `Packages.xz` is checked against a cryptographically verified
`InRelease`, using the Debian archive keyring delivered as a signed Alpine
package. Debian package payload hashes are then verified before extraction.

The side-loaded glibc runtime is not a claim that every glibc-linked binary is
compatible. See [COMPATIBILITY.md](COMPATIBILITY.md).

## Usage

Start a login shell or run one command:

```bash
cross
cross git --version
cross cargo build
cross npm test
```

The shell profile also exposes wrappers for Git and SSH tools, GCC/binutils,
Make, CMake, Meson, Autotools, Rust, Node.js, Python and `xdg-open`. Host `bash`,
`sh`, `curl` and `wget` are not replaced. To bypass a service-command name, use
`cross -- <command>`.

The wrapper layer can be bypassed with an explicit host path such as
`/usr/bin/git`. Remove the marked `cross-alpine` block from `.bashrc` to disable
all wrappers without uninstalling the environment.

### Optional Cross Apps

Choose Yes at `Install optional Cross Apps? [y/N]:` during setup to install
Cross Apps and the SDK. Pressing Enter selects No. When enabled, Cross
starts a local PWA server on **127.0.0.1:32221**. App bundles live in
`~/.cross/apps/{alias}/` and open at `http://{alias}.localhost:32221`.
The Cloudflare Pages installer includes the Files PWA for offline setup.
Open **http://files.localhost:32221** to install it from Chrome. The repository
and tagged GitHub installers include the runtime and SDK. All installers
preserve an existing `~/.cross/apps/files` directory.

When Apps are not selected, Cross starts without the Apps listener or SDK.
Rerun the installer and choose Yes to enable it later; existing apps under
`~/.cross` are kept when disabling or re-enabling Apps.

Create an app inside Cross using the bundled `vite-plugin-cross` SDK:

```bash
cross
cross-apps create notes
cd notes
npm install
npm run build
xdg-open http://notes.localhost:32221
```

The Vite plugin generates the PWA assets and deploys the build automatically.
Each project includes `AGENTS.md` instructions for coding agents. The browser
SDK exposes file operations and interactive stdio at
`http://127.0.0.1:32221/api`, with explicit per-app permissions. The API rejects
requests unless their Origin exactly matches an installed app's
`http://{alias}.localhost:32221` URL. Requests without Origin are also denied.

Read [Cross Apps and API documentation](docs/CROSS_APPS.md) for configuration,
permissions, limits and development instructions. Apps execute trusted local
code; stdio permission grants the Cross user's command-execution authority.

### Optional Xpra integration

When selected during setup, `xpra-cross` is installed inside Alpine. It starts
an Xpra session with its HTML5 client on a loopback-only port and asks ChromeOS
to open the canvas in Chrome:

```bash
cross
xpra-cross start --start=vlc
xpra-cross status
xpra-cross url
xpra-cross log 120
xpra-cross stop
```

The default canvas is `http://127.0.0.1:32223/` on X display `:100`.
`XPRA_CROSS_PORT` and `XPRA_CROSS_DISPLAY` can override those values. The TCP
listener is bound only to IPv4 loopback, so it is reachable by the shared
ChromeOS browser but not directly from the LAN. Other local processes can still
connect; loopback is not an authentication boundary.

The host-side command of the same name is only a convenience forwarder into
Alpine, so `xpra-cross start --start=vlc` also works after leaving the Cross
shell. No native ChromeOS Xpra client is required.

### Package management

```bash
cross sudo apk update
cross sudo apk add <package>
cross sudo apk upgrade
```

Cross copies an apk-tools v2 static compatibility runner to the package-manager-
independent path `/usr/local/libexec/cross-apk2`, because affected ChromeOS
kernels reject apk-tools v3 package-script execution. The temporary
`apk-tools-static` package is removed before normal upgrades, so apk v3 cannot
replace the compatibility runner. This cross-branch mechanism is covered by the
release support matrix; it is not an upstream Alpine guarantee.

### OpenRC services

OpenRC is installed, although it is not PID 1. Compatible services can be
managed explicitly:

```bash
cross sudo rc-service <name> start
cross sudo rc-service <name> stop
```

Stopping Cross terminates every process whose root is the chroot. Services must
not assume systemd, a private PID namespace, or graceful machine shutdown.

### Host integration

`xdg-open` sends a URL or file URL to ChromeOS:

```bash
xdg-open https://example.com
xdg-open "$HOME/Documents/example.pdf"
```

The host system D-Bus socket is exposed with read-only mount flags. Those flags
do not restrict D-Bus methods; normal ChromeOS per-user bus policy remains the
authorization boundary.

`LANG`, `LC_*`, `TZ` and common HTTP proxy variables are forwarded through SSH.
Timezone files are copied during setup. SSH/GPG agent sockets, enterprise CA
stores and PAC settings are not bridged. The normal Cross shell does not bridge
clipboard or notifications; the optional Xpra HTML5 session can expose those
features subject to Chrome permissions.

DNS is copied from ChromeOS at startup and watched for changes while the service
runs. Routes, VPN interfaces and listening ports use the host network namespace.
Do not bind a development server to a non-loopback address unless LAN exposure
is intended.

## Lifecycle management

Run state-changing service commands from VT-2. They are serialized by an
operation lock.

```bash
cross status
cross start
cross stop
cross restart
cross doctor
cross log 120
cross disk
cross prune
```

`doctor` checks executable HOME mounts, symlinks, SSH keys, effective sshd
settings and authentication. `disk` reports storage consumption. `prune`
removes old downloads and caps oversized logs.

### Updating

Download and verify the new installer exactly as for first installation, then
run it from VT-2. Before mutating a complete installation, setup asks whether
to create a rollback snapshot of the rootfs and Cross configuration with a
default-Yes `[Y/n]` prompt. Pressing Enter or choosing Yes retains the existing
transactional behavior: if setup or validation fails, the old snapshot is
restored and the previously running service is restarted. Choosing No avoids
the snapshot copy, but a failed update cannot restore or restart the previous
installation automatically.

Package and patch upgrades within the supported Alpine branch are performed in
place. A branch migration requires an explicitly implemented migration and
otherwise stops without changing the rootfs.

The installer never deletes a usable rootfs because its patch version differs.
An incomplete rootfs is moved under `/usr/local/cross/recovery` rather than
deleted.

### Backup and restore

Backups contain the localhost SSH private key and are created mode 0600, with a
mandatory `.sha256` sidecar checked before restore.

```bash
cross backup "$HOME/Downloads/cross-backup.tar.gz"
cross restore "$HOME/Downloads/cross-backup.tar.gz"
```

Backup stops the chroot to obtain a consistent archive and restores the prior
running state. Restore rejects absolute paths and traversal entries, validates
Cross markers in a staging directory, atomically switches installations, and
retains the replaced installation beside `/usr/local/cross` for recovery.

### Uninstall

```bash
cross uninstall --yes
```

Uninstall stops the service, removes a Cross-managed Upstart job and shell
profile blocks, then moves the installation to a timestamped
`/usr/local/cross.uninstalled-*` directory. This is deliberately recoverable;
delete that directory after preserving any needed data.

Current Cross releases never disable verified boot. If an older release did,
use official ChromeOS recovery to restore a verified system image; deleting a
file from `/usr/local` cannot restore the verified root filesystem.

## Working directories and data

Commands started below the ChromeOS home retain the same working directory.
Commands started elsewhere use HOME. An additional writable area is available
at `/usr/local/cross/work/chronos`.

Data stored only under the Alpine rootfs is not part of the ChromeOS home
backup. Use `cross backup` before recovery, Powerwash, channel changes or other
operations that may erase the stateful partition.

## Architecture

```text
Crosh command
  -> ChromeOS host SSH client
  -> 127.0.0.1:32222
  -> VT-2-started sshd
  -> forced Cross session
  -> privileged Alpine chroot
```

sshd accepts only the generated key, binds IPv4 loopback, pins its host key and
disables forwarding, tunnels, user rc files and password authentication. These
restrictions protect the transport; they do not turn the chroot into a sandbox.
If optional Xpra support is enabled, its HTML5 endpoint uses a separate
loopback-only port. It does not broaden the SSH forced-command protocol.

```text
Chrome at http://127.0.0.1:32223
  -> loopback-only Xpra HTTP/WebSocket server inside Alpine
  -> virtual X11 display :100
  -> VLC or another command supplied with --start
```

## Installation layout

| Path | Purpose |
| --- | --- |
| `/usr/local/cross/alpine` | Alpine root filesystem |
| `/usr/local/cross/bin` | CLI and host wrappers |
| `/usr/local/cross/cache` | Verified download cache |
| `/usr/local/cross/etc` | Root-owned Cross and SSH configuration |
| `/usr/local/cross/log` | Service, boot and DNS watcher logs |
| `/usr/local/cross/run` | Runtime locks and client state |
| `/usr/local/cross/work/chronos` | Additional writable work area |
| `/usr/local/cross/recovery` | Incomplete rootfs retained for recovery |
| `~/.cross/apps/{alias}` | Cross App PWA bundles |
| `~/.cross/AGENTS.md` | App implementation guide for coding agents |
| `/usr/local/cross/log/apps.log` | Cross Apps startup and server log |
| `/usr/local/lib/vite-plugin-cross` (inside Alpine) | Bundled Vite plugin and browser SDK |

## Release policy

CI runs syntax, policy and ShellCheck validation. A publishable release also
requires the real-device matrix described in [COMPATIBILITY.md](COMPATIBILITY.md),
a generated `SHA256SUMS`, package inventory, license inventory and a reviewed
[CHANGELOG.md](CHANGELOG.md). Source licensing is in [LICENSE](LICENSE), with
third-party information in [THIRD_PARTY.md](THIRD_PARTY.md). An installed-package
SPDX inventory can be generated with `scripts/generate-sbom.sh`.

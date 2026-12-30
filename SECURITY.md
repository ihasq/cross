# Security

## Trust boundary

Cross is a privileged chroot, not a sandbox, container, or virtual machine. It
shares the ChromeOS kernel and PID namespace. The Cross user has passwordless
root inside the chroot, while host `/proc`, `/sys`, selected mounts, and a system
D-Bus socket are visible. Root inside Cross can therefore have host-root-
equivalent impact. Do not use Cross to run untrusted code with elevated rights.

The localhost SSH key is an access credential to this privileged environment.
Backups contain that key and must remain mode 0600 and confidential.

When optional `xpra-cross` support is enabled, Xpra serves its HTML5 client on
`127.0.0.1:32223` by default. The endpoint is not reachable directly from the
LAN, but loopback is not an authentication boundary: other local processes can
connect to the session. The SSH forced-command protocol remains unchanged.

Cross never disables verified boot. Older Cross versions did; uninstalling a
current release cannot re-enable it. Use the official ChromeOS recovery process
to restore a verified system image if an older release changed that state.

## Cross Apps

Cross Apps is optional and defaults to No in the installer. When selected, its
listener binds only `127.0.0.1:32221` and runs as `chronos` inside Alpine.
Choosing No during an update removes the runtime, SDK and wrappers and prevents
Apps startup, while retaining user data under `~/.cross`.
The native API accepts only the exact Host `127.0.0.1:32221` and an
Origin matching an installed app at `http://{alias}.localhost:32221`.
Missing, null, duplicate, unregistered and foreign Origins are rejected before
operations run. Preflights and actual requests both undergo validation; CORS
response headers alone are not the access check. WebSocket upgrades are denied.

Apps must explicitly declare file and stdio permissions. File operations reject
absolute paths, traversal, hidden paths, symlinks and non-regular files and are
scoped to the declared HOME-relative directory. The supplied Files app grants
access to HOME's visible files. Stdio permission allows arbitrary processes as
the Cross user, which has passwordless sudo; granting it trusts the app with
host-root-equivalent authority. A file root does not constrain stdio commands.

Only install trusted app bundles. Origin checking protects against other browser
origins; local programs can forge HTTP headers, and programs with the same Unix
user's rights can modify app manifests and race filesystem operations. Apps are
not sandboxed from those programs. No origin-header scheme can authenticate
against a hostile local process. App pages disallow framing and foreign scripts
through CSP. The PWA cache excludes native API requests and personal file data.

## Supply chain

Release `SHA256SUMS` authenticates the downloaded installer when obtained from
an independent trusted release channel. Alpine minirootfs digests are pinned in
the reviewed installer and Alpine packages retain apk signature verification.
Debian experimental metadata is accepted only after `InRelease` verification
with Alpine's signed `debian-archive-keyring` package.

Tag-triggered releases use GitHub OIDC build-provenance attestations for
`cross.sh`. Verify them with `gh attestation verify` against the canonical
repository in addition to checking `SHA256SUMS`.

## Reporting

Do not publish an exploitable issue before a fix is available. Report it through
the repository's private security-advisory facility. No unattended security
support period is promised; users must apply both ChromeOS and Alpine updates.

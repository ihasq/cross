import { test } from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';

const installer = await fs.readFile(new URL('../../cross.sh', import.meta.url), 'utf8');
const generated = installer.slice(installer.indexOf('# BEGIN GENERATED CROSS APPS'), installer.indexOf('# END GENERATED CROSS APPS'));
const service = installer.split("<<'SERVICE'\n")[1].split('\nSERVICE\n')[0];
function extractFunction(source, name) {
  const match = source.match(new RegExp(`^${name}\\(\\) \\{[\\s\\S]*?^\\}`, 'm'));
  assert.ok(match, `Missing ${name}`);
  return match[0];
}
async function fixture(t) {
  const temp = await fs.mkdtemp(path.join(os.tmpdir(), 'cross-optional-apps-'));
  t.after(() => fs.rm(temp, { recursive: true, force: true }));
  const root = path.join(temp, 'alpine');
  const bin = path.join(temp, 'bin');
  const home = path.join(temp, 'home');
  await fs.mkdir(bin, { recursive: true });
  await fs.mkdir(home);
  return { temp, root, bin, home, env: { ...process.env, PREFIX: temp, CROSS_ROOT: root, CROSS_BIN: bin, HOME: home } };
}

test('Apps prompt defaults to No, accepts both choices, retries invalid input and rejects EOF', () => {
  // Redirect only the TTY I/O for this test; exercise the real prompt logic.
  const prompt = extractFunction(installer, 'prompt_cross_apps_install').replaceAll('>/dev/tty', '>&2').replaceAll('</dev/tty', '');
  const script = `set -eu\ninfo() { :; }\ndie() { echo "$*" >&2; exit 1; }\nINSTALL_CROSS_APPS=1\n${prompt}\nprompt_cross_apps_install\nprintf '%s' "$INSTALL_CROSS_APPS"`;
  for (const [input, expected] of [['\n', '0'], ['n\n', '0'], ['N\n', '0'], ['y\n', '1'], ['Y\n', '1'], ['invalid\ny\n', '1']]) {
    const result = spawnSync('bash', ['-c', script], { input, encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, expected);
    assert.match(result.stderr, /Install optional Cross Apps\? \[y\/N\]/);
    if (input.startsWith('invalid')) assert.match(result.stderr, /Please answer y or n/);
  }
  const eof = spawnSync('bash', ['-c', script], { input: '', encoding: 'utf8' });
  assert.equal(eof.status, 1);
  assert.match(eof.stderr, /unable to read the Cross Apps response/);
});

test('selection installs and removes the runtime and SDK while preserving user apps, then allows re-enabling', async t => {
  const f = await fixture(t);
  const app = path.join(f.home, '.cross/apps/custom');
  await fs.mkdir(app, { recursive: true });
  await fs.writeFile(path.join(app, 'index.html'), 'user app');
  await fs.writeFile(path.join(f.home, '.cross/AGENTS.md'), 'user instructions');
  const configure = selection => execFileSync('bash', ['-c', `set -euo pipefail
info() { :; }
# File operations stay inside the fixture; ownership changes require no root.
sudo() { if [[ "$1" == chown ]]; then return 0; fi; "$@"; }
INSTALL_CROSS_APPS=${selection}
${generated}
configure_cross_apps
`], { env: f.env, stdio: 'pipe' });
  configure(0);
  await assert.rejects(fs.stat(path.join(f.root, 'usr/local/lib/cross-apps')), { code: 'ENOENT' });
  configure(1);
  assert.equal((await fs.stat(path.join(f.root, 'etc/cross-apps-enabled'))).isFile(), true);
  assert.equal((await fs.stat(path.join(f.root, 'usr/local/lib/cross-apps/cli.mjs'))).isFile(), true);
  assert.equal((await fs.stat(path.join(f.root, 'usr/local/lib/vite-plugin-cross/client.mjs'))).isFile(), true);
  await fs.writeFile(path.join(f.bin, 'cross-apps'), 'host wrapper');
  // Releases before the optional installer had no enablement marker.
  await fs.unlink(path.join(f.root, 'etc/cross-apps-enabled'));
  configure(0);
  for (const name of ['etc/cross-apps-enabled', 'usr/local/bin/cross-apps', 'usr/local/lib/cross-apps', 'usr/local/lib/vite-plugin-cross']) await assert.rejects(fs.stat(path.join(f.root, name)), { code: 'ENOENT' });
  await assert.rejects(fs.stat(path.join(f.bin, 'cross-apps')), { code: 'ENOENT' });
  assert.equal(await fs.readFile(path.join(app, 'index.html'), 'utf8'), 'user app');
  assert.equal(await fs.readFile(path.join(f.home, '.cross/AGENTS.md'), 'utf8'), 'user instructions');
  configure(1);
  assert.equal((await fs.stat(path.join(f.root, 'etc/cross-apps-enabled'))).isFile(), true);
});

test('unselected Apps skip startup and do not fail Cross status', async t => {
  const f = await fixture(t);
  const functions = `${extractFunction(service, 'start_apps')}\n${extractFunction(service, 'status_service')}`;
  const script = `set -eu
info() { printf '%s\\n' "$*"; }
warn() { printf '%s\\n' "$*" >&2; }
master_pid() { echo 42; }
apps_pid() { echo 'UNEXPECTED APPS PROBE' >&2; return 1; }
${functions}
start_apps
status_service
`;
  const disabled = spawnSync('bash', ['-c', script], { env: { ...f.env, CROSS_SSH_PORT: '32222' }, encoding: 'utf8' });
  assert.equal(disabled.status, 0, disabled.stderr);
  assert.match(disabled.stdout, /Apps not installed/);
  assert.equal(disabled.stderr, '');
  await fs.mkdir(path.join(f.root, 'etc'), { recursive: true });
  await fs.writeFile(path.join(f.root, 'etc/cross-apps-enabled'), 'enabled');
  const stopped = spawnSync('bash', ['-c', script.replace('start_apps\nstatus_service', 'status_service')], { env: { ...f.env, CROSS_SSH_PORT: '32222' }, encoding: 'utf8' });
  assert.equal(stopped.status, 3);
  assert.match(stopped.stderr, /Apps stopped/);
  const running = spawnSync('bash', ['-c', script.replace("echo 'UNEXPECTED APPS PROBE' >&2; return 1;", 'echo 43;')], { env: { ...f.env, CROSS_SSH_PORT: '32222' }, encoding: 'utf8' });
  assert.equal(running.status, 0, running.stderr);
  assert.match(running.stdout, /Apps running \(pid 43/);
});

test('host wrapper is generated only when Apps are selected', async t => {
  const f = await fixture(t);
  const wrappers = installer.slice(installer.indexOf('  local spec cmd remote_path'), installer.indexOf('  # A previous version installed a special npx helper'));
  const run = selection => execFileSync('bash', ['-c', `set -eu\nINSTALL_CROSS_APPS=${selection}\nwrappers() {\n${wrappers}\n}\nwrappers`], { env: f.env, stdio: 'pipe' });
  run(1);
  assert.match(await fs.readFile(path.join(f.bin, 'cross-apps'), 'utf8'), /\/usr\/local\/bin\/cross-apps/);
  run(0);
  await assert.rejects(fs.stat(path.join(f.bin, 'cross-apps')), { code: 'ENOENT' });
  assert.equal((await fs.stat(path.join(f.bin, 'node'))).isFile(), true);
});

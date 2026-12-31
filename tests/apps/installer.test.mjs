import { test } from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { execFileSync } from 'node:child_process';
import http from 'node:http';
import { createAppsServer } from '../../packages/cross-apps/server.mjs';
import { pwaAssets } from '../../packages/vite-plugin-cross/pwa.mjs';
import { renderInstaller } from '../../scripts/embed-apps.mjs';

test('embedded installer installs the runtime, SDK, Files PWA and agent instructions without network access', async t => {
  const temp = await fs.mkdtemp(path.join(os.tmpdir(), 'cross-install-apps-'));
  t.after(() => fs.rm(temp, { recursive: true, force: true }));
  const original = await fs.readFile(new URL('../../cross.sh', import.meta.url), 'utf8');
  assert.doesNotMatch(original, /\/usr\/local\/lib\/cross-apps\/files\//);
  // Exercise Pages packaging with a prebuilt fixture, without running the Files build.
  const bundle = path.join(temp, 'dist/files');
  await fs.mkdir(path.join(bundle, 'assets'), { recursive: true });
  const assets = { 'index.html': '<script type="module" src="/assets/index.js"></script>', 'assets/index.js': 'export {};' };
  const config = { alias: 'files', name: 'Cross Files', permissions: { files: { root: '.' } } };
  Object.assign(assets, pwaAssets(config, Object.keys(assets), 'fixture'));
  for (const [name, data] of Object.entries(assets)) await fs.writeFile(path.join(bundle, name), data);
  const installer = await renderInstaller(bundle);
  const block = installer.slice(installer.indexOf('# BEGIN GENERATED CROSS APPS'), installer.indexOf('# END GENERATED CROSS APPS'));
  const matches = [...block.matchAll(/sudo tee "\$CROSS_ROOT([^"\n]+)" >\/dev\/null\n([A-Za-z0-9+/=\n]+)\nCROSS_APPS_ASSET/g)];
  assert.ok(matches.length >= 10 + Object.keys(assets).length);
  for (const [, file, data] of matches) {
    const target = path.join(temp, file);
    await fs.mkdir(path.dirname(target), { recursive: true });
    await fs.writeFile(target, Buffer.from(data, 'base64'));
  }
  const cli = path.join(temp, 'usr/local/lib/cross-apps/cli.mjs');
  const home = path.join(temp, 'home');
  await fs.mkdir(home);
  const env = { ...process.env, HOME: home };
  const files = path.join(home, '.cross/apps/files');
  const bundled = path.join(path.dirname(cli), 'files');
  await fs.rename(bundled, path.join(temp, 'saved-bundle'));
  execFileSync(process.execPath, [cli, 'setup'], { env });
  await assert.rejects(fs.stat(files), { code: 'ENOENT' });
  await fs.rename(path.join(temp, 'saved-bundle'), bundled);
  execFileSync(process.execPath, [cli, 'setup'], { env });
  assert.equal(JSON.parse(await fs.readFile(path.join(files, 'cross-app.json'))).alias, 'files');
  assert.deepEqual((await fs.readdir(files, { recursive: true })).sort(), (await fs.readdir(bundle, { recursive: true })).sort());
  for (const [name, data] of Object.entries(assets)) {
    assert.deepEqual(await fs.readFile(path.join(files, name)), Buffer.from(data));
  }
  assert.match(await fs.readFile(path.join(home, '.cross/AGENTS.md'), 'utf8'), /32221/);
  await fs.writeFile(path.join(files, 'index.html'), 'customized Files');
  execFileSync(process.execPath, [cli, 'setup'], { env });
  assert.equal(await fs.readFile(path.join(files, 'index.html'), 'utf8'), 'customized Files');
  const source = path.join(temp, 'my-notes');
  execFileSync(process.execPath, [cli, 'create', 'my-notes', source], { env });
  assert.match(await fs.readFile(path.join(source, 'AGENTS.md'), 'utf8'), /permissions/);
  assert.match(await fs.readFile(path.join(source, 'vite.config.js'), 'utf8'), /my-notes/);
  assert.equal(await fs.readFile(path.join(source, '.npmrc'), 'utf8'), 'install-links=true\n');
  assert.throws(() => execFileSync(process.execPath, [cli, 'create', 'my-notes', source], { env, stdio: 'pipe' }));
  // Serve precisely the decoded, installed PWA through the real runtime.
  const server = createAppsServer({ home, port: 0 });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections(); }));
  const port = server.address().port;
  const result = await new Promise((resolve, reject) => {
    http.get({ host: '127.0.0.1', port, path: '/manifest.webmanifest', headers: { Host: `files.localhost:${port}` } }, response => {
      let body = '';
      response.on('data', chunk => { body += chunk; });
      response.on('end', () => resolve({ status: response.statusCode, body }));
    }).on('error', reject);
  });
  assert.equal(result.status, 200);
  assert.equal(JSON.parse(result.body).display, 'standalone');
});

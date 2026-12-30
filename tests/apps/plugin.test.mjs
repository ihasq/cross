import { test } from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { build } from 'vite';
import cross, { deployApp } from '../../packages/vite-plugin-cross/index.mjs';

test('real Vite build produces installable PWA assets and deploys only the bundle', async t => {
  const temp = await fs.mkdtemp(path.join(os.tmpdir(), 'cross-vite-'));
  t.after(() => fs.rm(temp, { recursive: true, force: true }));
  const root = path.join(temp, 'project');
  const appsDir = path.join(temp, 'apps');
  await fs.mkdir(root);
  await fs.writeFile(path.join(root, 'index.html'), '<!doctype html><html><head><title>Test</title></head><body><script type="module" src="/main.js"></script></body></html>');
  await fs.writeFile(path.join(root, 'main.js'), "document.body.append('Test app');");
  await fs.writeFile(path.join(root, 'private-not-bundled.txt'), 'private source');
  const options = { alias: 'test-app', name: 'Test App', permissions: { files: { root: 'Documents' } }, appsDir };
  await build({ root, configFile: false, logLevel: 'silent', plugins: [cross(options)] });
  const target = path.join(appsDir, 'test-app');
  const html = await fs.readFile(path.join(target, 'index.html'), 'utf8');
  assert.match(html, /manifest.webmanifest/);
  assert.match(html, /cross-register.js/);
  assert.equal(html.includes('<script>'), false);
  const manifest = JSON.parse(await fs.readFile(path.join(target, 'manifest.webmanifest')));
  assert.equal(manifest.display, 'standalone');
  assert.equal(manifest.start_url, '/');
  assert.deepEqual(manifest.icons.map(i => i.sizes), ['192x192', '512x512']);
  for (const size of [192, 512]) {
    const png = await fs.readFile(path.join(target, `cross-icon-${size}.png`));
    assert.equal(png.readUInt32BE(16), size); assert.equal(png.readUInt32BE(20), size);
  }
  const sw = await fs.readFile(path.join(target, 'sw.js'), 'utf8');
  assert.match(sw, /url.origin !== self.location.origin/);
  assert.match(sw, /url.pathname.startsWith\('\/api\/'\)/);
  assert.match(sw, /\/assets\/index-/);
  assert.equal((await fs.readdir(target)).includes('private-not-bundled.txt'), false);
  assert.deepEqual(JSON.parse(await fs.readFile(path.join(target, 'cross-app.json'))).permissions, options.permissions);
  await fs.writeFile(path.join(root, 'main.js'), "document.body.append('Updated');");
  await build({ root, configFile: false, logLevel: 'silent', plugins: [cross(options)] });
  assert.notEqual(await fs.readFile(path.join(target, 'sw.js'), 'utf8'), sw);
  assert.deepEqual((await fs.readdir(appsDir)).filter(n => n.startsWith('.')), []);
  await build({ root, configFile: false, logLevel: 'silent', plugins: [cross({ ...options, alias: 'ci-app', deploy: false })] });
  await assert.rejects(fs.stat(path.join(appsDir, 'ci-app')), { code: 'ENOENT' });
});

test('plugin rejects unsafe aliases and permission configurations', () => {
  for (const alias of ['../files', '', 'Files', '-files', 'files-', 'a.b', 'a'.repeat(64)]) assert.throws(() => cross({ alias }));
  for (const root of ['/etc', '../Documents', '.ssh', 'Documents/../secret', 'a\\b', '']) assert.throws(() => cross({ alias: 'files', permissions: { files: { root } } }));
  assert.throws(() => cross({ alias: 'files', permissions: { stdio: 'true' } }));
  assert.throws(() => cross({ alias: 'files', permissions: { unknown: true } }));
  assert.doesNotThrow(() => cross({ alias: 'files', permissions: { files: { root: '.' } } }));
});

test('deployment refuses unmanaged folders, symlinks, overlap and failed builds', async t => {
  const temp = await fs.mkdtemp(path.join(os.tmpdir(), 'cross-deploy-'));
  t.after(() => fs.rm(temp, { recursive: true, force: true }));
  const source = path.join(temp, 'dist'); const apps = path.join(temp, 'apps');
  await fs.mkdir(source); await fs.mkdir(apps);
  await fs.writeFile(path.join(source, 'cross-app.json'), JSON.stringify({ alias: 'demo' }));
  await fs.writeFile(path.join(source, 'index.html'), 'good');
  await deployApp(source, apps, 'demo');
  await fs.symlink('/etc/passwd', path.join(source, 'leak'));
  await assert.rejects(deployApp(source, apps, 'demo'), /symlink/);
  assert.equal(await fs.readFile(path.join(apps, 'demo/index.html'), 'utf8'), 'good');
  await fs.rm(path.join(source, 'leak'));
  await fs.mkdir(path.join(apps, 'unmanaged'));
  await fs.writeFile(path.join(apps, 'unmanaged/preserve.txt'), 'keep');
  await assert.rejects(deployApp(source, apps, 'unmanaged'));
  assert.equal(await fs.readFile(path.join(apps, 'unmanaged/preserve.txt'), 'utf8'), 'keep');
  await fs.symlink(path.join(apps, 'demo'), path.join(apps, 'symlink'));
  await assert.rejects(deployApp(source, apps, 'symlink'), /symlink/);
  await assert.rejects(deployApp(apps, apps, 'demo'), /separate/);
  assert.deepEqual((await fs.readdir(apps)).filter(n => n.startsWith('.')), []);
});

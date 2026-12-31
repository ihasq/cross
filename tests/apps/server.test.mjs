import { test } from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import net from 'node:net';
import { execFileSync } from 'node:child_process';
import { fixture, untilOutput } from './helpers.mjs';

test('loopback vhost routing, SPA navigation and static security headers', async t => {
  const f = await fixture(t);
  assert.equal(f.server.address().address, '127.0.0.1');
  const headers = { Host: `files.localhost:${f.port}`, Origin: undefined };
  delete headers.Origin;
  const result = await f.request('/', { headers: { ...headers, Origin: f.origin } });
  assert.equal(result.status, 200);
  assert.match(result.text, /files/);
  assert.match(result.headers['content-security-policy'], /frame-ancestors 'none'/);
  assert.equal(result.headers['x-content-type-options'], 'nosniff');
  assert.equal((await f.request('/app.js', { headers })).headers['content-type'], 'text/javascript; charset=utf-8');
  assert.equal((await f.request('/folder/nested', { headers: { ...headers, Accept: 'text/html' } })).status, 200);
  assert.equal((await f.request('/missing.js', { headers })).status, 404);
  assert.equal((await f.request('/', { headers: { Host: `other.localhost:${f.port}`, Origin: `http://other.localhost:${f.port}` } })).text, '<html>other</html>');
  for (const host of [`127.0.0.1:${f.port}`, `localhost:${f.port}`, `files.localhost.evil:${f.port}`, `files.localhost:${f.port + 1}`]) assert.equal((await f.request('/', { headers: { Host: host } })).status, 403, host);
  assert.equal((await f.request('/', { headers: { ...headers, Origin: 'https://evil.example' } })).status, 403);
  assert.equal((await f.request('/app.js', { headers: { ...headers, 'Sec-Fetch-Site': 'cross-site', 'Sec-Fetch-Mode': 'no-cors' } })).status, 403);
});

test('API rejects invalid, missing, duplicate and unregistered Origins before writing', async t => {
  const f = await fixture(t);
  const invalid = ['null', 'https://evil.example', `http://localhost:${f.port}`, `http://127.0.0.1:${f.port}`, `https://files.localhost:${f.port}`, `http://files.localhost:${f.port + 1}`, `http://files.localhost.evil:${f.port}`, `http://files.localhost:${f.port}/`, `http://files.localhost:${f.port}@evil.example`, `http://uninstalled.localhost:${f.port}`, `http://a.b.localhost:${f.port}`, `http://-files.localhost:${f.port}`];
  for (const Origin of invalid) {
    const result = await f.request('/api/files?path=blocked.txt', { method: 'PUT', headers: { Origin }, data: { content: 'bad' } });
    assert.equal(result.status, 403, Origin);
    assert.equal(result.headers['access-control-allow-origin'], undefined, Origin);
  }
  const raw = ['Host', `127.0.0.1:${f.port}`, 'Content-Type', 'application/json'];
  assert.equal((await f.request('/api/files?path=blocked.txt', { method: 'PUT', raw, data: { content: 'bad' } })).status, 403);
  assert.equal((await f.request('/api', { raw: [...raw, 'Origin', f.origin, 'Origin', f.origin] })).status, 403);
  assert.equal((await f.request('/api', { raw: [...raw, 'Host', `evil.example:${f.port}`, 'Origin', f.origin] })).status, 403);
  await assert.rejects(fs.stat(path.join(f.home, 'Documents/blocked.txt')), { code: 'ENOENT' });
  for (const Host of [`files.localhost:${f.port}`, `localhost:${f.port}`, `evil.example:${f.port}`]) assert.equal((await f.request('/api', { headers: { Host } })).status, 403);
  assert.equal((await f.request('/api', { headers: { 'Sec-Fetch-Mode': 'navigate' } })).status, 403);
  assert.equal((await f.request('/api', { headers: { 'Sec-Fetch-Dest': 'iframe' } })).status, 403);
});

test('preflights allow only exact installed origins, JSON headers and supported methods', async t => {
  const f = await fixture(t);
  const result = await f.request('/api/files', { method: 'OPTIONS', headers: { 'Access-Control-Request-Method': 'PUT', 'Access-Control-Request-Headers': 'content-type', 'Access-Control-Request-Private-Network': 'true' } });
  assert.equal(result.status, 204);
  assert.equal(result.headers['access-control-allow-origin'], f.origin);
  assert.equal(result.headers['access-control-allow-private-network'], 'true');
  assert.equal(result.headers['access-control-allow-credentials'], undefined);
  assert.equal((await f.request('/api', { method: 'OPTIONS', headers: { 'Access-Control-Request-Method': 'PATCH' } })).status, 403);
  assert.equal((await f.request('/api', { method: 'OPTIONS', headers: { 'Access-Control-Request-Method': 'PUT', 'Access-Control-Request-Headers': 'x-evil' } })).status, 403);
  const info = await f.request('/api');
  assert.equal(info.status, 200);
  assert.equal(info.json.alias, 'files');
  assert.equal(info.headers['cache-control'], 'no-store');
});

test('file writes, reads, listing and mkdir respect the manifest root', async t => {
  const f = await fixture(t);
  const write = await f.request('/api/files?path=new.txt', { method: 'PUT', data: { content: 'こんにちは\n' } });
  assert.equal(write.status, 200);
  assert.equal(await fs.readFile(path.join(f.home, 'Documents/new.txt'), 'utf8'), 'こんにちは\n');
  assert.equal((await f.request('/api/files?path=new.txt')).json.content, 'こんにちは\n');
  assert.equal((await f.request('/api/directories', { method: 'POST', data: { path: 'drafts' } })).status, 201);
  assert.equal((await f.request('/api/files?path=drafts', { method: 'PUT', data: { content: 'bad' } })).status, 400);
  assert.equal((await f.request('/api/files?path=drafts/note.txt', { method: 'PUT', data: { content: 'draft' } })).status, 200);
  assert.deepEqual((await f.request('/api/files')).json.entries.map(e => e.name).sort(), ['drafts', 'hello.txt', 'new.txt']);
  assert.equal((await f.request('/api/files?path=new.txt', { method: 'PUT', headers: { 'Content-Type': 'text/plain' }, data: { content: 'bad' } })).status, 415);
  assert.equal((await f.request('/api/files?path=new.txt', { method: 'PUT', data: { content: 'x'.repeat(1024 * 1024) } })).status, 413);
  assert.equal((await f.request('/api/files?path=new.txt')).json.content, 'こんにちは\n');
  assert.equal((await f.request('/api/files', { headers: { Origin: `http://viewer.localhost:${f.port}` } })).status, 403);
  assert.equal((await f.request('/api/stdio', { method: 'POST', headers: { Origin: `http://viewer.localhost:${f.port}` }, data: { command: 'true' } })).status, 403);
});

test('traversal, hidden paths, symlinks, special files and manifest mismatches are rejected', async t => {
  const f = await fixture(t);
  await fs.symlink('../outside.txt', path.join(f.home, 'Documents/link.txt'));
  await fs.symlink(f.home, path.join(f.home, 'Documents/escape'));
  await fs.writeFile(path.join(f.home, 'Documents/.secret'), 'hidden');
  await fs.writeFile(path.join(f.home, 'Documents/binary'), Buffer.from([0xff, 0xfe]));
  assert.equal((await f.request('/api/files?path=binary')).status, 400);
  execFileSync('mkfifo', [path.join(f.home, 'Documents/pipe')]);
  assert.equal((await f.request('/api/files?path=pipe')).status, 400);
  assert.equal((await f.request('/api/files?path=pipe', { method: 'PUT', data: { content: 'bad' } })).status, 400);
  for (const name of ['../outside.txt', '/etc/passwd', '.secret', 'drafts/../../outside.txt', 'link.txt', 'escape/outside.txt', 'x\\y', 'x\0y']) {
    const endpoint = `/api/files?path=${encodeURIComponent(name)}`;
    assert.ok([400, 403, 404].includes((await f.request(endpoint)).status), name);
    assert.ok([400, 403, 404].includes((await f.request(endpoint, { method: 'PUT', data: { content: 'bad' } })).status), name);
  }
  assert.equal(await fs.readFile(path.join(f.home, 'outside.txt'), 'utf8'), 'outside');
  assert.equal((await f.request('/api/files')).json.entries.some(e => e.name === 'link.txt' || e.name === '.secret'), false);
  for (const url of ['/%2e%2e/outside.txt', '/%2e%2e%2foutside.txt', '/%00', '/%zz']) assert.ok([400, 403].includes((await f.request(url, { headers: { Host: `files.localhost:${f.port}` } })).status));
  await fs.symlink(path.join(f.home, 'outside.txt'), path.join(f.apps, 'files/leak.txt'));
  assert.equal((await f.request('/leak.txt', { headers: { Host: `files.localhost:${f.port}` } })).status, 403);
  await fs.writeFile(path.join(f.apps, 'files/cross-app.json'), JSON.stringify({ alias: 'different', permissions: { stdio: true } }));
  assert.equal((await f.request('/api')).status, 403);
});

test('file operations protect the root, hidden descendants and existing destinations', async t => {
  const f = await fixture(t);
  const change = (operation, path, destination, headers) =>
    f.request('/api/files', { method: 'POST', data: { operation, path, destination }, headers });
  const remove = path => f.request('/api/files', { method: 'DELETE', data: { path } });
  await fs.mkdir(path.join(f.home, 'Documents/dir'));
  await fs.writeFile(path.join(f.home, 'Documents/dir/.hidden'), 'secret');
  for (const operation of ['copy', 'move']) {
    assert.equal((await change(operation, 'dir', 'dest')).status, 403);
    assert.equal((await change(operation, 'dir', 'dir/nested')).status, 409);
    assert.equal((await change(operation, 'hello.txt', '../outside.txt')).status, 403);
    assert.equal((await change(operation, 'hello.txt', 'hello.txt')).status, 409);
    assert.equal((await change(operation, 'hello.txt', 'dest', { Origin: 'null' })).status, 403);
    assert.equal((await change(operation, 'hello.txt', 'dest', { Origin: `http://viewer.localhost:${f.port}` })).status, 403);
  }
  assert.equal((await remove('')).status, 400);
  assert.equal((await remove('dir')).status, 409);
  assert.equal((await remove('dir/.hidden')).status, 403);
  await fs.symlink('../outside.txt', path.join(f.home, 'Documents/link'));
  assert.equal((await remove('link')).status, 403);
  assert.equal((await change('copy', 'link', 'dest')).status, 403);
  assert.equal((await f.request('/api/files?binary=1&path=link')).status, 403);
  assert.equal((await f.request('/api/files?path=hello.txt')).json.content, 'hello');
  await assert.rejects(fs.stat(path.join(f.home, 'Documents/dest')), { code: 'ENOENT' });
  const results = await Promise.all([change('copy', 'hello.txt', 'dest'), change('move', 'hello.txt', 'dest')]);
  assert.deepEqual(results.map(result => result.status), [200, 409]);
});

test('stdio supports stdin, stdout, stderr, exit codes, cursors and ownership', async t => {
  const f = await fixture(t);
  const created = await f.request('/api/stdio', { method: 'POST', data: { command: process.execPath, args: ['-e', "process.stdin.on('data', b => process.stdout.write(b)); process.stdin.on('end', () => { console.error('stderr works'); process.exitCode=7; });"] } });
  assert.equal(created.status, 201);
  const { id } = created.json;
  assert.equal((await f.request(`/api/stdio/${id}`, { headers: { Origin: `http://other.localhost:${f.port}` } })).status, 404);
  assert.equal((await f.request(`/api/stdio/${id}/stdin`, { method: 'POST', data: { data: 'hello stdio\n', end: true } })).status, 200);
  const result = await untilOutput(f.request, id);
  assert.equal(result.json.exitCode, 7);
  assert.equal(result.json.events.filter(e => e.stream === 'stdout').map(e => e.data).join(''), 'hello stdio\n');
  assert.equal(result.json.events.filter(e => e.stream === 'stderr').map(e => e.data).join(''), 'stderr works\n');
  assert.equal((await f.request(`/api/stdio/${id}?after=${result.json.next}`)).json.events.length, 0);
  assert.equal((await f.request(`/api/stdio/${id}/stdin`, { method: 'POST', data: { data: 'late' } })).status, 409);
  assert.equal((await f.request(`/api/stdio/${id}`, { method: 'DELETE', data: {} })).status, 200);
  assert.equal((await f.request(`/api/stdio/${id}`)).status, 404);
});

test('stdio enforces limits and handles missing commands', async t => {
  const f = await fixture(t);
  const bad = await f.request('/api/stdio', { method: 'POST', data: { command: 'cross-does-not-exist-xyz' } });
  assert.equal(bad.status, 201);
  assert.match((await untilOutput(f.request, bad.json.id)).json.events[0].data, /ENOENT/);
  await f.request(`/api/stdio/${bad.json.id}`, { method: 'DELETE', data: {} });
  assert.equal((await f.request('/api/stdio', { method: 'POST', data: { command: 'true', cwd: '../' } })).status, 403);
  assert.equal((await f.request('/api/stdio', { method: 'POST', data: { command: 'true', args: 'bad' } })).status, 400);
  const sessions = [];
  for (let i = 0; i < 8; i++) sessions.push((await f.request('/api/stdio', { method: 'POST', data: { command: process.execPath, args: ['-e', 'setInterval(()=>{},1000)'] } })).json.id);
  assert.equal((await f.request('/api/stdio', { method: 'POST', data: { command: 'true' } })).status, 429);
  for (const id of sessions) assert.equal((await f.request(`/api/stdio/${id}`, { method: 'DELETE', data: {} })).status, 200);
});

test('idle stdio sessions expire and are removed', async t => {
  const f = await fixture(t, { sessionTimeout: 100 });
  const { json: { id } } = await f.request('/api/stdio', { method: 'POST', data: { command: process.execPath, args: ['-e', 'setInterval(()=>{},1000)'] } });
  const sessions = [id];
  await new Promise(resolve => setTimeout(resolve, 300));
  for (const id of sessions) assert.equal((await f.request(`/api/stdio/${id}`)).status, 404);
});

test('stdio retains bounded output and signals truncation', async t => {
  const f = await fixture(t);
  const { json: { id } } = await f.request('/api/stdio', { method: 'POST', data: { command: process.execPath, args: ['-e', "process.stdout.write('x'.repeat(2*1024*1024))"] } });
  const result = (await untilOutput(f.request, id)).json;
  assert.equal(result.truncated, true);
  assert.ok(result.events.reduce((sum, e) => sum + e.data.length, 0) <= 1024 * 1024);
});

test('WebSocket upgrades are rejected', async t => {
  const f = await fixture(t);
  const result = await new Promise((resolve, reject) => {
    const socket = net.connect(f.port, '127.0.0.1', () => socket.write(`GET /api/stdio HTTP/1.1\r\nHost: 127.0.0.1:${f.port}\r\nOrigin: ${f.origin}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n`));
    let response = '';
    socket.on('data', data => { response += data; });
    socket.on('end', () => resolve(response)); socket.on('error', reject);
  });
  assert.match(result, /^HTTP\/1.1 403/);
});

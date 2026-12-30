import * as fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import { createAppsServer } from '../../packages/cross-apps/server.mjs';

export async function fixture(t, options = {}) {
  const home = await fs.mkdtemp(path.join(os.tmpdir(), 'cross-apps-'));
  const apps = path.join(home, '.cross/apps');
  for (const [alias, permissions] of Object.entries({ files: { files: { root: 'Documents' }, stdio: true }, other: { stdio: true }, viewer: {} })) {
    const dir = path.join(apps, alias);
    await fs.mkdir(dir, { recursive: true });
    await fs.writeFile(path.join(dir, 'cross-app.json'), JSON.stringify({ alias, permissions }));
    await fs.writeFile(path.join(dir, 'index.html'), `<html>${alias}</html>`);
    await fs.writeFile(path.join(dir, 'app.js'), `console.log('${alias}')`);
  }
  await fs.mkdir(path.join(home, 'Documents'));
  await fs.writeFile(path.join(home, 'Documents/hello.txt'), 'hello');
  await fs.writeFile(path.join(home, 'outside.txt'), 'outside');
  const server = createAppsServer({ home, port: 0, ...options });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const port = server.address().port;
  const origin = `http://files.localhost:${port}`;
  function request(url, { method = 'GET', headers = {}, data, raw } = {}) {
    return new Promise((resolve, reject) => {
      const request = http.request({ host: '127.0.0.1', port, path: url, method, headers: raw || { Host: `127.0.0.1:${port}`, Origin: origin, ...(data !== undefined ? { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(JSON.stringify(data)) } : {}), ...headers } }, response => {
        const chunks = [];
        response.on('data', chunk => chunks.push(chunk));
        response.on('end', () => {
          const text = Buffer.concat(chunks).toString();
          let json; try { json = JSON.parse(text); } catch { /* static content */ }
          resolve({ status: response.statusCode, headers: response.headers, text, json });
        });
      });
      request.on('error', reject);
      request.end(data === undefined ? undefined : JSON.stringify(data));
    });
  }
  t.after(async () => {
    await new Promise(resolve => { server.close(resolve); server.closeAllConnections(); });
    await fs.rm(home, { recursive: true, force: true });
  });
  return { home, apps, server, port, origin, request };
}
export async function untilOutput(request, id, predicate = result => !result.running) {
  for (let i = 0; i < 100; i++) {
    const result = await request(`/api/stdio/${id}`);
    if (result.status !== 200 || predicate(result.json)) return result;
    await new Promise(resolve => setTimeout(resolve, 20));
  }
  throw new Error('Stdio session did not reach the expected state');
}

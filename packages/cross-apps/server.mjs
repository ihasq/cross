import http from 'node:http';
import { constants } from 'node:fs';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { pipeline } from 'node:stream/promises';

export const PORT = 32221;
export const ALIAS = /^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/;
const MAX_BODY = 1024 * 1024;
const MAX_BINARY = 128 * 1024 * 1024;
const MAX_OUTPUT = 1024 * 1024;
const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.mjs': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.json': 'application/json', '.webmanifest': 'application/manifest+json', '.svg': 'image/svg+xml', '.png': 'image/png', '.ico': 'image/x-icon', '.jpg': 'image/jpeg', '.woff2': 'font/woff2', '.txt': 'text/plain; charset=utf-8' };

class HttpError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}
function check(condition, status, message) {
  if (!condition) throw new HttpError(status, message);
}
function relativeParts(value) {
  check(typeof value === 'string' && !value.includes('\0') && !value.includes('\\') && !path.isAbsolute(value), 400, 'Expected a relative path');
  const parts = value.split('/').filter(Boolean);
  check(parts.every(p => p !== '..' && !p.startsWith('.')), 403, 'Hidden paths and traversal are forbidden');
  return parts;
}
// Reject symlink components, including the root. Files opened below also use
// O_NOFOLLOW. Local programs with this Unix user's rights remain trusted.
export async function safePath(root, value, { missingLeaf = false } = {}) {
  const parts = relativeParts(value);
  let current = path.parse(path.resolve(root)).root;
  const all = [...path.resolve(root).slice(current.length).split('/').filter(Boolean), ...parts];
  for (let i = 0; i < all.length; i++) {
    current = path.join(current, all[i]);
    let stat;
    try { stat = await fs.lstat(current); }
    catch (error) {
      if (error.code === 'ENOENT' && missingLeaf && i === all.length - 1) return current;
      throw error;
    }
    check(!stat.isSymbolicLink(), 403, 'Symlinks are forbidden');
    if (i < all.length - 1) check(stat.isDirectory(), 400, 'Parent is not a directory');
  }
  return current;
}
async function readRegular(file, max = MAX_BODY) {
  const handle = await fs.open(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const stat = await handle.stat();
    check(stat.isFile(), 400, 'Expected a regular file');
    check(stat.size <= max, 413, 'File is too large');
    const chunks = [];
    let size = 0;
    for (;;) {
      const buffer = Buffer.alloc(Math.min(64 * 1024, max - size + 1));
      const { bytesRead } = await handle.read(buffer);
      if (!bytesRead) break;
      size += bytesRead;
      check(size <= max, 413, 'File is too large');
      chunks.push(buffer.subarray(0, bytesRead));
    }
    return Buffer.concat(chunks);
  } finally { await handle.close(); }
}

async function listEntries(directory, details) {
  const entries = await fs.readdir(directory, { withFileTypes: true });
  const visible = entries.filter(entry => !entry.name.startsWith('.') && !entry.isSymbolicLink());
  const result = [];
  for (const entry of visible) {
    const type = entry.isDirectory() ? 'directory' : entry.isFile() ? 'file' : 'other';
    if (!details) {
      result.push({ name: entry.name, type });
      continue;
    }
    if (type === 'other' || entry.name.includes('\\')) continue;
    const stat = await fs.lstat(path.join(directory, entry.name)).catch(error => {
      if (error.code !== 'ENOENT') throw error;
    });
    if (!stat) continue;
    if (!stat.isFile() && !stat.isDirectory()) continue;
    result.push({ name: entry.name, type: stat.isFile() ? 'file' : 'directory', size: stat.isFile() ? stat.size : null, modified: stat.mtimeMs });
  }
  return result;
}

async function download(file, res) {
  const handle = await fs.open(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const stat = await handle.stat();
    check(stat.isFile(), 400, 'Expected a regular file');
    check(stat.size <= MAX_BINARY, 413, 'File is too large');
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Content-Disposition': 'attachment',
      'Content-Length': stat.size
    });
    if (stat.size) await pipeline(handle.createReadStream({ end: stat.size - 1, autoClose: false }), res);
    else res.end();
  } finally { await handle.close(); }
}

async function saveFile(root, name, data, upload) {
  const file = await safePath(root, name, { missingLeaf: true });
  const existing = await fs.lstat(file).catch(error => {
    if (error.code !== 'ENOENT') throw error;
  });
  check(!existing || existing.isFile(), 400, 'Expected a regular file');
  if (upload || data.createOnly) check(!existing, 409, 'Destination already exists');
  if (data?.modified !== undefined) check(existing?.mtimeMs === data.modified, 409, 'File changed on disk');
  const temp = path.join(path.dirname(file), `.cross-write-${randomUUID()}`);
  const handle = await fs.open(temp, 'wx', 0o600);
  try {
    try {
      if (upload) {
        let size = 0;
        for await (const chunk of upload) {
          size += chunk.length;
          check(size <= MAX_BINARY, 413, 'File is too large');
          await handle.writeFile(chunk);
        }
      } else await handle.writeFile(data.content);
    } finally { await handle.close(); }
    if (upload || data.createOnly) {
      // A hard link publishes the completed file only if the name is still free.
      await fs.link(temp, file);
    } else {
      await fs.rename(temp, file);
    }
  } finally { await fs.rm(temp, { force: true }); }
}

async function checkTree(file) {
  const stat = await fs.lstat(file);
  check(stat.isFile() || stat.isDirectory(), 403, 'Only regular files and directories are allowed');
  if (stat.isDirectory()) {
    for (const name of await fs.readdir(file)) {
      relativeParts(name);
      await checkTree(path.join(file, name));
    }
  }
}

async function changeEntry(root, method, data) {
  check(relativeParts(data.path).length, 400, 'A file path is required');
  const source = await safePath(root, data.path);
  const stat = await fs.lstat(source);
  check(stat.isFile() || stat.isDirectory(), 400, 'Expected a file or directory');
  if (method === 'DELETE') {
    if (stat.isDirectory()) await fs.rmdir(source);
    else await fs.unlink(source);
    return;
  }
  check(data.operation === 'copy' || data.operation === 'move', 400, 'Unknown file operation');
  check(relativeParts(data.destination).length, 400, 'A destination is required');
  const destination = await safePath(root, data.destination, { missingLeaf: true });
  check(!destination.startsWith(source + path.sep), 409, 'Cannot place a directory inside itself');
  await checkTree(source);
  if (data.operation === 'copy' && stat.isFile()) {
    await fs.copyFile(source, destination, constants.COPYFILE_EXCL);
    return;
  }
  const existing = await fs.lstat(destination).catch(error => {
    if (error.code !== 'ENOENT') throw error;
  });
  check(!existing, 409, 'Destination already exists');
  if (data.operation === 'move') return fs.rename(source, destination);
  const stage = await fs.mkdtemp(path.join(path.dirname(destination), '.cross-copy-'));
  try {
    const copy = path.join(stage, 'copy');
    await fs.cp(source, copy, { recursive: true, force: false, errorOnExist: true });
    await fs.rename(copy, destination);
  } finally { await fs.rm(stage, { recursive: true, force: true }); }
}
export async function loadApp(appsRoot, alias) {
  check(ALIAS.test(alias) && alias.length <= 63, 403, 'Invalid app alias');
  const directory = await safePath(appsRoot, alias);
  const manifest = JSON.parse(await readRegular(await safePath(directory, 'cross-app.json'), 64 * 1024));
  check(manifest.alias === alias, 403, 'App alias does not match its installation');
  check(manifest.permissions && typeof manifest.permissions === 'object', 403, 'App permissions are required');
  return { directory, manifest, alias };
}
function json(res, status, value) {
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(value));
}
async function body(req) {
  check(/^application\/json(?:\s*;\s*charset=utf-8)?$/i.test(req.headers['content-type'] || ''), 415, 'Use application/json');
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    check(size <= MAX_BODY, 413, 'Request body is too large');
    chunks.push(chunk);
  }
  let value;
  try { value = JSON.parse(Buffer.concat(chunks).toString('utf8')); }
  catch { throw new HttpError(400, 'Invalid JSON'); }
  check(value && typeof value === 'object' && !Array.isArray(value), 400, 'Expected a JSON object');
  return value;
}
function onceHeader(req, name) {
  check(req.rawHeaders.filter((v, i) => i % 2 === 0 && v.toLowerCase() === name).length === 1, 403, `Exactly one ${name} header is required`);
  return req.headers[name];
}

export function createAppsServer({ home, appsRoot = path.join(home, '.cross/apps'), port = PORT, sessionTimeout = 5 * 60_000 } = {}) {
  check(typeof home === 'string' && path.isAbsolute(home), 500, 'An absolute home directory is required');
  const sessions = new Map();
  // Keep collision checks and publication together across concurrent requests.
  let mutations = Promise.resolve();
  async function mutate(operation) {
    const result = mutations.then(operation);
    mutations = result.catch(() => {});
    return result;
  }
  function terminate(session) {
    if (!session.running) return;
    try { process.kill(-session.child.pid, 'SIGKILL'); } catch { /* already exited */ }
  }
  function event(session, value) {
    const entry = { seq: ++session.seq, ...value };
    session.events.push(entry);
    session.bytes += Buffer.byteLength(JSON.stringify(entry));
    while (session.bytes > MAX_OUTPUT && session.events.length > 1) {
      session.bytes -= Buffer.byteLength(JSON.stringify(session.events.shift()));
    }
  }
  async function fileRoot(app) {
    const permission = app.manifest.permissions.files;
    check(permission && typeof permission.root === 'string', 403, 'File access is not permitted');
    // '.' explicitly grants the user's HOME, including ordinary visible files.
    const root = permission.root === '.' ? home : await safePath(home, permission.root);
    return safePath(root, '');
  }
  async function api(req, res, url) {
    const activePort = server.address()?.port || port;
    check(onceHeader(req, 'host') === `127.0.0.1:${activePort}`, 403, 'API Host is forbidden');
    const origin = onceHeader(req, 'origin');
    const match = /^http:\/\/([a-z][a-z0-9-]{0,62})\.localhost:(\d+)$/.exec(origin);
    check(match && origin === `http://${match[1]}.localhost:${activePort}`, 403, 'Origin is forbidden');
    check(!req.headers['sec-fetch-mode'] || req.headers['sec-fetch-mode'] === 'cors', 403, 'Use CORS fetch');
    check(!req.headers['sec-fetch-dest'] || req.headers['sec-fetch-dest'] === 'empty', 403, 'Fetch destination is forbidden');
    let app;
    try { app = await loadApp(appsRoot, match[1]); }
    catch (error) { if (error.code === 'ENOENT') throw new HttpError(403, 'Origin app is not installed'); throw error; }
    res.setHeader('Access-Control-Allow-Origin', origin);
    res.setHeader('Vary', 'Origin');
    if (req.method === 'OPTIONS') {
      check(['GET', 'POST', 'PUT', 'DELETE'].includes(req.headers['access-control-request-method']), 403, 'Method is forbidden');
      const headers = (req.headers['access-control-request-headers'] || '').toLowerCase().split(',').map(h => h.trim()).filter(Boolean);
      check(headers.every(h => h === 'content-type'), 403, 'Header is forbidden');
      res.setHeader('Access-Control-Allow-Methods', 'GET, POST, PUT, DELETE');
      res.setHeader('Access-Control-Allow-Headers', 'Content-Type');
      // Chromium versions which apply Private Network Access preflights.
      if (req.headers['access-control-request-private-network'] === 'true') res.setHeader('Access-Control-Allow-Private-Network', 'true');
      res.writeHead(204); res.end(); return;
    }
    if (url.pathname === '/api' && req.method === 'GET') {
      json(res, 200, { alias: app.alias, permissions: app.manifest.permissions, version: 1 }); return;
    }
    if (url.pathname === '/api/files' && ['GET', 'PUT', 'POST', 'DELETE'].includes(req.method)) {
      const root = await fileRoot(app);
      const name = url.searchParams.get('path') ?? '';
      const binary = url.searchParams.get('binary') === '1';
      if (req.method === 'GET') {
        const file = await safePath(root, name);
        const stat = await fs.lstat(file);
        if (binary) return download(file, res);
        if (stat.isDirectory()) {
          const entries = await listEntries(file, url.searchParams.get('details') === '1');
          json(res, 200, { entries });
        } else {
          const bytes = await readRegular(file);
          let content;
          try { content = new TextDecoder('utf-8', { fatal: true }).decode(bytes); }
          catch { throw new HttpError(400, 'Only UTF-8 text files are supported'); }
          check(!content.includes('\0'), 400, 'Binary files are not supported');
          json(res, 200, { content });
        }
        return;
      }
      if (req.method === 'PUT') {
        check(relativeParts(name).length > 0, 400, 'A file path is required');
        if (binary) {
          check(req.headers['content-type'] === 'application/octet-stream', 415, 'Use application/octet-stream');
          check(Number(req.headers['content-length'] ?? 0) <= MAX_BINARY, 413, 'File is too large');
          await mutate(() => saveFile(root, name, null, req));
        } else {
          const data = await body(req);
          check(typeof data.content === 'string' && Buffer.byteLength(data.content) <= MAX_BODY, 400, 'Expected UTF-8 content');
          check(data.createOnly === undefined || typeof data.createOnly === 'boolean', 400, 'Invalid createOnly');
          check(data.modified === undefined || Number.isFinite(data.modified), 400, 'Invalid modified time');
          await mutate(() => saveFile(root, name, data));
        }
      } else {
        const data = await body(req);
        await mutate(() => changeEntry(root, req.method, data));
      }
      json(res, 200, { ok: true });
      return;
    }
    if (url.pathname === '/api/directories' && req.method === 'POST') {
      const root = await fileRoot(app);
      const data = await body(req);
      check(relativeParts(data.path).length > 0, 400, 'A directory path is required');
      await mutate(async () => fs.mkdir(await safePath(root, data.path, { missingLeaf: true }), { mode: 0o700 }));
      json(res, 201, { ok: true }); return;
    }
    if (url.pathname === '/api/stdio' || url.pathname.startsWith('/api/stdio/')) {
      check(app.manifest.permissions.stdio === true, 403, 'Stdio access is not permitted');
      if (url.pathname === '/api/stdio' && req.method === 'POST') {
        const data = await body(req);
        check(typeof data.command === 'string' && data.command.length > 0 && !data.command.includes('\0'), 400, 'A command is required');
        check(data.args === undefined || (Array.isArray(data.args) && data.args.length <= 256 && data.args.every(v => typeof v === 'string' && !v.includes('\0'))), 400, 'Invalid command arguments');
        check(sessions.size < 64 && [...sessions.values()].filter(s => s.alias === app.alias).length < 8, 429, 'Too many stdio sessions');
        const cwd = await safePath(home, data.cwd ?? '');
        check((await fs.stat(cwd)).isDirectory(), 400, 'cwd must be a directory');
        const child = spawn(data.command, data.args || [], { cwd, env: { ...process.env, HOME: home }, shell: false, detached: true, stdio: ['pipe', 'pipe', 'pipe'] });
        const session = { child, alias: app.alias, running: true, events: [], seq: 0, bytes: 0, touched: Date.now(), created: Date.now(), exitCode: null, signal: null };
        const id = randomUUID();
        sessions.set(id, session);
        child.stdin.on('error', () => {});
        for (const stream of ['stdout', 'stderr']) {
          child[stream].setEncoding('utf8');
          child[stream].on('data', data => event(session, { stream, data }));
        }
        child.on('error', error => event(session, { stream: 'stderr', data: error.message }));
        child.on('close', (exitCode, signal) => {
          session.running = false; session.exitCode = exitCode; session.signal = signal;
          // Kill descendants which closed their pipes but survived their parent.
          try { process.kill(-child.pid, 'SIGKILL'); } catch { /* gone */ }
        });
        json(res, 201, { id }); return;
      }
      const match = /^\/api\/stdio\/([0-9a-f-]{36})(\/stdin)?$/.exec(url.pathname);
      check(match, 404, 'Unknown stdio endpoint');
      const session = sessions.get(match[1]);
      check(session && session.alias === app.alias, 404, 'Unknown stdio session');
      session.touched = Date.now();
      if (!match[2] && req.method === 'GET') {
        const after = Number(url.searchParams.get('after') ?? 0);
        check(Number.isSafeInteger(after) && after >= 0 && after <= session.seq, 400, 'Invalid output cursor');
        json(res, 200, { events: session.events.filter(e => e.seq > after), next: session.seq, truncated: !!session.events.length && after < session.events[0].seq - 1, running: session.running, exitCode: session.exitCode, signal: session.signal }); return;
      }
      if (match[2] && req.method === 'POST') {
        const data = await body(req);
        check(session.running && !session.child.stdin.destroyed && !session.child.stdin.writableEnded, 409, 'Stdin is closed');
        check(typeof data.data === 'string' && (data.end === undefined || typeof data.end === 'boolean'), 400, 'Expected stdin data');
        check(session.child.stdin.writableLength < MAX_BODY, 429, 'Stdin buffer is full');
        session.child.stdin.write(data.data);
        if (data.end) session.child.stdin.end();
        json(res, 200, { ok: true }); return;
      }
      if (!match[2] && req.method === 'DELETE') {
        await body(req);
        terminate(session); sessions.delete(match[1]);
        json(res, 200, { ok: true }); return;
      }
    }
    throw new HttpError(404, 'Unknown API endpoint');
  }
  const server = http.createServer({ maxHeaderSize: 16 * 1024, requestTimeout: 15_000, headersTimeout: 10_000 }, async (req, res) => {
    const activePort = server.address()?.port || port;
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('Referrer-Policy', 'no-referrer');
    try {
      check(req.socket.remoteAddress === '127.0.0.1', 403, 'Loopback connections only');
      check(req.url.startsWith('/') && !req.url.startsWith('//'), 400, 'Use an origin-form request target');
      const url = new URL(req.url, `http://127.0.0.1:${activePort}`);
      const decoded = decodeURIComponent(req.url.split('?')[0]);
      check(!decoded.includes('\\') && !decoded.includes('\0') && !decoded.split('/').includes('..'), 403, 'Traversal is forbidden');
      if (url.pathname === '/api' || url.pathname.startsWith('/api/')) { await api(req, res, url); return; }
      check(['GET', 'HEAD'].includes(req.method), 405, 'Method is forbidden');
      const host = onceHeader(req, 'host');
      const match = /^([a-z][a-z0-9-]{0,62})\.localhost:(\d+)$/.exec(host);
      check(match && host === `${match[1]}.localhost:${activePort}`, 403, 'App Host is forbidden');
      check(!req.headers.origin || req.headers.origin === `http://${host}`, 403, 'Origin is forbidden');
      check(!req.headers['sec-fetch-site'] || req.headers['sec-fetch-site'] !== 'cross-site' || req.headers['sec-fetch-mode'] === 'navigate', 403, 'Cross-site embedding is forbidden');
      const app = await loadApp(appsRoot, match[1]);
      let name = decodeURIComponent(url.pathname).replace(/^\//, '') || 'index.html';
      let file;
      try { file = await safePath(app.directory, name); }
      catch (error) {
        if (error.code !== 'ENOENT' || path.extname(name) || !req.headers.accept?.includes('text/html')) throw error;
        name = 'index.html'; file = await safePath(app.directory, name);
      }
      const data = await readRegular(file, 32 * 1024 * 1024);
      res.setHeader('Content-Security-Policy', `default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self' http://127.0.0.1:${activePort}; object-src 'none'; base-uri 'self'; frame-ancestors 'none'; form-action 'none'`);
      res.setHeader('X-Frame-Options', 'DENY');
      res.setHeader('Cross-Origin-Opener-Policy', 'same-origin');
      res.setHeader('Cross-Origin-Resource-Policy', 'same-origin');
      res.setHeader('Content-Type', MIME[path.extname(name)] || 'application/octet-stream');
      res.writeHead(200, { 'Content-Length': data.length });
      res.end(req.method === 'HEAD' ? undefined : data);
    } catch (error) {
      const status = error.status || ({ ENOENT: 404, ENOTDIR: 404, EEXIST: 409, ENOTEMPTY: 409, EXDEV: 409, ENAMETOOLONG: 400, EACCES: 403, ELOOP: 403 }[error.code]) || (error instanceof SyntaxError || error instanceof URIError ? 400 : 500);
      if (!res.headersSent) json(res, status, { error: status === 500 ? 'Internal server error' : error.message });
      else res.destroy();
    }
  });
  // Node's default upgrade rejection has no application authorization handler.
  server.on('upgrade', (_req, socket) => { socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n'); });
  const reap = setInterval(() => {
    for (const [id, session] of sessions) {
      if (Date.now() - session.touched > sessionTimeout || Date.now() - session.created > 60 * 60_000) {
        terminate(session); sessions.delete(id);
      }
    }
  }, Math.min(1000, sessionTimeout));
  reap.unref();
  server.on('close', () => { clearInterval(reap); for (const s of sessions.values()) terminate(s); sessions.clear(); });
  return server;
}

import * as fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { randomUUID, createHash } from 'node:crypto';
import { pwaAssets } from './pwa.mjs';

const aliasPattern = /^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/;
export function validateOptions(options) {
  if (!options || !aliasPattern.test(options.alias) || options.alias.length > 63) throw new Error('Cross alias must be a lowercase DNS label beginning with a letter');
  const permissions = options.permissions ?? {};
  if (permissions.stdio !== undefined && typeof permissions.stdio !== 'boolean') throw new Error('permissions.stdio must be a boolean');
  if (permissions.files !== undefined && permissions.files !== false) {
    const root = permissions.files?.root;
    if (typeof root !== 'string' || !root || (root !== '.' && (path.isAbsolute(root) || root.includes('\\') || root.includes('\0') || root.split('/').some(p => !p || p.startsWith('.'))))) throw new Error('permissions.files.root must be a visible path relative to HOME, or "."');
  }
  if (Object.keys(permissions).some(key => !['files', 'stdio'].includes(key))) throw new Error('Unknown Cross permission');
  return { ...options, permissions };
}

export async function deployApp(source, appsDir, alias) {
  if (!aliasPattern.test(alias) || alias.length > 63) throw new Error('Invalid app alias');
  source = path.resolve(source);
  appsDir = path.resolve(appsDir);
  const target = path.join(appsDir, alias);
  if (source === appsDir || source.startsWith(`${appsDir}${path.sep}`) || appsDir.startsWith(`${source}${path.sep}`)) throw new Error('Build output and app installation must be separate directories');
  await fs.mkdir(appsDir, { recursive: true, mode: 0o700 });
  if ((await fs.lstat(appsDir)).isSymbolicLink()) throw new Error('App directory must not be a symlink');
  const lock = path.join(appsDir, `.lock-${alias}`);
  await fs.mkdir(lock, { mode: 0o700 });
  const staging = path.join(appsDir, `.stage-${alias}-${randomUUID()}`);
  const previous = path.join(appsDir, `.previous-${alias}-${randomUUID()}`);
  let moved = false;
  try {
    let stat;
    try { stat = await fs.lstat(target); }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
    if (stat) {
      if (!stat.isDirectory() || stat.isSymbolicLink()) throw new Error('Refusing to replace a non-directory or symlink app');
      const manifest = JSON.parse(await fs.readFile(path.join(target, 'cross-app.json'), 'utf8'));
      if (manifest.alias !== alias) throw new Error('Refusing to replace an unmanaged app directory');
    }
    await fs.cp(source, staging, { recursive: true, dereference: false, filter: async entry => {
      if ((await fs.lstat(entry)).isSymbolicLink()) throw new Error('App bundles may not contain symlinks');
      return true;
    } });
    const manifest = JSON.parse(await fs.readFile(path.join(staging, 'cross-app.json'), 'utf8'));
    if (manifest.alias !== alias) throw new Error('Build manifest alias mismatch');
    try { await fs.rename(target, previous); moved = true; }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
    try { await fs.rename(staging, target); }
    catch (error) { if (moved) { await fs.rename(previous, target); moved = false; } throw error; }
    if (moved) await fs.rm(previous, { recursive: true, force: true });
  } finally {
    await fs.rm(staging, { recursive: true, force: true });
    await fs.rm(lock, { recursive: true, force: true });
  }
}

export default function cross(options) {
  const config = validateOptions(options);
  let resolved;
  return {
    name: 'vite-plugin-cross',
    enforce: 'post',
    apply: 'build',
    config() { return { base: '/' }; },
    configResolved(value) {
      resolved = value;
      if (value.base !== '/' || value.build.ssr || value.build.lib) throw new Error('Cross Apps require a client HTML build with base "/"');
    },
    transformIndexHtml: {
      order: 'post',
      handler() { return [
        { tag: 'link', attrs: { rel: 'manifest', href: '/manifest.webmanifest' }, injectTo: 'head' },
        { tag: 'meta', attrs: { name: 'theme-color', content: config.themeColor || '#193042' }, injectTo: 'head' },
        { tag: 'script', attrs: { src: '/cross-register.js', defer: true }, injectTo: 'head' }
      ]; }
    },
    generateBundle(_options, bundle) {
      if (!bundle['index.html']) throw new Error('Cross Apps require an index.html entry');
      const hash = createHash('sha256');
      for (const name of Object.keys(bundle).sort()) {
        hash.update(name); hash.update(bundle[name].type === 'asset' ? bundle[name].source : bundle[name].code);
      }
      hash.update(JSON.stringify(config));
      const assets = pwaAssets(config, Object.keys(bundle), hash.digest('hex').slice(0, 16));
      for (const [fileName, source] of Object.entries(assets)) {
        if (bundle[fileName]) throw new Error(`Reserved Cross asset: ${fileName}`);
        this.emitFile({ type: 'asset', fileName, source });
      }
    },
    async writeBundle(output) {
      if (config.deploy === false) return;
      const source = output.dir || path.resolve(resolved.root, resolved.build.outDir);
      await deployApp(source, config.appsDir || path.join(os.homedir(), '.cross/apps'), config.alias);
      resolved.logger.info(`Cross App installed: http://${config.alias}.localhost:32221`);
    }
  };
}

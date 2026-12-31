#!/usr/bin/env node
import * as fs from 'node:fs/promises';
import { lstatSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createAppsServer, PORT, ALIAS } from './server.mjs';

const location = path.dirname(fileURLToPath(import.meta.url));
const home = await fs.realpath(os.homedir());
const state = path.join(home, '.cross');
const appsRoot = path.join(state, 'apps');
const command = process.argv[2] || 'help';
try {
  if (command === 'setup') {
    await fs.mkdir(appsRoot, { recursive: true, mode: 0o700 });
    await fs.mkdir(path.join(state, 'run'), { recursive: true, mode: 0o700 });
    try { await fs.copyFile(path.join(location, 'AGENTS.md'), path.join(state, 'AGENTS.md'), fs.constants.COPYFILE_EXCL); }
    catch (error) { if (error.code !== 'EEXIST') throw error; }
    const bundled = path.join(location, 'files');
    const installed = path.join(appsRoot, 'files');
    let hasFiles = Boolean(lstatSync(installed, { throwIfNoEntry: false }));
    if (!hasFiles && lstatSync(bundled, { throwIfNoEntry: false })) {
      await fs.cp(bundled, installed, { recursive: true, errorOnExist: true, force: false });
      hasFiles = true;
    }
    console.log(`Cross Apps: ${appsRoot}`);
    if (hasFiles) console.log(`Files: http://files.localhost:${PORT}`);
  } else if (command === 'serve') {
    if (process.getuid?.() === 0) throw new Error('Run Cross Apps as chronos, not root');
    await fs.mkdir(path.join(state, 'run'), { recursive: true, mode: 0o700 });
    const server = createAppsServer({ home, appsRoot });
    await new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(PORT, '127.0.0.1', resolve);
    });
    const pidFile = path.join(state, 'run/apps.pid');
    await fs.writeFile(pidFile, `${process.pid}\n`, { mode: 0o600 });
    console.log(`Cross Apps listening on 127.0.0.1:${PORT} (${appsRoot})`);
    let stopping = false;
    const stop = async () => {
      if (stopping) return;
      stopping = true;
      server.close(); server.closeAllConnections();
      await fs.rm(pidFile, { force: true });
    };
    process.on('SIGTERM', stop); process.on('SIGINT', stop);
  } else if (command === 'create') {
    const alias = process.argv[3];
    if (!alias || !ALIAS.test(alias) || alias.length > 63) throw new Error('Usage: cross-apps create <lowercase-alias> [directory]');
    const target = path.resolve(process.argv[4] || alias);
    await fs.mkdir(target); // Never overwrite an existing project.
    await fs.copyFile(path.join(location, 'AGENTS.md'), path.join(target, 'AGENTS.md'));
    await fs.writeFile(path.join(target, 'package.json'), JSON.stringify({ name: alias, private: true, type: 'module', scripts: { build: 'vite build', dev: 'vite' }, devDependencies: { vite: '^7.3.1', 'vite-plugin-cross': 'file:/usr/local/lib/vite-plugin-cross' } }, null, 2) + '\n');
    await fs.writeFile(path.join(target, '.npmrc'), 'install-links=true\n');
    await fs.writeFile(path.join(target, 'vite.config.js'), `import { defineConfig } from 'vite';\nimport cross from 'vite-plugin-cross';\nexport default defineConfig({ plugins: [cross({ alias: ${JSON.stringify(alias)}, permissions: {} })] });\n`);
    await fs.writeFile(path.join(target, 'index.html'), `<!doctype html><html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${alias}</title></head><body><h1>${alias}</h1><p>Cross App</p><script type="module" src="/src/main.js"></script></body></html>\n`);
    await fs.mkdir(path.join(target, 'src'));
    await fs.writeFile(path.join(target, 'src/main.js'), `import { cross } from 'vite-plugin-cross/client';\nconsole.log(await cross.info());\n`);
    console.log(`Created ${target}\nRun npm install && npm run build in that directory.\nOpen http://${alias}.localhost:${PORT}`);
  } else if (command === 'list') {
    for (const entry of await fs.readdir(appsRoot, { withFileTypes: true })) {
      if (entry.isDirectory() && ALIAS.test(entry.name)) console.log(`${entry.name}\thttp://${entry.name}.localhost:${PORT}`);
    }
  } else if (command === 'help' || command === '--help' || command === '-h') {
    console.log('Usage: cross-apps {create ALIAS [DIRECTORY]|list|serve|setup}\nCross starts the loopback Apps daemon automatically. App builds install into ~/.cross/apps/<alias>.');
  } else throw new Error(`Unknown command: ${command}`);
} catch (error) {
  console.error(`cross-apps: ${error.message}`);
  process.exitCode = 1;
}

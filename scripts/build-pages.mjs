import { createHash } from 'node:crypto';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { build } from 'vite';
import { renderInstaller } from './embed-apps.mjs';

if (process.env.CF_PAGES !== '1') {
  console.log('Skipping Cross Files production build outside Cloudflare Pages.');
  process.exit(0);
}

const root = path.resolve(import.meta.dirname, '..');
const bundle = path.join(root, 'dist/files');
const pages = path.join(root, '.pages');
await build({ root: path.join(root, 'examples/files') });

// Publish the same PWA that the standalone installer installs offline.
const installer = await renderInstaller(bundle);
const checksum = createHash('sha256').update(installer).digest('hex');
await fs.rm(pages, { recursive: true, force: true });
await fs.mkdir(pages);
await fs.cp(bundle, path.join(pages, 'dist/files'), { recursive: true });
await fs.writeFile(path.join(pages, 'cross.sh'), installer);
await fs.writeFile(path.join(pages, 'SHA256SUMS'), `${checksum}  cross.sh\n`);

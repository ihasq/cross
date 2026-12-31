#!/usr/bin/env node
// Keep the release installer self-contained; source files are authoritative.
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const installer = path.join(root, 'cross.sh');

export async function renderInstaller(filesBundle) {
  const files = new Map();
  for (const [folder, destination, names] of [
    ['packages/cross-apps', '/usr/local/lib/cross-apps', ['server.mjs', 'cli.mjs', 'package.json', 'AGENTS.md']],
    ['packages/vite-plugin-cross', '/usr/local/lib/vite-plugin-cross', ['index.mjs', 'index.d.ts', 'client.mjs', 'client.d.ts', 'pwa.mjs', 'package.json', 'README.md']]
  ]) {
    for (const name of names) files.set(`${destination}/${name}`, await fs.readFile(path.join(root, folder, name)));
  }
  if (filesBundle) {
    for (const name of (await fs.readdir(filesBundle, { recursive: true })).sort()) {
      const source = path.join(filesBundle, name);
      const stat = await fs.lstat(source);
      if (stat.isDirectory()) continue;
      if (!stat.isFile() || !/^[a-zA-Z0-9_./-]+$/.test(name)) throw new Error(`Invalid Files asset: ${name}`);
      files.set(`/usr/local/lib/cross-apps/files/${name}`, await fs.readFile(source));
    }
  }

  const lines = [
    '# BEGIN GENERATED CROSS APPS (scripts/embed-apps.mjs)',
    'configure_cross_apps() {',
    '  if (( ! INSTALL_CROSS_APPS )); then',
    '    info "Cross Apps not selected; removing runtime and SDK (preserving ~/.cross)"',
    '    sudo rm -f "$CROSS_ROOT/etc/cross-apps-enabled" "$CROSS_ROOT/usr/local/bin/cross-apps"',
    '    sudo rm -rf -- "$CROSS_ROOT/usr/local/lib/cross-apps" "$CROSS_ROOT/usr/local/lib/vite-plugin-cross"',
    '    rm -f "$CROSS_BIN/cross-apps"',
    '    return 0',
    '  fi',
    '  info "Installing Cross Apps and vite-plugin-cross"',
    '  sudo mkdir -p "$CROSS_ROOT/etc" "$CROSS_ROOT/usr/local/bin"',
    '  sudo rm -rf -- "$CROSS_ROOT/usr/local/lib/cross-apps/files"'
  ];
  const directories = new Set([...files.keys()].map(file => path.posix.dirname(file)));
  for (const directory of directories) {
    lines.push(`  sudo mkdir -p "$CROSS_ROOT${directory}"`);
  }
  for (const [file, data] of files) {
    lines.push(`  base64 -d <<'CROSS_APPS_ASSET' | sudo tee "$CROSS_ROOT${file}" >/dev/null`);
    lines.push(...data.toString('base64').match(/.{1,100}/g));
    lines.push('CROSS_APPS_ASSET');
  }
  lines.push(
    '  sudo chown -R root:root "$CROSS_ROOT/usr/local/lib/cross-apps" "$CROSS_ROOT/usr/local/lib/vite-plugin-cross"',
    '  sudo chmod -R u=rwX,go=rX "$CROSS_ROOT/usr/local/lib/cross-apps" "$CROSS_ROOT/usr/local/lib/vite-plugin-cross"',
    '  printf \'#!/bin/sh\\nexec /usr/bin/node /usr/local/lib/cross-apps/cli.mjs "$@"\\n\' | sudo tee "$CROSS_ROOT/usr/local/bin/cross-apps" >/dev/null',
    '  sudo chown root:root "$CROSS_ROOT/usr/local/bin/cross-apps"',
    '  sudo chmod 0755 "$CROSS_ROOT/usr/local/bin/cross-apps"',
    '  printf \'%s\\n\' "Cross Apps enabled" | sudo tee "$CROSS_ROOT/etc/cross-apps-enabled" >/dev/null',
    '  sudo chown root:root "$CROSS_ROOT/etc/cross-apps-enabled"',
    '  sudo chmod 0644 "$CROSS_ROOT/etc/cross-apps-enabled"',
    '}',
    '# END GENERATED CROSS APPS'
  );
  const original = await fs.readFile(installer, 'utf8');
  const block = lines.join('\n') + '\n';
  const begin = '# BEGIN GENERATED CROSS APPS (scripts/embed-apps.mjs)';
  const end = '# END GENERATED CROSS APPS\n';
  return original.includes(begin)
    ? original.slice(0, original.indexOf(begin)) + block + original.slice(original.indexOf(end) + end.length)
    : original.replace('write_ssh_service() {', block + '\nwrite_ssh_service() {');
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const output = await renderInstaller();
  if (process.argv.includes('--check')) {
    if (output !== await fs.readFile(installer, 'utf8')) {
      console.error('Embedded Apps are stale. Run npm run sync:installer and refresh SHA256SUMS.');
      process.exitCode = 1;
    }
  } else await fs.writeFile(installer, output);
}

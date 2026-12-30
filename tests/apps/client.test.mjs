import { test } from 'node:test';
import assert from 'node:assert/strict';
import { cross, files, stdio, CrossError } from '../../packages/vite-plugin-cross/client.mjs';
import { fixture } from './helpers.mjs';

test('browser SDK calls the daemon for file operations and interactive stdio', async t => {
  const f = await fixture(t);
  const originalFetch = globalThis.fetch;
  const calls = [];
  globalThis.fetch = (url, options) => {
    calls.push({ url, options });
    return originalFetch(url.replace(':32221/', `:${f.port}/`), { ...options, headers: { ...options.headers, Origin: f.origin } });
  };
  t.after(() => { globalThis.fetch = originalFetch; });
  assert.equal((await cross.info()).alias, 'files');
  await files.mkdir('drafts');
  await files.write('drafts/a b.txt', 'SDK content');
  assert.equal(await files.read('drafts/a b.txt'), 'SDK content');
  assert.deepEqual(await files.list('drafts'), [{ name: 'a b.txt', type: 'file' }]);
  await assert.rejects(files.read('../outside.txt'), error => error instanceof CrossError && error.status === 403);
  const processHandle = await stdio.spawn(process.execPath, ['-e', 'process.stdin.pipe(process.stdout)']);
  try {
    await processHandle.write('SDK stdio', { end: true });
    let result; let text = '';
    for (let i = 0; i < 100; i++) {
      result = await processHandle.poll();
      text += result.events.map(e => e.data).join('');
      if (!result.running) break;
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    assert.equal(result.running, false);
    assert.equal(text, 'SDK stdio');
  } finally { await processHandle.kill(); }
  assert.ok(calls.every(c => c.url.startsWith('http://127.0.0.1:32221/api') && c.options.credentials === 'omit' && c.options.cache === 'no-store' && c.options.mode === 'cors'));
  const controller = new AbortController(); controller.abort();
  await assert.rejects(files.list('', { signal: controller.signal }), { name: 'AbortError' });
});

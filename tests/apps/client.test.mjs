import { test } from 'node:test';
import assert from 'node:assert/strict';
import { cross, files, stdio, CrossError } from '../../packages/vite-plugin-cross/client.mjs';
import { fixture } from './helpers.mjs';

test('SDK calls the daemon for file operations and interactive stdio', async t => {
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
  await assert.rejects(files.list('drafts/a b.txt'), { status: 400 });
  await assert.rejects(files.read('drafts'), { status: 400 });
  assert.deepEqual(await files.list('drafts'), [{ name: 'a b.txt', type: 'file' }]);
  const [entry] = await files.list('drafts', { details: true });
  assert.equal(entry.size, 11);
  assert.ok(entry.modified > 0);
  await assert.rejects(files.write('drafts/a b.txt', 'other', { createOnly: true }), { status: 409 });
  await assert.rejects(files.write('drafts/a b.txt', 'other', { modified: 0 }), { status: 409 });
  const bytes = [0, 255, 1, 128];
  await files.upload('drafts/binary', new Blob([new Uint8Array(bytes)]));
  await assert.rejects(files.upload('drafts/binary', new Blob()), { status: 409 });
  await files.copy('drafts', 'copy');
  await files.move('copy/binary', 'moved');
  assert.deepEqual([...new Uint8Array(await (await files.download('moved')).arrayBuffer())], bytes);
  await assert.rejects(files.remove('copy'), { status: 409 });
  await files.remove('copy/a b.txt');
  await files.remove('copy');
  await files.remove('moved');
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

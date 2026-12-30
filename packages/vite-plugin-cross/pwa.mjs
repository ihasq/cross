import { deflateSync } from 'node:zlib';

function crc32(buffer) {
  let crc = -1;
  for (const byte of buffer) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
  }
  return (crc ^ -1) >>> 0;
}
function chunk(type, data) {
  const name = Buffer.from(type);
  const length = Buffer.alloc(4); length.writeUInt32BE(data.length);
  const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(Buffer.concat([name, data])));
  return Buffer.concat([length, name, data, crc]);
}
export function icon(size) {
  const rows = Buffer.alloc((size * 4 + 1) * size);
  for (let y = 0; y < size; y++) for (let x = 0; x < size; x++) {
    const cross = (x > size * .42 && x < size * .58 && y > size * .22 && y < size * .78) || (y > size * .42 && y < size * .58 && x > size * .22 && x < size * .78);
    const offset = y * (size * 4 + 1) + 1 + x * 4;
    rows.set(cross ? [255, 255, 255, 255] : [25, 48, 66, 255], offset);
  }
  const header = Buffer.alloc(13); header.writeUInt32BE(size); header.writeUInt32BE(size, 4); header[8] = 8; header[9] = 6;
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', header), chunk('IDAT', deflateSync(rows)), chunk('IEND', Buffer.alloc(0))]);
}
export function pwaAssets({ alias, name = alias, description = '', permissions = {}, themeColor = '#193042' }, files, version) {
  const cache = `cross-${alias}-${version}`;
  const precache = [...new Set(['/', '/index.html', '/manifest.webmanifest', '/cross-icon-192.png', '/cross-icon-512.png', ...files.filter(f => !f.endsWith('.map') && f !== 'cross-app.json' && f !== 'sw.js').map(f => `/${f}`)])];
  return {
    'cross-app.json': JSON.stringify({ version: 1, alias, name, permissions }, null, 2),
    'manifest.webmanifest': JSON.stringify({ id: '/', name, short_name: name.slice(0, 24), description, start_url: '/', scope: '/', display: 'standalone', background_color: themeColor, theme_color: themeColor, icons: [192, 512].map(size => ({ src: `/cross-icon-${size}.png`, sizes: `${size}x${size}`, type: 'image/png', purpose: 'any maskable' })) }, null, 2),
    'cross-icon-192.png': icon(192),
    'cross-icon-512.png': icon(512),
    'cross-register.js': `if ('serviceWorker' in navigator) navigator.serviceWorker.register('/sw.js').catch(console.error);\n`,
    'sw.js': `const CACHE = ${JSON.stringify(cache)};
const ASSETS = ${JSON.stringify([...precache, '/cross-register.js'])};
self.addEventListener('install', event => {
  event.waitUntil(caches.open(CACHE).then(cache => cache.addAll(ASSETS)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', event => {
  event.waitUntil(caches.keys().then(keys => Promise.all(keys.filter(key => key.startsWith(${JSON.stringify(`cross-${alias}-`)}) && key !== CACHE).map(key => caches.delete(key)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  // Native API requests must always reach the daemon; never cache responses.
  if (event.request.method !== 'GET' || url.origin !== self.location.origin || url.pathname === '/api' || url.pathname.startsWith('/api/')) return;
  event.respondWith(fetch(event.request).then(response => {
    if (response.ok && ASSETS.includes(url.pathname)) {
      const copy = response.clone();
      event.waitUntil(caches.open(CACHE).then(cache => cache.put(event.request, copy)));
    }
    return response;
  }).catch(async () => {
    const cache = await caches.open(CACHE);
    return await cache.match(event.request) || (event.request.mode === 'navigate' ? await cache.match('/index.html') : undefined) || Response.error();
  }));
});\n`
  };
}

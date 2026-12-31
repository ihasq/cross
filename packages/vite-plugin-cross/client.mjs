const API = 'http://127.0.0.1:32221/api';
export class CrossError extends Error {
  constructor(status, message) { super(message); this.name = 'CrossError'; this.status = status; }
}
async function request(endpoint, method = 'GET', data, signal) {
  const upload = data instanceof Blob;
  const headers = method === 'GET' ? {} : { 'Content-Type': upload ? 'application/octet-stream' : 'application/json' };
  const response = await fetch(`${API}${endpoint}`, {
    method, mode: 'cors', credentials: 'omit', cache: 'no-store', headers,
    body: upload ? data : JSON.stringify(data), signal
  });
  if (response.ok && response.headers.get('Content-Type') === 'application/octet-stream') return response.blob();
  const result = await response.json();
  if (!response.ok) throw new CrossError(response.status, result.error || 'Cross API request failed');
  return result;
}
export const files = {
  async list(path = '', options = {}) {
    const details = options.details ? '&details=1' : '';
    const result = await request(`/files?path=${encodeURIComponent(path)}${details}`, 'GET', undefined, options.signal);
    if (!Array.isArray(result.entries)) throw new CrossError(400, 'Expected a directory');
    return result.entries;
  },
  async read(path, options = {}) {
    const result = await request(`/files?path=${encodeURIComponent(path)}`, 'GET', undefined, options.signal);
    if (typeof result.content !== 'string') throw new CrossError(400, 'Expected a text file');
    return result.content;
  },
  async write(path, content, { createOnly, modified, signal } = {}) {
    await request(`/files?path=${encodeURIComponent(path)}`, 'PUT', { content, createOnly, modified }, signal);
  },
  async download(path, options = {}) {
    return request(`/files?path=${encodeURIComponent(path)}&binary=1`, 'GET', undefined, options.signal);
  },
  async upload(path, blob, options = {}) {
    await request(`/files?path=${encodeURIComponent(path)}&binary=1`, 'PUT', blob, options.signal);
  },
  async copy(path, destination, options = {}) {
    await request('/files', 'POST', { operation: 'copy', path, destination }, options.signal);
  },
  async move(path, destination, options = {}) {
    await request('/files', 'POST', { operation: 'move', path, destination }, options.signal);
  },
  async remove(path, options = {}) { await request('/files', 'DELETE', { path }, options.signal); },
  async mkdir(path, options = {}) { await request('/directories', 'POST', { path }, options.signal); }
};
export const stdio = {
  async spawn(command, args = [], options = {}) {
    const { id } = await request('/stdio', 'POST', { command, args, cwd: options.cwd }, options.signal);
    let cursor = 0;
    return {
      id,
      async write(data, { end = false, signal } = {}) { await request(`/stdio/${id}/stdin`, 'POST', { data, end }, signal); },
      async poll({ signal } = {}) {
        const result = await request(`/stdio/${id}?after=${cursor}`, 'GET', undefined, signal);
        cursor = result.next;
        return result;
      },
      async kill({ signal } = {}) { await request(`/stdio/${id}`, 'DELETE', {}, signal); }
    };
  }
};
export const cross = { info: (options = {}) => request('', 'GET', undefined, options.signal), files, stdio };
export default cross;

const API = 'http://127.0.0.1:32221/api';
export class CrossError extends Error {
  constructor(status, message) { super(message); this.name = 'CrossError'; this.status = status; }
}
async function request(endpoint, method = 'GET', data, signal) {
  const response = await fetch(`${API}${endpoint}`, { method, mode: 'cors', credentials: 'omit', cache: 'no-store', headers: method === 'GET' ? {} : { 'Content-Type': 'application/json' }, body: data === undefined ? undefined : JSON.stringify(data), signal });
  const result = await response.json();
  if (!response.ok) throw new CrossError(response.status, result.error || 'Cross API request failed');
  return result;
}
export const files = {
  async list(path = '', options = {}) { return (await request(`/files?path=${encodeURIComponent(path)}`, 'GET', undefined, options.signal)).entries; },
  async read(path, options = {}) { return (await request(`/files?path=${encodeURIComponent(path)}`, 'GET', undefined, options.signal)).content; },
  async write(path, content, options = {}) { await request(`/files?path=${encodeURIComponent(path)}`, 'PUT', { content }, options.signal); },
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

import { useEffect, useMemo, useRef, useState, type MouseEvent } from 'react';
import { createRoot } from 'react-dom/client';
import { CrossError, files } from 'vite-plugin-cross/client';
import { Navigation, Toolbar, type Popup } from './controls';
import { Details, Listing, Sidebar } from './explorer';
import { FileDialog, type DialogState } from './dialogs';
import { errorMessage, filterEntries, isImage, join, parent, size, type Action, type Entry, type Sort } from './model';
import './style.css';

type Clipboard = { directory: string; names: string[]; cut: boolean };

function readPins(): string[] {
  try {
    const pins = JSON.parse(localStorage.getItem('cross-files-pins') ?? '[]');
    return Array.isArray(pins) ? [...new Set(pins.filter(item => typeof item === 'string' && item))] : [];
  } catch { return []; }
}

async function download(path: string, name: string) {
  const blob = await files.download(path);
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.download = name;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
}

function FilesApp() {
  const [history, setHistory] = useState(['']);
  const [index, setIndex] = useState(0);
  const directory = history[index];
  const [entries, setEntries] = useState<Entry[]>([]);
  const [query, setQuery] = useState('');
  const [sort, setSort] = useState<Sort>({ key: 'name', descending: false });
  const [grid, setGrid] = useState(false);
  const [selected, setSelected] = useState(new Set<string>());
  const [clipboard, setClipboard] = useState<Clipboard | null>(null);
  const [pins, setPins] = useState(readPins);
  const [sidebar, setSidebar] = useState(() => window.innerWidth >= 800);
  const [details, setDetails] = useState(false);
  const [popup, setPopup] = useState<Popup | null>(null);
  const [dialog, setDialog] = useState<DialogState | null>(null);
  const [busy, setBusy] = useState(true);
  const [status, setStatus] = useState('');
  const [error, setError] = useState('');
  const [dragging, setDragging] = useState(false);
  const uploadInput = useRef<HTMLInputElement>(null);
  const anchor = useRef('');
  const active = useRef(false);
  const visible = useMemo(() => filterEntries(entries, query, sort), [entries, query, sort]);
  const selection = visible.filter(entry => selected.has(entry.name));
  const current = selection.length === 1 ? selection[0] : undefined;
  const pinned = !!current && pins.includes(join(directory, current.name));
  const cut = new Set(clipboard?.cut && clipboard.directory === directory ? clipboard.names : []);
  const folders = useMemo(() => filterEntries(entries.filter(entry => entry.type === 'directory'), '', {
    key: 'name', descending: false
  }), [entries]);

  useEffect(() => {
    const controller = new AbortController();
    files.list('', { details: true, signal: controller.signal })
      .then(setEntries)
      .catch(error => { if (!controller.signal.aborted) setError(errorMessage(error)); })
      .finally(() => { if (!controller.signal.aborted) setBusy(false); });
    return () => controller.abort();
  }, []);

  function clearSelection() {
    anchor.current = '';
    setSelected(new Set());
  }

  function select(entry: Entry, extend: boolean, range: boolean) {
    const start = visible.findIndex(item => item.name === anchor.current);
    if (range && start >= 0) {
      const end = visible.indexOf(entry);
      setSelected(new Set(visible.slice(Math.min(start, end), Math.max(start, end) + 1).map(item => item.name)));
      return;
    }
    const next = extend ? new Set(selected) : new Set<string>();
    if (next.has(entry.name)) next.delete(entry.name);
    else next.add(entry.name);
    anchor.current = entry.name;
    setSelected(next);
    setError('');
    setStatus('');
  }

  function selectAll() {
    if (selected.size === visible.length) clearSelection();
    else setSelected(new Set(visible.map(entry => entry.name)));
  }

  async function run(task: () => Promise<void>) {
    if (busy || active.current) return;
    active.current = true;
    setBusy(true);
    setError('');
    setStatus('');
    try { await task(); }
    catch (error) { setError(errorMessage(error)); }
    finally {
      active.current = false;
      setBusy(false);
    }
  }

  async function refresh() {
    const list = await files.list(directory, { details: true });
    setEntries(list);
    setSelected(previous => new Set(list.filter(entry => previous.has(entry.name)).map(entry => entry.name)));
  }

  function navigate(path: string, position?: number) {
    const next = path.startsWith('/') ? path : path.split('/').filter(Boolean).join('/');
    void run(async () => {
      const list = await files.list(next, { details: true });
      if (position !== undefined) setIndex(position);
      else if (next !== directory) {
        setHistory([...history.slice(0, index + 1), next]);
        setIndex(index + 1);
      }
      setEntries(list);
      setQuery('');
      clearSelection();
      if (window.innerWidth < 800) setSidebar(false);
    });
  }

  function open(entry: Entry) {
    const path = join(directory, entry.name);
    if (entry.type === 'directory') return navigate(path);
    void run(async () => {
      if (isImage(entry.name)) {
        const image = await files.download(path);
        setDialog({ kind: 'preview', entry, image });
      } else {
        try {
          const text = await files.read(path);
          setDialog({ kind: 'editor', entry, text });
        } catch (error) {
          if (!(error instanceof CrossError) || ![400, 413].includes(error.status)) throw error;
          setDialog({ kind: 'preview', entry });
        }
      }
    });
  }

  function updatePins(next: string[]) {
    setPins(next);
    try { localStorage.setItem('cross-files-pins', JSON.stringify(next)); }
    catch { setStatus('お気に入りはこのセッションでのみ保持されます'); }
  }

  function pin() {
    if (!current || current.type !== 'directory') return;
    const path = join(directory, current.name);
    updatePins(pinned ? pins.filter(item => item !== path) : [...pins, path]);
  }

  async function batch<T>(items: T[], operation: (item: T) => Promise<void>, label: string) {
    let done = 0;
    try {
      for (const item of items) {
        await operation(item);
        done++;
      }
    } catch (error) {
      if (!done) throw error;
      setError(done + ' / ' + items.length + ' 件完了。' + errorMessage(error));
    }
    setDialog(null);
    setStatus(done + ' 件を' + label + 'しました');
    await refresh();
  }

  function upload(list: FileList) {
    if (!list.length) return;
    const items = Array.from(list);
    void run(() => batch(items, file => files.upload(join(directory, file.name), file), 'アップロード'));
  }

  function paste() {
    if (!clipboard || (clipboard.cut && clipboard.directory === directory)) return;
    const { names, cut, directory: source } = clipboard;
    const reserved = new Set(entries.map(entry => entry.name));
    void run(() => batch(names, async name => {
      const from = join(source, name);
      const target = join(directory, name);
      if (cut) {
        await files.move(from, target);
        const remaining = names.slice(names.indexOf(name) + 1);
        setClipboard(remaining.length ? { ...clipboard, names: remaining } : null);
      } else {
        const extension = name.match(/\.[^.]+$/)?.[0] ?? '';
        const base = name.slice(0, name.length - extension.length);
        let candidate = name;
        let number = 1;
        while (reserved.has(candidate)) {
          candidate = base + ' (' + number++ + ')' + extension;
        }
        await files.copy(from, join(directory, candidate));
        reserved.add(candidate);
      }
    }, cut ? '移動' : 'コピー'));
  }

  function action(key: Action) {
    if (busy) return;
    setError('');
    setStatus('');
    if (key === 'open' && current) open(current);
    if (key === 'newFile') setDialog({ kind: 'editor', text: '' });
    if (key === 'newFolder') setDialog({ kind: 'newFolder' });
    if (key === 'upload') uploadInput.current?.click();
    if (key === 'pin') pin();
    if (key === 'details') setDetails(!details);
    if (key === 'rename' && current) setDialog({ kind: 'rename', entry: current });
    if (key === 'delete' && selection.length) setDialog({ kind: 'delete', entries: selection });
    if (key === 'download' && selection.length && selection.every(item => item.type === 'file')) {
      void run(async () => {
        for (const entry of selection) await download(join(directory, entry.name), entry.name);
      });
    }
    if ((key === 'copy' || key === 'cut') && selection.length) {
      setClipboard({ directory, names: selection.map(entry => entry.name), cut: key === 'cut' });
      setStatus(selection.length + ' 件を' + (key === 'cut' ? '切り取り' : 'コピー') + 'ました');
    }
    if (key === 'paste') paste();
  }

  function submit(name: string, content: string) {
    if (!dialog) return;
    const path = join(directory, name);
    void run(async () => {
      if (dialog.kind === 'delete') {
        await batch(dialog.entries, item => files.remove(join(directory, item.name)), '削除');
        return;
      }
      if (dialog.kind === 'newFolder') await files.mkdir(path);
      if (dialog.kind === 'rename') {
        const from = join(directory, dialog.entry.name);
        await files.move(from, path);
        if (pins.some(item => item === from || item.startsWith(from + '/'))) {
          updatePins(pins.map(item => item === from || item.startsWith(from + '/') ? path + item.slice(from.length) : item));
        }
      }
      if (dialog.kind === 'editor') {
        const original = dialog.entry?.name === name ? dialog.entry : undefined;
        await files.write(path, content, { createOnly: !original, modified: original?.modified });
      }
      setDialog(null);
      setStatus(name + ' を' + (dialog.kind === 'editor' ? '保存' : dialog.kind === 'rename' ? '変更' : '作成') + 'しました');
      setQuery('');
      setSelected(new Set([name]));
      await refresh();
    });
  }

  function context(event: MouseEvent, entry: Entry) {
    event.preventDefault();
    if (busy) return;
    if (!selected.has(entry.name)) select(entry, false, false);
    setPopup({ kind: 'actions', x: event.clientX, y: event.clientY, anchor: event.currentTarget.querySelector('button')! });
  }

  function travel(position: number) {
    if (position >= 0 && position < history.length) navigate(history[position], position);
  }

  useEffect(() => {
    function keydown(event: KeyboardEvent) {
      if (busy || dialog || popup || event.isComposing) return;
      const key = event.key.toLowerCase();
      const ctrl = event.ctrlKey || event.metaKey;
      const input = event.target instanceof HTMLInputElement && event.target.type !== 'checkbox';
      if (ctrl && key === 'l') document.getElementById('edit-path')?.click();
      else if (ctrl && key === 'f') document.getElementById('search')?.focus();
      else if (input) return;
      else if (ctrl && key === 'a') setSelected(new Set(visible.map(item => item.name)));
      else if (ctrl && key === 'c') action('copy');
      else if (ctrl && key === 'x') action('cut');
      else if (ctrl && key === 'v') action('paste');
      else if (ctrl && event.shiftKey && key === 'n') action('newFolder');
      else if (key === 'f2') action('rename');
      else if (key === 'f5') void run(refresh);
      else if (key === 'delete') action('delete');
      else if (key === 'escape') { clearSelection(); setPopup(null); }
      else if (event.altKey && key === 'arrowleft') travel(index - 1);
      else if (event.altKey && key === 'arrowright') travel(index + 1);
      else if (event.altKey && key === 'arrowup' && directory) navigate(parent(directory));
      else return;
      event.preventDefault();
    }
    window.addEventListener('keydown', keydown);
    return () => window.removeEventListener('keydown', keydown);
  });

  const total = selection.reduce((count, item) => count + (item.size ?? 0), 0);
  return (
    <main className="explorer" onDragOver={event => {
      event.preventDefault();
      if (!busy && !dialog && event.dataTransfer.types.includes('Files')) setDragging(true);
    }} onDragLeave={event => {
      if (!(event.relatedTarget instanceof Node) || !event.currentTarget.contains(event.relatedTarget)) setDragging(false);
    }} onDrop={event => {
      event.preventDefault();
      setDragging(false);
      if (!busy && !dialog) upload(event.dataTransfer.files);
    }}>
      <Navigation directory={directory} query={query} setQuery={value => { clearSelection(); setQuery(value); }}
        busy={busy} navigate={navigate} back={() => travel(index - 1)} forward={() => travel(index + 1)}
        canBack={index > 0} canForward={index < history.length - 1} refresh={() => run(refresh)}
        toggleSidebar={() => setSidebar(!sidebar)} />
      <Toolbar selected={selection} pinned={pinned} clipboard={!!clipboard && !(clipboard.cut && clipboard.directory === directory)}
        busy={busy} popup={popup} setPopup={setPopup} action={action} sort={sort} setSort={setSort}
        grid={grid} setGrid={setGrid} details={details} />
      <input type="file" multiple hidden ref={uploadInput} onChange={event => {
        if (event.target.files) upload(event.target.files);
        event.target.value = '';
      }} />
      <div className="workspace">
        {sidebar && <Sidebar directory={directory} folders={folders} pins={pins} navigate={navigate}
          close={() => setSidebar(false)} busy={busy} />}
        <Listing key={directory} entries={visible} selected={selected} cut={cut} grid={grid} sort={sort}
          setSort={setSort} select={select} selectAll={selectAll} clearSelection={clearSelection}
          open={open} context={context} busy={busy} query={query} status={error} />
        {details && current && <Details entry={current} pinned={pinned} directory={directory}
          close={() => setDetails(false)} open={() => open(current)} pin={pin} />}
      </div>
      <footer className="statusbar">
        <span>{visible.length} 件</span>
        {selection.length > 0 && <span>{selection.length} 件選択{total > 0 && ' · ' + size(total)}</span>}
        <span role="status" className={error ? 'error' : ''} title={error || status}>
          {busy ? '処理中…' : error || status}
        </span>
      </footer>
      {dragging && <div className="dropzone">ここにファイルをドロップしてアップロード</div>}
      {dialog && <FileDialog state={dialog} directory={directory} busy={busy} error={error} close={() => {
        setError('');
        setDialog(null);
      }} submit={submit} download={entry => run(() => download(join(directory, entry.name), entry.name))} />}
    </main>
  );
}

createRoot(document.getElementById('root')!).render(<FilesApp />);

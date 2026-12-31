import { useEffect, useState, type FormEvent } from 'react';
import { createRoot } from 'react-dom/client';
import { Add20Regular } from '@fluentui/react-icons/svg/add';
import { ArrowSync20Regular } from '@fluentui/react-icons/svg/arrow-sync';
import { ArrowUp20Regular } from '@fluentui/react-icons/svg/arrow-up';
import { ChevronRight16Regular } from '@fluentui/react-icons/svg/chevron-right';
import { DocumentText20Regular } from '@fluentui/react-icons/svg/document-text';
import { Folder20Filled } from '@fluentui/react-icons/svg/folder';
import { FolderOpen24Filled } from '@fluentui/react-icons/svg/folder-open';
import { Home20Regular } from '@fluentui/react-icons/svg/home';
import { Save20Regular } from '@fluentui/react-icons/svg/save';
import { files, type DirectoryEntry } from 'vite-plugin-cross/client';
import { Button } from './components/ui/button';
import { Input } from './components/ui/input';
import { Textarea } from './components/ui/textarea';
import './style.css';

async function listDirectory(path: string, signal?: AbortSignal) {
  const entries = await files.list(path, { signal });
  return entries
    .filter(entry => entry.type !== 'other')
    .sort((a, b) => a.type.localeCompare(b.type) || a.name.localeCompare(b.name, 'ja', { numeric: true }));
}

function FilesApp() {
  const [directory, setDirectory] = useState('');
  const [pathInput, setPathInput] = useState('');
  const [entries, setEntries] = useState<DirectoryEntry[]>([]);
  const [filename, setFilename] = useState('');
  const [content, setContent] = useState('');
  const [dirty, setDirty] = useState(false);
  const [busy, setBusy] = useState(true);
  const [status, setStatus] = useState('接続中…');

  useEffect(() => {
    const controller = new AbortController();
    listDirectory('', controller.signal)
      .then(entries => {
        setEntries(entries);
        setStatus('');
      })
      .catch(error => {
        if (!controller.signal.aborted) setStatus(`接続できません。Cross の起動を確認してください。 ${error.message}`);
      })
      .finally(() => {
        if (!controller.signal.aborted) setBusy(false);
      });
    return () => controller.abort();
  }, []);

  useEffect(() => {
    if (!dirty) return;
    const warn = (event: BeforeUnloadEvent) => event.preventDefault();
    window.addEventListener('beforeunload', warn);
    return () => window.removeEventListener('beforeunload', warn);
  }, [dirty]);

  const fullPath = (name: string) => directory ? `${directory}/${name}` : name;
  const canLeave = () => !dirty || window.confirm('未保存の変更を破棄しますか？');

  function resetEditor(name = '', text = '') {
    setFilename(name);
    setContent(text);
    setDirty(false);
  }

  async function navigate(next: string) {
    if (!canLeave()) {
      setPathInput(directory);
      return;
    }
    setBusy(true);
    try {
      const list = await listDirectory(next);
      setDirectory(next);
      setPathInput(next);
      setEntries(list);
      resetEditor();
      setStatus('');
    } catch (error) {
      setPathInput(directory);
      setStatus(`フォルダーを開けません。 ${(error as Error).message}`);
    } finally {
      setBusy(false);
    }
  }

  async function openFile(name: string) {
    if (!canLeave()) return;
    setBusy(true);
    try {
      const text = await files.read(fullPath(name));
      resetEditor(name, text);
      setStatus(`${name} を開きました`);
    } catch (error) {
      setStatus(`ファイルを開けません。 ${(error as Error).message}`);
    } finally {
      setBusy(false);
    }
  }

  async function save(event: FormEvent) {
    event.preventDefault();
    if (!filename || /[/\\]/.test(filename)) {
      setStatus('ファイル名には区切り文字を使えません');
      return;
    }
    setBusy(true);
    try {
      await files.write(fullPath(filename), content);
      setDirty(false);
      setStatus(`${filename} を保存しました`);
      try {
        setEntries(await listDirectory(directory));
      } catch (error) {
        setStatus(`保存しました。一覧を更新できません。 ${(error as Error).message}`);
      }
    } catch (error) {
      setStatus(`保存できません。 ${(error as Error).message}`);
    } finally {
      setBusy(false);
    }
  }

  return (
    <main className="mx-auto flex min-h-dvh max-w-[1440px] flex-col gap-4 p-4 sm:p-6 lg:px-10">
      <header className="flex items-center justify-between gap-3">
        <h1 className="flex items-center gap-2.5 text-xl font-semibold tracking-tight">
          <FolderOpen24Filled className="size-7 text-primary" />
          Cross Files
        </h1>
        <Button variant="outline" disabled={busy} onClick={() => {
          if (!canLeave()) return;
          resetEditor();
          setStatus('');
          document.getElementById('filename')?.focus();
        }}>
          <Add20Regular /> 新規ファイル
        </Button>
      </header>
      <form className="flex items-center gap-1 sm:gap-2" aria-label="フォルダー移動" onSubmit={event => {
        event.preventDefault();
        void navigate(pathInput);
      }}>
        <Button type="button" variant="ghost" size="icon" title="ホーム" aria-label="ホーム"
          disabled={busy || !directory} onClick={() => navigate('')}>
          <Home20Regular />
        </Button>
        <Button type="button" variant="ghost" size="icon" title="上へ" aria-label="上へ"
          disabled={busy || !directory} onClick={() => navigate(directory.split('/').slice(0, -1).join('/'))}>
          <ArrowUp20Regular />
        </Button>
        <div className="flex min-w-0 flex-1 items-center rounded-md border border-input bg-background pl-3 shadow-xs focus-within:border-ring focus-within:ring-[3px] focus-within:ring-ring/30">
          <span className="text-sm font-medium text-muted-foreground">HOME /</span>
          <Input id="directory" aria-label="フォルダー（HOMEからの相対パス）" placeholder="MyFiles"
            className="h-[34px] flex-1 border-0 shadow-none focus-visible:ring-0"
            disabled={busy} value={pathInput} onChange={event => setPathInput(event.target.value)} />
        </div>
        <Button type="submit" variant="outline" disabled={busy}>開く</Button>
        <Button type="button" variant="ghost" size="icon" title="再読み込み" aria-label="再読み込み"
          disabled={busy} onClick={() => navigate(directory)}>
          <ArrowSync20Regular />
        </Button>
      </form>
      <div className="grid flex-1 overflow-hidden rounded-xl border border-border bg-background shadow-xs md:grid-cols-[minmax(16rem,30%)_1fr]">
        <section className="flex min-w-0 flex-col border-b border-border md:border-r md:border-b-0" aria-label="ファイル一覧">
          <div className="flex h-14 shrink-0 items-center justify-between gap-3 border-b border-border px-4">
            <h2 className="truncate text-sm font-semibold" title={directory || 'HOME'}>{directory || 'HOME'}</h2>
            <span className="shrink-0 text-xs text-muted-foreground">{entries.length} 件</span>
          </div>
          <ul className="max-h-64 overflow-y-auto p-2 md:max-h-none md:h-0 md:flex-1">
            {entries.map(entry => (
              <li key={entry.name}>
                <Button variant="ghost" className="h-10 w-full justify-start px-2.5 font-normal aria-current:bg-accent aria-current:text-primary"
                  disabled={busy} title={entry.name} aria-current={entry.type === 'file' && entry.name === filename}
                  onClick={() => entry.type === 'directory' ? navigate(fullPath(entry.name)) : openFile(entry.name)}>
                  {entry.type === 'directory' ? <Folder20Filled className="text-primary" /> : <DocumentText20Regular className="text-muted-foreground" />}
                  <span className="truncate">{entry.name}</span>
                  {entry.type === 'directory' && <ChevronRight16Regular className="ml-auto text-muted-foreground" />}
                </Button>
              </li>
            ))}
            {!busy && entries.length === 0 && !status && (
              <li className="px-3 py-4 text-sm text-muted-foreground">フォルダーは空です</li>
            )}
          </ul>
        </section>
        <form className="flex min-w-0 flex-col" aria-label="テキストエディター" onSubmit={save}>
          <div className="flex h-14 shrink-0 items-center gap-3 border-b border-border px-4">
            <Input id="filename" aria-label="ファイル名" placeholder="ファイル名" required
              className="flex-1 border-transparent px-1.5 text-base font-medium shadow-none hover:border-input"
              value={filename} disabled={busy} onChange={event => {
                setFilename(event.target.value);
                setDirty(true);
              }} />
            {dirty && <span className="shrink-0 text-xs text-muted-foreground">未保存</span>}
            <Button id="save" type="submit" disabled={busy}><Save20Regular /> 保存</Button>
          </div>
          <Textarea id="content" aria-label="テキスト（UTF-8）" spellCheck={false} placeholder="テキストを入力"
            className="min-h-72 flex-1 resize-none rounded-none border-0 p-5 font-mono leading-6 shadow-none focus-visible:ring-0"
            disabled={busy} value={content} onChange={event => {
              setContent(event.target.value);
              setDirty(true);
            }} />
        </form>
      </div>
      <footer className="flex items-start justify-between gap-3 text-xs text-muted-foreground">
        <p id="status" role="status" className="break-all">{status}</p>
        <span>UTF-8</span>
      </footer>
    </main>
  );
}

createRoot(document.getElementById('root')!).render(<FilesApp />);

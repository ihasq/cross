import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Dismiss20Regular } from '@fluentui/react-icons/svg/dismiss';
import { Save20Regular } from '@fluentui/react-icons/svg/save';
import { ArrowDownload20Regular } from '@fluentui/react-icons/svg/arrow-download';
import { Button } from './components/ui/button';
import { Input } from './components/ui/input';
import { Textarea } from './components/ui/textarea';
import { size, validName, type Entry } from './model';

export type DialogState =
  | { kind: 'newFolder' }
  | { kind: 'rename'; entry: Entry }
  | { kind: 'delete'; entries: Entry[] }
  | { kind: 'editor'; entry?: Entry; text: string }
  | { kind: 'preview'; entry: Entry; image?: Blob };

type DialogProps = {
  state: DialogState;
  directory: string;
  busy: boolean;
  error: string;
  close: () => void;
  submit: (name: string, content: string) => void;
  download: (entry: Entry) => void;
};

export function FileDialog({ state, directory, busy, error, close, submit, download }: DialogProps) {
  const ref = useRef<HTMLDialogElement>(null);
  const entry = 'entry' in state ? state.entry : undefined;
  const [name, setName] = useState(entry?.name ?? '');
  const [content, setContent] = useState(state.kind === 'editor' ? state.text : '');
  const [imageUrl, setImageUrl] = useState('');
  const [failed, setFailed] = useState(false);
  const editing = state.kind === 'editor';
  const deleting = state.kind === 'delete';
  const preview = state.kind === 'preview';
  const dirty = editing && (content !== state.text || name !== (entry?.name ?? ''));
  const invalid = !deleting && !preview && (!validName(name) || (state.kind === 'rename' && name === entry?.name));

  useEffect(() => {
    const dialog = ref.current!;
    dialog.showModal();
    return () => dialog.close();
  }, []);
  useEffect(() => {
    if (state.kind !== 'preview' || !state.image) return;
    const url = URL.createObjectURL(state.image);
    setImageUrl(url);
    return () => URL.revokeObjectURL(url);
  }, [state]);
  useEffect(() => {
    if (!dirty) return;
    const warn = (event: BeforeUnloadEvent) => event.preventDefault();
    window.addEventListener('beforeunload', warn);
    return () => window.removeEventListener('beforeunload', warn);
  }, [dirty]);

  function cancel() {
    if (busy || (dirty && !window.confirm('未保存の変更を破棄しますか？'))) return;
    close();
  }
  function save(event: FormEvent) {
    event.preventDefault();
    if (busy || invalid) return;
    if (state.kind === 'editor' && state.text.includes('\r\n')) submit(name, content.replace(/\r?\n/g, '\r\n'));
    else submit(name, content);
  }
  const titles = { newFolder: '新規フォルダー', rename: '名前の変更', delete: '削除の確認', editor: 'テキストエディター', preview: 'プレビュー' };
  return (
    <dialog className={editing || preview ? 'viewer' : 'prompt'} ref={ref} aria-labelledby="dialog-title"
      onCancel={event => { event.preventDefault(); cancel(); }}
      onKeyDown={event => {
        if (editing && (event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 's') save(event);
      }}>
      <form onSubmit={save}>
        <header>
          <h2 id="dialog-title">{titles[state.kind]}</h2>
          {dirty && <span className="text-xs text-muted-foreground">未保存</span>}
          <Button type="button" size="icon" variant="ghost" disabled={busy} aria-label="閉じる" onClick={cancel}><Dismiss20Regular /></Button>
        </header>
        {!preview && <p className="location" title={directory}>HOME/{directory}</p>}
        {deleting && <div className="delete-list">
          <p>{state.entries.length} 件を完全に削除します。元に戻せません。</p>
          <ul>{state.entries.map(item => <li key={item.name}>{item.name}</li>)}</ul>
          {state.entries.some(item => item.type === 'directory') && <p>空のフォルダーだけ削除できます。</p>}
        </div>}
        {preview && <>
          <h3>{state.entry.name} · {size(state.entry.size)}</h3>
          <div className="image-view">
            {imageUrl && !failed
              ? <img src={imageUrl} alt={state.entry.name} onError={() => setFailed(true)} />
              : <p>このファイルはダウンロードして開けます。</p>}
          </div>
        </>}
        {!preview && !deleting && <>
          <Input id="filename" aria-label={state.kind === 'newFolder' ? 'フォルダー名' : 'ファイル名'}
            placeholder={state.kind === 'newFolder' ? 'フォルダー名' : 'ファイル名'} required
            value={name} disabled={busy} onChange={event => setName(event.target.value)}
            autoFocus={!editing || !entry} onFocus={event => { if (state.kind === 'rename') event.target.select(); }} />
          {name && !validName(name) && <p role="alert">先頭のドットとパス区切り文字は使えません</p>}
        </>}
        {editing && <Textarea id="content" autoFocus={!!entry} spellCheck={false} aria-label="テキスト（UTF-8）"
          placeholder="テキストを入力" disabled={busy} value={content} onChange={event => setContent(event.target.value)} />}
        {error && <p role="alert">{error}</p>}
        <footer>
          <Button type="button" variant="outline" disabled={busy} autoFocus={deleting} onClick={cancel}>キャンセル</Button>
          {preview ? <Button type="button" disabled={busy} onClick={() => download(state.entry)}><ArrowDownload20Regular />ダウンロード</Button>
            : <Button type="submit" disabled={busy || invalid} className={deleting ? 'bg-red-600 hover:bg-red-700' : ''}>
              {editing && <Save20Regular />}
              {editing ? '保存' : deleting ? '削除' : state.kind === 'rename' ? '変更' : '作成'}
            </Button>}
        </footer>
      </form>
    </dialog>
  );
}

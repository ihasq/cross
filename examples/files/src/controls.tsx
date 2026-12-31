import { useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { Add20Regular } from '@fluentui/react-icons/svg/add';
import { ArrowDown20Regular } from '@fluentui/react-icons/svg/arrow-down';
import { ArrowDownload20Regular } from '@fluentui/react-icons/svg/arrow-download';
import { ArrowLeft20Regular } from '@fluentui/react-icons/svg/arrow-left';
import { ArrowRight20Regular } from '@fluentui/react-icons/svg/arrow-right';
import { ArrowSort20Regular } from '@fluentui/react-icons/svg/arrow-sort';
import { ArrowSync20Regular } from '@fluentui/react-icons/svg/arrow-sync';
import { ArrowUp20Regular } from '@fluentui/react-icons/svg/arrow-up';
import { ArrowUpload20Regular } from '@fluentui/react-icons/svg/arrow-upload';
import { Checkmark20Regular } from '@fluentui/react-icons/svg/checkmark';
import { ChevronDown20Regular } from '@fluentui/react-icons/svg/chevron-down';
import { ChevronRight16Regular } from '@fluentui/react-icons/svg/chevron-right';
import { ClipboardPaste20Regular } from '@fluentui/react-icons/svg/clipboard-paste';
import { Copy20Regular } from '@fluentui/react-icons/svg/copy';
import { Cut20Regular } from '@fluentui/react-icons/svg/cut';
import { Delete20Regular } from '@fluentui/react-icons/svg/delete';
import { Dismiss20Regular } from '@fluentui/react-icons/svg/dismiss';
import { DocumentAdd20Regular } from '@fluentui/react-icons/svg/document-add';
import { FolderAdd20Regular } from '@fluentui/react-icons/svg/folder-add';
import { FolderOpen24Filled } from '@fluentui/react-icons/svg/folder-open';
import { Grid20Regular } from '@fluentui/react-icons/svg/grid';
import { Home20Regular } from '@fluentui/react-icons/svg/home';
import { Info20Regular } from '@fluentui/react-icons/svg/info';
import { List20Regular } from '@fluentui/react-icons/svg/list';
import { MoreHorizontal20Regular } from '@fluentui/react-icons/svg/more-horizontal';
import { Navigation20Regular } from '@fluentui/react-icons/svg/navigation';
import { Open20Regular } from '@fluentui/react-icons/svg/open';
import { PanelRight20Regular } from '@fluentui/react-icons/svg/panel-right';
import { Rename20Regular } from '@fluentui/react-icons/svg/rename';
import { Search20Regular } from '@fluentui/react-icons/svg/search';
import { Star20Regular } from '@fluentui/react-icons/svg/star';
import { Button } from './components/ui/button';
import { Input } from './components/ui/input';
import { columns, parent, type Action, type Entry, type Sort, type SortKey } from './model';

type NavigationProps = {
  directory: string;
  query: string;
  setQuery: (query: string) => void;
  navigate: (directory: string) => void;
  back: () => void;
  forward: () => void;
  canBack: boolean;
  canForward: boolean;
  refresh: () => void;
  toggleSidebar: () => void;
  busy: boolean;
};

export function Navigation(props: NavigationProps) {
  const { directory, query, setQuery, navigate, back, forward, canBack, canForward, refresh, toggleSidebar, busy } = props;
  const [draft, setDraft] = useState<string | null>(null);
  const crumbs = useRef<HTMLElement>(null);
  const parts = directory ? directory.split('/') : [];
  useLayoutEffect(() => {
    if (crumbs.current) crumbs.current.scrollLeft = crumbs.current.scrollWidth;
  }, [directory, draft === null]);
  return (
    <header className="navigation">
      <Button variant="ghost" size="icon" aria-label="ナビゲーション" title="ナビゲーション" onClick={toggleSidebar}>
        <Navigation20Regular />
      </Button>
      <h1><FolderOpen24Filled />Cross Files</h1>
      <nav aria-label="履歴" className="flex">
        <Button variant="ghost" size="icon" disabled={!canBack || busy} onClick={back} title="戻る (Alt+←)" aria-label="戻る"><ArrowLeft20Regular /></Button>
        <Button variant="ghost" size="icon" disabled={!canForward || busy} onClick={forward} title="進む (Alt+→)" aria-label="進む"><ArrowRight20Regular /></Button>
        <Button variant="ghost" size="icon" disabled={!directory || busy} onClick={() => navigate(parent(directory))} title="上へ (Alt+↑)" aria-label="上へ"><ArrowUp20Regular /></Button>
        <Button variant="ghost" size="icon" disabled={busy} onClick={refresh} title="更新 (F5)" aria-label="更新"><ArrowSync20Regular /></Button>
      </nav>
      <div className="address">
        {draft === null ? (
          <nav ref={crumbs} className="crumbs" aria-label="現在の場所">
            <Button variant="ghost" disabled={busy} onClick={() => navigate('')}><Home20Regular /> HOME</Button>
            {parts.map((part, index) => (
              <span key={index}>
                <ChevronRight16Regular />
                <Button variant="ghost" title={part} disabled={busy} onClick={() => navigate(parts.slice(0, index + 1).join('/'))}>{part}</Button>
              </span>
            ))}
          </nav>
        ) : (
          <form className="flex-1" onSubmit={event => {
            event.preventDefault();
            navigate(draft);
            setDraft(null);
          }}>
            <Input autoFocus value={draft} id="directory" aria-label="HOME からの相対パス" disabled={busy}
              onChange={event => setDraft(event.target.value)} onFocus={event => event.target.select()}
              onBlur={() => setDraft(null)} onKeyDown={event => {
                if (event.key === 'Escape') setDraft(null);
              }} />
          </form>
        )}
        {draft === null && <Button id="edit-path" variant="ghost" size="icon" disabled={busy} aria-label="パスを入力" title="パスを入力 (Ctrl+L)" onClick={() => setDraft(directory)}><Rename20Regular /></Button>}
      </div>
      <div className="search">
        <Search20Regular />
        <Input id="search" type="search" placeholder="このフォルダーを検索" aria-label="このフォルダーを検索"
          value={query} onChange={event => setQuery(event.target.value)} />
        {query && <Button variant="ghost" size="icon" aria-label="検索をクリア" onClick={() => setQuery('')}><Dismiss20Regular /></Button>}
      </div>
    </header>
  );
}

export type Popup = { kind: 'new' | 'sort' | 'actions'; x: number; y: number; anchor: HTMLElement };

function Menu({ popup, close, children }: { popup: Popup; close: () => void; children: ReactNode }) {
  const ref = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const menu = ref.current!;
    const rect = menu.getBoundingClientRect();
    menu.style.left = Math.max(6, Math.min(popup.x, window.innerWidth - rect.width - 6)) + 'px';
    menu.style.top = Math.max(6, Math.min(popup.y, window.innerHeight - rect.height - 6)) + 'px';
    menu.querySelector<HTMLButtonElement>('button:enabled')?.focus();
    function dismiss(event: Event) {
      if (!menu.contains(event.target as Node) && !popup.anchor.contains(event.target as Node)) close();
    }
    document.addEventListener('pointerdown', dismiss);
    document.addEventListener('focusin', dismiss);
    window.addEventListener('resize', close);
    return () => {
      document.removeEventListener('pointerdown', dismiss);
      document.removeEventListener('focusin', dismiss);
      window.removeEventListener('resize', close);
    };
  }, [popup, close]);
  return (
    <div className="popup" ref={ref} role="menu" onKeyDown={event => {
      if (event.key === 'Escape') {
        popup.anchor.focus();
        close();
      }
      if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
        event.preventDefault();
        const buttons = Array.from(ref.current!.querySelectorAll<HTMLButtonElement>('button:enabled'));
        const next = buttons.indexOf(document.activeElement as HTMLButtonElement) + (event.key === 'ArrowDown' ? 1 : -1);
        buttons[(next + buttons.length) % buttons.length]?.focus();
      }
    }}>{children}</div>
  );
}

const actions = {
  open: ['開く', Open20Regular],
  newFile: ['新規ファイル', DocumentAdd20Regular],
  newFolder: ['新規フォルダー', FolderAdd20Regular],
  upload: ['アップロード', ArrowUpload20Regular],
  download: ['ダウンロード', ArrowDownload20Regular],
  copy: ['コピー', Copy20Regular],
  cut: ['切り取り', Cut20Regular],
  paste: ['貼り付け', ClipboardPaste20Regular],
  rename: ['名前の変更', Rename20Regular],
  delete: ['削除', Delete20Regular],
  details: ['詳細', Info20Regular],
  pin: ['お気に入りに追加', Star20Regular]
} as const;

type ToolbarProps = {
  selected: Entry[];
  pinned: boolean;
  clipboard: boolean;
  busy: boolean;
  popup: Popup | null;
  setPopup: (popup: Popup | null) => void;
  action: (action: Action) => void;
  sort: Sort;
  setSort: (sort: Sort) => void;
  grid: boolean;
  setGrid: (grid: boolean) => void;
  details: boolean;
};

export function Toolbar(props: ToolbarProps) {
  const { selected, pinned, clipboard, busy, popup, setPopup, action, sort, setSort, grid, setGrid, details } = props;
  const count = selected.length;
  const close = () => setPopup(null);
  function toggle(kind: Popup['kind'], anchor: HTMLElement) {
    const rect = anchor.getBoundingClientRect();
    setPopup(popup?.kind === kind ? null : { kind, x: rect.left, y: rect.bottom + 5, anchor });
  }
  function command(key: Action, menu = false) {
    const [name, Icon] = actions[key];
    const label = key === 'pin' && pinned ? 'お気に入りから削除' : name;
    const disabled = busy || (key === 'paste' && !clipboard) ||
      (['open', 'rename', 'pin'].includes(key) && count !== 1) ||
      (['copy', 'cut', 'delete', 'download'].includes(key) && !count) ||
      (key === 'download' && selected.some(entry => entry.type === 'directory')) ||
      (key === 'pin' && selected[0]?.type !== 'directory');
    return (
      <Button key={key} variant="ghost" size={menu ? 'default' : 'icon'} title={label} aria-label={label}
        role={menu ? 'menuitem' : undefined} disabled={disabled} onClick={() => {
          if (menu) popup?.anchor.focus();
          close();
          action(key);
        }}>
        <Icon />{menu && label}
      </Button>
    );
  }
  return (
    <div className="toolbar" role="toolbar" aria-label="ファイル操作">
      <Button disabled={busy} aria-expanded={popup?.kind === 'new'} onClick={event => toggle('new', event.currentTarget)}>
        <Add20Regular />新規<ChevronDown20Regular className="size-4" />
      </Button>
      <div className="commands">
        {command('cut')}{command('copy')}{command('paste')}{command('rename')}{command('delete')}
      </div>
      <div className="transfer">{command('upload')}{command('download')}</div>
      <Button variant="ghost" size="icon" title="その他の操作" aria-label="その他の操作" aria-expanded={popup?.kind === 'actions'} onClick={event => toggle('actions', event.currentTarget)}>
        <MoreHorizontal20Regular />
      </Button>
      <div className="grow" />
      <Button variant="ghost" aria-label="並べ替え" aria-expanded={popup?.kind === 'sort'} onClick={event => toggle('sort', event.currentTarget)}>
        <ArrowSort20Regular /><span className="wide-label">並べ替え</span>
      </Button>
      <div className="view-switch">
        <Button variant="ghost" size="icon" aria-label="一覧表示" title="一覧表示" aria-pressed={!grid} onClick={() => setGrid(false)}><List20Regular /></Button>
        <Button variant="ghost" size="icon" aria-label="グリッド表示" title="グリッド表示" aria-pressed={grid} onClick={() => setGrid(true)}><Grid20Regular /></Button>
      </div>
      <Button variant="ghost" aria-label="詳細パネル" title="詳細パネル" aria-pressed={details} onClick={() => action('details')}>
        <PanelRight20Regular /><span className="wide-label">詳細</span>
      </Button>
      {popup && <Menu popup={popup} close={close}>
        {popup.kind === 'new' && <>{command('newFolder', true)}{command('newFile', true)}{command('upload', true)}</>}
        {popup.kind === 'actions' && <>
          {command('open', true)}{command('cut', true)}{command('copy', true)}{command('paste', true)}
          {command('rename', true)}{command('delete', true)}<hr />
          {command('upload', true)}{command('download', true)}{command('pin', true)}{command('details', true)}
        </>}
        {popup.kind === 'sort' && <>
          {(Object.keys(columns) as SortKey[]).map(key => (
            <Button key={key} variant="ghost" role="menuitem" onClick={() => { setSort({ ...sort, key }); popup.anchor.focus(); close(); }}>
              {key === sort.key ? <Checkmark20Regular /> : <span className="size-5" />}{columns[key]}
            </Button>
          ))}
          <hr />
          {[false, true].map(descending => (
            <Button key={String(descending)} variant="ghost" role="menuitem" aria-pressed={sort.descending === descending}
              onClick={() => { setSort({ ...sort, descending }); popup.anchor.focus(); close(); }}>
              {descending ? <ArrowDown20Regular /> : <ArrowUp20Regular />}{descending ? '降順' : '昇順'}
            </Button>
          ))}
        </>}
      </Menu>}
    </div>
  );
}

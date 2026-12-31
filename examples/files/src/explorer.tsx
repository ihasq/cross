import { useEffect, useRef, type MouseEvent } from 'react';
import { ArrowDown16Regular } from '@fluentui/react-icons/svg/arrow-down';
import { ArrowUp16Regular } from '@fluentui/react-icons/svg/arrow-up';
import { Dismiss20Regular } from '@fluentui/react-icons/svg/dismiss';
import { Folder20Filled } from '@fluentui/react-icons/svg/folder';
import { FolderOpen24Filled } from '@fluentui/react-icons/svg/folder-open';
import { Home20Regular } from '@fluentui/react-icons/svg/home';
import { Search20Regular } from '@fluentui/react-icons/svg/search';
import { Star20Filled } from '@fluentui/react-icons/svg/star';
import { Button } from './components/ui/button';
import { basename, columns, date, fileKind, join, size, type Entry, type Sort, type SortKey } from './model';

type SidebarProps = {
  directory: string;
  folders: Entry[];
  pins: string[];
  navigate: (path: string) => void;
  close: () => void;
  busy: boolean;
};

export function Sidebar({ directory, folders, pins, navigate, close, busy }: SidebarProps) {
  function location(path: string, pinned = false) {
    const Icon = pinned ? Star20Filled : path ? Folder20Filled : Home20Regular;
    return (
      <Button key={path} variant="ghost" disabled={busy} title={path || 'HOME'}
        aria-current={path === directory ? 'location' : undefined} onClick={() => navigate(path)}>
        <Icon className={pinned ? 'text-amber-500' : path ? 'text-amber-400' : 'text-primary'} />
        <span className="truncate">{basename(path)}</span>
      </Button>
    );
  }
  return (
    <nav className="sidebar" aria-label="フォルダー">
      <div className="mobile-close">
        <Button size="icon" variant="ghost" aria-label="ナビゲーションを閉じる" onClick={close}><Dismiss20Regular /></Button>
      </div>
      {location('')}
      {pins.length > 0 && <><h2>お気に入り</h2>{pins.map(path => location(path, true))}</>}
      <h2>{directory ? basename(directory) : 'ホーム'}のフォルダー</h2>
      {folders.map(entry => location(join(directory, entry.name)))}
    </nav>
  );
}

type ListingProps = {
  entries: Entry[];
  selected: Set<string>;
  cut: Set<string>;
  grid: boolean;
  sort: Sort;
  setSort: (sort: Sort) => void;
  select: (entry: Entry, extend: boolean, range: boolean) => void;
  selectAll: () => void;
  clearSelection: () => void;
  open: (entry: Entry) => void;
  context: (event: MouseEvent, entry: Entry) => void;
  busy: boolean;
  query: string;
  status: string;
};

export function Listing(props: ListingProps) {
  const { entries, selected, cut, grid, sort, setSort, select, selectAll, open, context, busy, query, status } = props;
  const container = useRef<HTMLDivElement>(null);
  const checkbox = useRef<HTMLInputElement>(null);
  useEffect(() => {
    if (checkbox.current) checkbox.current.indeterminate = selected.size > 0 && selected.size < entries.length;
  }, [selected, entries]);

  function column(key: SortKey) {
    const active = sort.key === key;
    return (
      <button key={key} className={'column ' + key} onClick={() => setSort({ key, descending: active && !sort.descending })}>
        {columns[key]}{active && (sort.descending ? <ArrowDown16Regular /> : <ArrowUp16Regular />)}
      </button>
    );
  }

  return (
    <div className={'listing ' + (grid ? 'tiles' : 'rows')} ref={container} aria-busy={busy} aria-label="ファイル一覧"
      onClick={event => { if (event.target === container.current) props.clearSelection(); }}>
      {!grid && <div className="head">
        <input ref={checkbox} type="checkbox" aria-label="すべて選択" checked={entries.length > 0 && selected.size === entries.length}
          disabled={!entries.length || busy} onChange={selectAll} />
        {column('name')}{column('modified')}{column('type')}{column('size')}
      </div>}
      {entries.map(entry => {
        const { name, modified, size: bytes } = entry;
        const { Icon, color, label } = fileKind(entry);
        return (
          <div key={name} className={'entry' + (cut.has(name) ? ' cut' : '')} data-selected={selected.has(name)}
            onContextMenu={event => context(event, entry)}>
            <input type="checkbox" checked={selected.has(name)} aria-label={name + ' を選択'} disabled={busy}
              onChange={() => select(entry, true, false)} />
            <button className="item" disabled={busy} title={name} aria-pressed={selected.has(name)}
              onClick={event => select(entry, event.ctrlKey || event.metaKey, event.shiftKey)}
              onDoubleClick={() => open(entry)}
              onKeyDown={event => {
                if (event.key === 'Enter') {
                  event.preventDefault();
                  open(entry);
                }
                if (event.key === ' ' && !event.repeat) {
                  event.preventDefault();
                  select(entry, true, false);
                }
                if (event.key.startsWith('Arrow')) {
                  const buttons = Array.from(container.current!.querySelectorAll<HTMLButtonElement>('.item'));
                  const columns = grid ? getComputedStyle(container.current!).gridTemplateColumns.split(' ').length : 1;
                  const offset = event.key === 'ArrowDown' ? columns : event.key === 'ArrowUp' ? -columns : event.key === 'ArrowRight' ? 1 : -1;
                  const index = buttons.indexOf(event.currentTarget) + offset;
                  if (buttons[index]) {
                    event.preventDefault();
                    buttons[index].focus();
                    select(entries[index], false, event.shiftKey);
                  }
                }
              }}>
              <span className="name"><Icon style={{ color }} /><span>{name}</span></span>
              {!grid && <>
                <span className="modified">{date(modified)}</span>
                <span className="type">{label}</span>
                <span className="size">{size(bytes)}</span>
              </>}
            </button>
          </div>
        );
      })}
      {!entries.length && <div className="empty">
        {query ? <Search20Regular /> : <FolderOpen24Filled />}
        {busy ? '読み込み中…' : status || (query ? '一致する項目がありません' : 'このフォルダーは空です')}
      </div>}
    </div>
  );
}

export function Details({ entry, directory, close, open, pin, pinned }: {
  entry: Entry;
  directory: string;
  close: () => void;
  open: () => void;
  pin: () => void;
  pinned: boolean;
}) {
  const { Icon, color, label } = fileKind(entry);
  return (
    <aside className="details" aria-label="詳細">
      <div className="flex items-center justify-between">
        <h2>詳細</h2>
        <Button variant="ghost" size="icon" aria-label="詳細を閉じる" onClick={close}><Dismiss20Regular /></Button>
      </div>
      <div className="preview"><Icon style={{ color }} /></div>
      <h3>{entry.name}</h3>
      <dl>
        <dt>場所</dt><dd>HOME/{directory}</dd>
        <dt>種類</dt><dd>{label}</dd>
        <dt>更新日時</dt><dd>{date(entry.modified)}</dd>
        {entry.size !== null && <><dt>サイズ</dt><dd>{size(entry.size)}</dd></>}
      </dl>
      <Button onClick={open}>開く</Button>
      {entry.type === 'directory' && <Button variant="outline" onClick={pin}>
        <Star20Filled />{pinned ? 'お気に入りから削除' : 'お気に入りに追加'}
      </Button>}
    </aside>
  );
}

import type { DetailedEntry } from 'vite-plugin-cross/client';
import { Archive20Regular } from '@fluentui/react-icons/svg/archive';
import { Document20Regular } from '@fluentui/react-icons/svg/document';
import { DocumentCode20Regular } from '@fluentui/react-icons/svg/document-code';
import { DocumentPdf20Regular } from '@fluentui/react-icons/svg/document-pdf';
import { DocumentText20Regular } from '@fluentui/react-icons/svg/document-text';
import { Folder24Filled } from '@fluentui/react-icons/svg/folder';
import { Image20Regular } from '@fluentui/react-icons/svg/image';
import { Video20Regular } from '@fluentui/react-icons/svg/video';

export type Entry = DetailedEntry;
export type SortKey = 'name' | 'size' | 'modified' | 'type';
export type Sort = { key: SortKey; descending: boolean };
export type Action = 'open' | 'newFile' | 'newFolder' | 'upload' | 'download' | 'copy' | 'cut' | 'paste' | 'rename' | 'delete' | 'details' | 'pin';
export const columns = { name: '名前', modified: '更新日時', type: '種類', size: 'サイズ' };
export const join = (parent: string, name: string) => parent ? parent + '/' + name : name;
export const parent = (path: string) => path.split('/').slice(0, -1).join('/');
export const basename = (path: string) => path.split('/').at(-1) || 'HOME';
export const validName = (name: string) => !!name.trim() && !name.startsWith('.') && !/[/\\\0]/.test(name);
export const isImage = (name: string) => /\.(png|jpe?g|gif|webp|avif|bmp)$/i.test(name);

export function fileKind(entry: Entry) {
  if (entry.type === 'directory') return { label: 'フォルダー', Icon: Folder24Filled, color: '#f1b23c' };
  const name = entry.name.toLowerCase();
  if (isImage(name)) return { label: '画像', Icon: Image20Regular, color: '#128e86' };
  if (name.endsWith('.pdf')) return { label: 'PDF', Icon: DocumentPdf20Regular, color: '#df5344' };
  if (/\.(zip|gz|xz|tar|7z|rar)$/.test(name)) return { label: 'アーカイブ', Icon: Archive20Regular, color: '#987145' };
  if (/\.(mp4|webm|mov|mkv)$/.test(name)) return { label: '動画', Icon: Video20Regular, color: '#955acb' };
  if (/\.(js|jsx|ts|tsx|css|json|py|html|sh|rs|cpp|c|go|java|xml|yaml|yml)$/.test(name)) {
    return { label: 'コード', Icon: DocumentCode20Regular, color: '#6e5bd6' };
  }
  if (/\.(txt|md|log|csv|ini|toml)$/.test(name)) return { label: 'テキスト', Icon: DocumentText20Regular, color: '#4279c2' };
  return { label: 'ファイル', Icon: Document20Regular, color: '#707e93' };
}

const dateFormat = new Intl.DateTimeFormat('ja-JP', { dateStyle: 'short', timeStyle: 'short' });
export const date = (time: number) => Number.isFinite(time) ? dateFormat.format(time) : '—';

export function size(bytes: number | null) {
  if (bytes == null) return '—';
  if (bytes < 1024) return bytes + ' B';
  const unit = Math.min(3, Math.floor(Math.log(bytes) / Math.log(1024)));
  return (bytes / 1024 ** unit).toFixed(1) + ' ' + ['B', 'KB', 'MB', 'GB'][unit];
}

const collator = new Intl.Collator('ja', { numeric: true, sensitivity: 'base' });
export function filterEntries(entries: Entry[], query: string, sort: Sort) {
  const filter = query.trim().toLowerCase();
  return entries.filter(entry => entry.name.toLowerCase().includes(filter)).sort((a, b) => {
    if (a.type !== b.type) return a.type === 'directory' ? -1 : 1;
    let difference = 0;
    if (sort.key === 'modified') difference = a.modified - b.modified;
    if (sort.key === 'size') difference = (a.size ?? 0) - (b.size ?? 0);
    if (sort.key === 'type') difference = collator.compare(fileKind(a).label, fileKind(b).label);
    return (difference || collator.compare(a.name, b.name)) * (sort.descending ? -1 : 1);
  });
}

export function errorMessage(error: unknown) {
  if (error instanceof TypeError) return 'Cross に接続できません。起動状態を確認してください。';
  if (!(error instanceof Error)) return '操作に失敗しました';
  if ('status' in error) {
    if (error.message === 'Expected a directory') return 'フォルダーのパスを指定してください';
    if (error.message === 'Expected a relative path') return 'HOME からの相対パスを指定してください';
    if (error.status === 403) return 'このパスへのアクセスは許可されていません';
    if (error.status === 404) return 'ファイルまたはフォルダーが見つかりません';
    if (error.status === 413) return 'ファイルが大きすぎます';
    if (error.status === 409) {
      if (error.message.includes('changed')) return 'ファイルが外部で変更されました。別名で保存してください。';
      if (error.message.includes('not empty')) return '空のフォルダーだけ削除できます';
      if (error.message.includes('inside itself')) return 'フォルダー自身の中には配置できません';
      return '同名の項目があるか、移動先が異なるファイルシステムです';
    }
  }
  return error.message;
}

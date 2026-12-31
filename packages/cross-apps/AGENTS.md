# Cross App を実装するコーディングエージェントへ

## 開発の始め方

Cross 内の `cross-apps create my-app` で Vite プロジェクトを作成する。
プロジェクト内で `npm install`、`npm run build` を実行する。
SDK はローカルの `/usr/local/lib/vite-plugin-cross` から利用できる。
`.npmrc` の `install-links=true` を保ち、パッケージをプロジェクトにコピーして型と peer dependency を解決する。

既存プロジェクトでは次のように設定する。

```js
import { defineConfig } from 'vite';
import cross from 'vite-plugin-cross';

export default defineConfig({
  plugins: [cross({
    alias: 'my-app',
    name: 'My App',
    permissions: { files: { root: 'MyFiles' } }
  })]
});
```

alias は英小文字で始まる63文字以下の DNS ラベル。英小文字・数字・内部ハイフンのみ。
ビルド成果物は自動的に `~/.cross/apps/my-app/` に配置され、
`http://my-app.localhost:32221` で開ける。ブラウザーのインストール操作で PWA として追加する。
Vite 開発サーバーの Origin は API の許可対象にならないので、ネイティブ連携はビルド後の URL で検証する。
ソースは配置先とは別のディレクトリで管理する。

## ネイティブ API

`vite-plugin-cross/client` を使用する。API の固定 URL は `http://127.0.0.1:32221/api`。
ブラウザーが付ける Origin を偽装したり、サーバーの検証を緩めたりしない。

```js
import { cross, files, stdio } from 'vite-plugin-cross/client';
await cross.info();
const entries = await files.list('');
const text = await files.read('notes.txt');
await files.write('notes.txt', text + '\n');
await files.mkdir('drafts');
```

パスは `permissions.files.root` からの相対パス。
`root: '.'` は HOME 全体の可視ファイルへのアクセスを明示的に与える。
テキストの読み書きは UTF-8、1 MiB 以下。バイナリの転送には `files.upload` と `files.download` を使う（128 MiB 以下）。
コピー・移動は同名の項目を上書きしない。削除は通常ファイルと空のフォルダーに限る。
絶対パス、`..`、隠しパス、シンボリックリンクは使わない。
既存ファイルの保存前に編集内容を確認し、未保存データを不用意に捨てない。

stdio が必要なアプリだけ `permissions: { stdio: true }` を指定する。
これは Cross ユーザーの任意コマンドを実行できる権限であり、ファイル API の範囲を越える。
ユーザー入力をシェル文字列へ連結せず、コマンドと引数配列を別々に渡す。

```js
const process = await stdio.spawn('cat');
try {
  await process.write('hello\n', { end: true });
  let result;
  do {
    result = await process.poll();
    for (const event of result.events) console.log(event.stream, event.data);
    if (result.truncated) console.warn('古い出力が破棄されました');
    if (result.running) await new Promise(resolve => setTimeout(resolve, 100));
  } while (result.running);
} finally {
  await process.kill();
}
```

`poll()` は1セッションにつき順次呼び出す。終了後も `kill()` でセッションを解放する。
出力バッファは1 MiB、アプリごとに8セッションまで。5分間通信しないセッションと1時間を越えるセッションは破棄される。
通信中断・権限拒否・Cross 停止時は、ユーザーに読めるエラーを表示する。

## PWA とセキュリティ

- プラグインが manifest、192/512px アイコン、Service Worker を生成する。予約ファイル名を上書きしない。
- API レスポンス、個人ファイル、stdio 出力を Service Worker にキャッシュしない。
- スクリプトは同一 Origin の外部ファイルに置く。インラインスクリプト、eval、CDN スクリプトは CSP で禁止される。
- HTTP(S) の別サイトをiframeに埋めたり、第三者スクリプトを読み込んだりしてネイティブ権限を渡さない。
- アプリは信頼されたローカルコード。Origin 検証はブラウザーの外部サイトからのアクセスを防ぐ仕組みで、同じユーザーのローカルプログラムを隔離する仕組みではない。
- 秘密・SSH キー・node_modules・ソースマップ・開発用ファイルを公開ディレクトリに配置しない。
- CI では `deploy: false` を指定し、実際の HOME を変更しない。

ブラウザによる検証を一切行わない。手動操作、ヘッドレス実行、ブラウザ自動化、スクリーンショット取得、PWA のインストール検証を含む。
Playwright、Puppeteer、Chromium などのブラウザ検証用依存関係を追加・取得・使用しない。
変更後は型検査、静的検査、Node.js のテストと HTTP リクエストで確認する。

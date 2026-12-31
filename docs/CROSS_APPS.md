# Cross Apps

Cross Apps はローカルの PWA を Cross の CLI・ファイル操作へ接続します。
`cross.sh` で導入を選んだ場合に、Cross の起動時に Alpine 内で `chronos` として Apps サーバーが起動し、
停止・再起動・ロールバック時には既存の chroot ライフサイクルに従います。

| 用途 | アドレス・パス |
| --- | --- |
| Apps リスナー | `127.0.0.1:32221`（固定、IPv4 loopback のみ） |
| アプリ配布物 | `~/.cross/apps/{alias}/` |
| Files | `http://files.localhost:32221` |
| ネイティブ API | `http://127.0.0.1:32221/api` |
| SDK | `/usr/local/lib/vite-plugin-cross`（Alpine 内） |
| 実装エージェント向けガイド | `~/.cross/AGENTS.md`、新規プロジェクトの `AGENTS.md` |
| サーバーログ | `/usr/local/cross/log/apps.log` |

## Files のビルドと配布

Files は Vite、React、shadcn/ui、Fluent UI System Icons を使用します。
Cloudflare Pages のプロジェクト設定で、リポジトリのルートを起点に
ビルドコマンドを `npm run build:pages`、出力ディレクトリを `.pages` に設定します。
Node.js は 22.12 以上を使用し、開発依存もインストールします。
Pages が設定する `CF_PAGES=1` のときだけ本番ビルドを実行します。

Vite はリポジトリ直下の `dist/files/` に PWA を生成します。
Pages は同じ配布物を `/dist/files/*` で公開し、`/cross.sh` にも同梱します。
`/SHA256SUMS` はこのインストーラー用です。Files は
`http://files.localhost:32221` を起点に動作し、インストール時にネットワークから
アプリを取得する必要はありません。

Files は画面内でファイル一覧をスクロールでき、一覧とグリッドを切り替えられます。
検索は現在のフォルダー内の名前を対象にします。右クリックで操作メニューを開き、
ダブルクリックまたは Enter で項目を開きます。フォルダーはお気に入りに追加できます。
Ctrl または Shift で複数選択し、Ctrl+C、Ctrl+X、Ctrl+V でコピー、切り取り、貼り付けを行います。
F2 で名前変更、Delete で削除の確認、Ctrl+L でパス入力、Ctrl+F で検索に移動します。
テキストはエディターで開き、Ctrl+S で保存します。画像はプレビューできます。
ファイルを画面にドロップすると現在のフォルダーへアップロードします。

検証には型検査と Node.js の HTTP テストを使用します。ブラウザによる検証は行いません。
リポジトリの `cross.sh` と GitHub のタグ付きリリースはランタイムと SDK を同梱します。

## アプリを作成する

更新した `cross.sh` を通常どおり検証して VT-2 から実行し、
`Install optional Cross Apps? [y/N]:` で Yes を選ぶと、ランタイムと SDK が導入されます。
Pages 版では Files も導入されます。
既定は No で、Enter だけでも導入をスキップします。更新時にも毎回選択できます。
No を選んだ更新では既存の Apps ランタイム・SDK・CLI ラッパーを削除し、
32221 の Apps リスナーを起動しません。`~/.cross` 内のアプリ・データ・ガイドは保持します。
再度インストーラーを実行して Yes を選ぶと再び有効になります。
既存の `~/.cross/apps/files` がある場合は内容を保持します。

```bash
cross
cross-apps create notes
cd notes
npm install
npm run build
xdg-open http://notes.localhost:32221
```

Chrome のインストール操作で PWA として追加します。配信元の `.localhost` は
ブラウザーの secure context として扱われます。通常の HTTP 公開サーバーへの配備を前提にしません。
Vite の API は [Plugin API](https://vite.dev/guide/api-plugin.html)、
localhost の扱いは [MDN Secure contexts](https://developer.mozilla.org/en-US/docs/Web/Security/Defenses/Secure_Contexts) を参照してください。

```js
import { defineConfig } from 'vite';
import cross from 'vite-plugin-cross';

export default defineConfig({
  plugins: [cross({
    alias: 'notes',
    name: 'Notes',
    permissions: { files: { root: 'MyFiles' } }
  })]
});
```

`npm run build` は `dist/` を作成し、その配布物を `~/.cross/apps/notes/` へ配置します。
アプリの公開ディレクトリにソース・node_modules・秘密を置かないでください。
ビルド出力とインストール先の重複、管理対象でない既存ディレクトリの置換、シンボリックリンクを含む配布物は拒否します。
既存アプリを一時退避して新しい配布物を切り替え、失敗時は既存アプリを復元します。
同じ alias への同時配置はロックで拒否します。プロセス強制終了後に残った `.lock-{alias}` は、ビルドが動いていないことを確認して削除します。

CI・配布物だけの生成には `deploy: false`、配置先の変更には `appsDir` を指定します。
Vite の開発サーバーからはネイティブ API に接続できません。API の動作確認はビルド後の配布 URL で行います。
`cross-apps list` でインストール済みのディレクトリを確認できます。

## マニフェストと権限

プラグインは次の `cross-app.json` を公開ディレクトリの直下に生成します。
サーバーはリクエストごとに読み直し、Host/Origin の alias と一致することを検証します。

```json
{
  "version": 1,
  "alias": "notes",
  "name": "Notes",
  "permissions": { "files": { "root": "MyFiles" } }
}
```

- `files`: HOME 相対の既存ディレクトリを `root` で指定。省略または `false` ならファイル操作を拒否。
- `files.root: "."`: HOME 内の可視ファイルへの読み書きを明示的に許可。Files アプリはこの設定。
- `stdio: true`: 任意コマンドを Cross ユーザーとして実行。省略または `false` なら拒否。

stdio はファイル API の範囲を越えて、Unix ユーザーが持つ全権限を使えます。
Cross の `chronos` は passwordless sudo を持つため、stdio を与えたアプリは実質的に特権コードです。
信頼するアプリにだけ許可してください。Origin 検証は同じ Unix ユーザーのプログラムを隔離しません。

## API

ブラウザーでは `vite-plugin-cross/client` を使います。SDK は API の固定 URL に
`mode: 'cors'`、`credentials: 'omit'`、`cache: 'no-store'` でアクセスします。
Origin はブラウザーが付与し、SDK で指定しません。

API の Host は厳密に `127.0.0.1:32221`、Origin はインストールされたアプリの
`http://{alias}.localhost:32221` と完全一致する必要があります。
Origin なし、`null`、別ポート、HTTPS、未登録 alias、複数の Host/Origin、
ワイルドカード、末尾スラッシュ付き Origin は拒否します。
通常の curl から Origin なしで直接アクセスしても拒否されます。
API をアプリ Host 経由で呼ぶことも拒否します。
OPTIONS と実際の要求の両方に検証を適用し、拒否した要求では副作用を実行しません。
正当な Origin のみ CORS に反映し、Cookie 認証は使用しません。

| メソッド・パス（`/api` 以下） | 入力 | 結果 |
| --- | --- | --- |
| `GET /`（実際のURLは `/api`） | なし | alias、権限、API version |
| `GET /files?path=...` | root 相対パス | `{content}` またはディレクトリの `{entries}` |
| `GET /files?path=...&details=1` | ディレクトリ | `{entries}` にサイズと更新日時を追加 |
| `PUT /files?path=...` | `{content: string, createOnly?: boolean, modified?: number}` | UTF-8 ファイルを作成・置換 |
| `GET /files?path=...&binary=1` | 通常ファイル | バイナリをダウンロード |
| `PUT /files?path=...&binary=1` | バイナリ | 新規ファイルとしてアップロード |
| `POST /files` | `{operation: "copy" \| "move", path, destination}` | コピー・移動・名前変更 |
| `DELETE /files` | `{path: string}` | 通常ファイルまたは空のフォルダーを削除 |
| `POST /directories` | `{path: string}` | 1つのディレクトリを作成 |
| `POST /stdio` | `{command, args?: string[], cwd?: string}` | `{id}` |
| `GET /stdio/{id}?after=0` | 出力カーソル | events、next、truncated、running、exitCode、signal |
| `POST /stdio/{id}/stdin` | `{data: string, end?: boolean}` | stdin に書き込み、end で EOF |
| `DELETE /stdio/{id}` | `{}` | プロセスグループを停止しセッションを破棄 |

JSON のリクエストには `Content-Type: application/json` と JSON オブジェクトが必須です。
JSON のリクエストと読み取りテキストは1 MiB以下です（リクエストにはJSONの付加分を含みます）。
バイナリの転送は1ファイルあたり128 MiB以下で、`Content-Type: application/octet-stream` を使用します。
パスは HOME/権限 root 相対。絶対パス、隠しパス、`..`、NUL、バックスラッシュ、
シンボリックリンクと特殊ファイルへのアクセスを拒否します。
保存は同じディレクトリの一時ファイルを rename して行い、作成モードは0600です。
`files.list(path, { details: true })` の `size` はバイト数（フォルダーは `null`）、`modified` は Unix 時刻のミリ秒です。
`files.write` の `createOnly: true` は既存のファイルを保護し、`modified` は更新日時が一致する場合のみ保存します。
アップロード、コピー、移動は既存の項目を上書きしません。移動は同じファイルシステム内で行います。
隠し項目、シンボリックリンク、特殊ファイルを含むフォルダーのコピーと移動は拒否します。
削除は元に戻せません。複数項目の操作は順番に実行し、失敗した時点で停止します。
同じユーザーのローカルプログラムによる同時パス置換まで隔離する仕組みではありません。

stdio の cwd は HOME 相対（省略で HOME）、shell は使用しません。
出力は stdout/stderr 別のイベントとして最大1 MiBを保持します。
古いイベントを破棄した場合は `truncated: true` になります。
セッションはアプリごとに8、全体で64まで。終了後も `kill()` で解放します。
5分間要求がないセッション、または作成から1時間を越えたセッションは自動終了します。
サーバー停止時も実行中のプロセスグループを終了します。

```js
import { files, stdio, CrossError } from 'vite-plugin-cross/client';
await files.write('notes.txt', 'Hello Cross');
console.log(await files.read('notes.txt'));
const process = await stdio.spawn('cat'); // stdio: true が必要
try {
  await process.write('hello\n', { end: true });
  let result;
  do {
    result = await process.poll();
    result.events.forEach(event => console.log(event.stream, event.data));
    if (result.running) await new Promise(resolve => setTimeout(resolve, 100));
  } while (result.running);
} finally { await process.kill(); }
```

SDK 各操作は `{signal}` を受け取ります。HTTP エラーは `CrossError.status`、
接続できない場合や中断は fetch のエラーになります。
同一セッションの `poll()` は順次実行してください。

## PWA と検証

予約ファイルは `cross-app.json`、`manifest.webmanifest`、`sw.js`、
`cross-register.js`、`cross-icon-192.png`、`cross-icon-512.png` です。
Service Worker は同一 Origin の静的配布物だけをオフライン用に保持し、
API と個人ファイルはキャッシュしません。サーバー停止中にも画面は開けますが、
ネイティブ API を使うには Cross が起動している必要があります。
画面は CSP と `frame-ancestors 'none'` で保護し、スクリプトは同一 Origin の外部ファイルに限定します。

```bash
npm ci
npm run check:installer
npm test
npm run typecheck
```

テストは一時 HOME と一時ポートを使い、実ブラウザーを起動しません。
テスト用の PWA で配布物の同梱と導入を検証します。ChromeOS の起動・停止の実機確認には
`tests/chromeos-smoke.sh` を使います。

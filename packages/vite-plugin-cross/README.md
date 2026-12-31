# vite-plugin-cross

Cross Apps 向けの Vite プラグインと、ローカル API のブラウザー SDK。
Node.js 22.12 以降、Vite 6/7 に対応します。

Cross 内で `cross-apps create my-app` を実行すると設定済みのプロジェクトを作成できます。
既存プロジェクトには `npm install --save-dev --install-links vite /usr/local/lib/vite-plugin-cross` で導入できます。
このパッケージは Cross インストーラーに同梱されます。npm レジストリーへの公開は不要です。

```js
// vite.config.js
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

`vite build` は manifest、PNG アイコン、オフライン Service Worker、登録スクリプト、
`cross-app.json` を生成し、`~/.cross/apps/notes/` に配布物を配置します。
`http://notes.localhost:32221` を Chrome で開き、PWA としてインストールしてください。
CI では `deploy: false` を設定します。配置先は `appsDir` で変更可能です。
通常の Vite 開発サーバーにはネイティブ API の権限を与えません。

```js
import { files, stdio } from 'vite-plugin-cross/client';
await files.write('notes.txt', 'Hello Cross');
const text = await files.read('notes.txt');
const entries = await files.list('');
await files.mkdir('drafts');
const details = await files.list('', { details: true });
await files.copy('notes.txt', 'drafts/notes.txt');
await files.move('drafts/notes.txt', 'drafts/renamed.txt');
const blob = await files.download('drafts/renamed.txt');
await files.upload('drafts/backup.txt', blob);
await files.remove('drafts/renamed.txt');

// permissions.stdio: true を指定した信頼済みアプリのみ。
const process = await stdio.spawn('cat');
try {
  await process.write('hello\n', { end: true });
  let result;
  do {
    result = await process.poll();
    for (const event of result.events) console.log(event.stream, event.data);
    if (result.running) await new Promise(resolve => setTimeout(resolve, 100));
  } while (result.running);
} finally {
  await process.kill();
}
```

ファイル権限は HOME 相対のディレクトリを指定します。`root: '.'` は HOME 全体の
可視ファイルへのアクセスを許可します。stdio は任意コマンド実行を許可するため、
その Unix ユーザー全体を信頼する場合のみ有効にします。デフォルトでは両方とも無効です。

API は `http://127.0.0.1:32221/api` に固定され、登録済みアプリの正確な Origin のみ許可します。
SDK は Cookie を送らず、API をキャッシュしません。各操作で `signal` による中断も指定できます。
`CrossError.status` で HTTP エラーを扱えます。ネットワークエラーは通常の fetch エラーです。

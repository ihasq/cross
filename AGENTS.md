# Cross の開発ルール

Cross は ChromeOS とカーネル・ネットワークを共有する特権 Alpine chroot です。
Apps は `chronos` ユーザーとして動きます。信頼できるローカルアプリだけを扱ってください。

## 構成

- `cross.sh`: 単独でダウンロード・実行できるインストーラー。外部の未検証コードを実行時に取得しない。
- `packages/cross-apps/`: Node.js 標準ライブラリだけで動く Apps サーバーと CLI。
- `packages/vite-plugin-cross/`: PWA を生成・配置する Vite プラグインとブラウザー SDK。
- `examples/files/`: HOME 内のファイルを扱う Files アプリ。
- `docs/CROSS_APPS.md`: API、権限、開発手順。
- `packages/cross-apps/AGENTS.md`: アプリを実装するエージェント用テンプレート。インストール先にも同梱する。

## Apps の必須契約

1. ポートは **32221**、リスナーは **127.0.0.1 のみ**。LAN に公開しない。
2. アプリの配布物は `~/.cross/apps/{alias}/` に置く。ソースや node_modules は配布しない。
3. 公開 URL は `http://{alias}.localhost:32221`。alias は英小文字で始まる、63文字以下の英小文字・数字・内部ハイフンのみ。
4. API は `http://127.0.0.1:32221/api`。Host と Origin を副作用より前に検証する。
   登録済みアプリの正確な Origin だけを許可する。ワイルドカード、部分一致、Origin 省略、`null`、他ポート、任意の localhost サブドメインを許可しない。
5. CORS ヘッダーだけで保護したことにしない。拒否したリクエストではファイル操作・プロセス生成を行わない。
6. `cross-app.json` の権限を守る。stdio 権限は任意コマンド実行であり、実質的にその Unix ユーザー全体の権限を与える。
7. ファイル API は HOME 相対の可視パスに限定する。`..`、絶対パス、隠しパス、シンボリックリンク経由のアクセスを拒否する。
8. Service Worker は API をキャッシュしない。秘密、シェル出力、ファイル内容をアプリのオフラインキャッシュに含めない。

## 変更と検証

Apps の実装は `packages/` と `examples/` を編集し、生成された埋め込みコードを直接編集しない。

**ブラウザによる検証を一切行わない。** 手動操作、ヘッドレス実行、ブラウザ自動化、スクリーンショット取得、PWA のインストール検証を含む。
Playwright、Puppeteer、Chromium などのブラウザ検証用依存関係を追加・取得・使用しない。
検証には型検査、静的検査、Node.js のテストと HTTP リクエストを使用する。

```bash
npm ci
npm test
npm run typecheck
CROSS_DEPLOY=0 npm run build:files
npm run sync:installer
sha256sum cross.sh > SHA256SUMS
npm run check:installer
bash tests/static.sh
bash tests/rollback-transaction.sh
git diff --check
```

シェル変更には `bash -n cross.sh` と、利用可能なら `shellcheck -S error -x cross.sh tests/*.sh scripts/*.sh` も実行する。
インストーラー本体を開発端末で実行しない。chroot 起動、再起動は ChromeOS 実機で検証し、未実施なら明示する。
無関係な既存変更を取り消さない。

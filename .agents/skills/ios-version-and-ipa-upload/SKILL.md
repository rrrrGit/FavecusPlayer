---
name: ios-version-and-ipa-upload
description: >-
  Use when bumping the FavecusPlayer version across PC/iOS/docs, building the
  unsigned iOS IPA via GitHub Actions, and uploading the versioned IPA to the
  project's Google Drive folder (`マイドライブ/FavecusPlayer/ios/<version>/`).
---

# FavecusPlayer 版数更新・iOS IPA 生成・Google Drive アップロード手順

## 1. 版数更新対象ファイル（漏れなく一括更新）

対象バージョンを `<VER>`（例：`0.7.8`）として以下をすべて更新する：

1. `package.json`（`"version": "<VER>"`）
2. `package-lock.json`（ルートおよび `packages[""]` の 2 箇所）
3. `ios/project.yml`（`MARKETING_VERSION: "<VER>"`）
4. `ios/FavecusPlayer/AppInfo.swift`（`static let stage = "v<VER>"`）
5. `src/ui/index.html`（`<span id="version"><VER></span>`）
6. `docs/GUIDE.md`（先頭 `# Favecus Player v<VER> の使い方`）
7. `docs/GUIDE.html`（`<h1>Favecus Player v<VER> の使い方</h1>`）
8. `docs/CHANGELOG.md`（`# <VER>` セクションを追記）
9. `docs/DEVELOPMENT-STATUS.md`（現在地・変更内容・検証記録を更新）

※ `README.md` には版数を書かない（`test/integration/infra.test.cjs` の検証対象）。

## 2. ローカル事前検証

```powershell
node scripts/check.cjs
node --test test/integration/infra.test.cjs
```

- `test/integration/infra.test.cjs` で `package.json` と `docs/GUIDE.md` / `docs/GUIDE.html` の版数一致を確認する。
- 共通 JS（`src/core/` 等）に変更を含む場合は先に `node scripts/build-shared-bundle.cjs` と関連テストも実行する。

## 3. コミット・Push と iOS CI 完了待機

1. 作業ブランチ（`release/v<VER>`）へ日本語コミットメッセージでコミット・Push する。
2. `gh run list --branch release/v<VER> --limit 3` で `iOS build` の最新 `<RUN_ID>` と 7 桁コミット `<SHA7>` を確認する。
3. `gh run watch <RUN_ID> --exit-status` でビルド・XCTest・unsigned IPA 生成の成功を待つ。

## 4. IPA 取得・リネーム・Google Drive アップロード

1. 一時作業ディレクトリ（`<ArtifactDir>/scratch/ipa-<VER>`）へ Artifact を取得：
   ```powershell
   gh run download <RUN_ID> -n ios-outputs -D <TEMP_DIR>
   ```
2. 命名規約に合わせてリネームし、ファイルサイズ（1 KB 以上）を確認：
   - ファイル名：`FavecusPlayer-<VER>-<SHA7>-run<RUN_ID>.ipa`
3. `gdrive` スキルに従って Google Drive の `マイドライブ/FavecusPlayer/ios`（親フォルダ ID：`1PGqAVVbP4uOoGKa1UMGwmN3su_8z5z1B`）配下に `<VER>` フォルダがあるか確認し、なければ作成する：
   ```powershell
   gdrive readonly ls 1PGqAVVbP4uOoGKa1UMGwmN3su_8z5z1B --max 30
   gdrive mutate mkdir <VER> --parent 1PGqAVVbP4uOoGKa1UMGwmN3su_8z5z1B --json
   ```
4. 作成した `<VER>` フォルダへ MIME タイプ明示でアップロードする：
   ```powershell
   gdrive mutate upload <IPA_PATH> --mime-type application/x-itunes-ipa --parent <VER_FOLDER_ID>
   ```
   - `gdrive` が権限ポリシーで止まった場合は、`gdrive` スキルの手順どおり `ask_custom_permission` で許可を取得してから再実行する。
   - `403 rateLimitExceeded`（`defaultPerMinutePerProject`）が出た場合は、エラー本文の `window_start_time + 60` 秒以降（目安 15〜60 秒後）まで `schedule` ツールで待機して再実行する。
5. `gdrive readonly url <UPLOADED_FILE_ID>` で共有リンクを取得し、ファイル名・バイト数・Run ID・コミット SHA と合わせて報告する。

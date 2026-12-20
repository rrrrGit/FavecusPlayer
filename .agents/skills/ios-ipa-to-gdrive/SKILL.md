---
name: ios-ipa-to-gdrive
description: >-
  FavecusPlayer の iOS build（GitHub Actions）から最新の unsigned IPA を取得し、
  Google Drive の版別フォルダへ所定の命名・MIME タイプでアップロードする手順。
  ユーザーが「IPA を生成して Google Drive にアップロード」「最新版 IPA を Drive に置いて」等と依頼したときに使用する。
---

# iOS IPA の取得と Google Drive アップロード手順

## 前提
- 先に `gdrive` スキルの手順を確認し、Drive 操作はすべて `gdrive` CLI（`readonly` / `mutate`）で行う。
- 共有設定（`mutate share`）はユーザーの明示指示がない限り変更しない（既定の非公開を維持）。

## 手順

1. **最新 `iOS build` の確認**
   - 対象ブランチ（例：`release/vX.Y.Z`）の最新コミットに対する `iOS build` Run を `gh run list --branch release/vX.Y.Z --limit 5` で確認する。
   - 最新コミットの成功 Run が未実行なら、ビルド完了まで待機または確認する。
   - `gh run view <run_id> --json headSha,status,conclusion,url` で `conclusion: "success"` と対象 `headSha` を照合する。

2. **IPA 成果物の取得と改名・ハッシュ計算**
   - 一時領域（`<artifact_dir>/scratch/ipa-<version>`）へ `gh run download <run_id> -D <dir>` で `ios-outputs/FavecusPlayer-unsigned.ipa` を取得する。
   - 既存の命名規則に合わせて `FavecusPlayer-<version>-<shortSha>-run<run_id>.ipa` へ複製し、サイズと SHA-256 ハッシュを算出する。

3. **Google Drive の版別フォルダ準備**
   - `gdrive readonly ls --max 30 --json` でルート直下に `<version>`（例：`0.7.7`）フォルダが存在するか確認する。
   - なければ `gdrive mutate mkdir "<version>"` で作成する（ポリシー確認が出た場合は `gdrive` スキルの手順どおり `ask_custom_permission` で承認を得る）。

4. **アップロードと検証**
   - `gdrive mutate upload "<ipa_path>" --parent <folder_id> --mime-type "application/x-itunes-ipa"` でアップロードする。
   - Google Drive API 側の一時的な `rateLimitExceeded` が出た場合は、`schedule` で 15 秒ほど待ってから再試行する。
   - 完了後、ビルド元 Run ID・コミット SHA・フォルダ URL・ファイル URL・バイト数・SHA-256・非公開設定維持を報告する。

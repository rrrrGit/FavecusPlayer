---
name: favecus-download-diagnostics
description: >-
  Diagnose FavecusPlayer download errors (FP-DOWNLOAD-*, recordId) using
  portable install logs, isolate regressions from Bilibili CDN/network
  behavior, and launch the local Windows dev app safely without touching
  production data. Use when the user reports a download failure, record ID,
  or asks to launch the dev app to test a download fix.
---

# FavecusPlayer ダウンロード障害調査・開発起動手順

## 1. 診断ログの特定と照合
- 配布版は任意フォルダーへのポータブル配置であるため、`%LOCALAPPDATA%` 等になければユーザーにインストール先（例: `D:\FavecusPlayer`）を確認する。
- `<installRoot>\runtime\logs\download-diagnostics.jsonl`（ソース起動時は `%APPDATA%\FavecusPlayer\download-diagnostics.jsonl`）から `recordId` を検索し、同日前後の傾向（`phase` / `httpStatus` / `apiCode`）もあわせて集計する。
- `FP-DOWNLOAD-HTTP` はログイン不足に限らず、`transfer` 段階の HTTP `403` や Bilibili CDN 特有の `567` でも発生する点に留意する。

## 2. リグレッションと外部要因の切り分け
1. `<installRoot>\downloads\index.json` の `savedAt` を日別集計し、直近まで成功していたかを確認する。
2. `git diff <動作していたタグ>..HEAD -- src/core/download-* src/core/bilibili-* src/core/offline-*` で、保存経路にコード変更が入っているか確認する。
3. 未ログインでの `api.bilibili.com` 確認は HTTP `412` で止まり得る（回避や再試行は実装・実行しない）ため、以下を組み合わせて切り分ける:
   - アプリ内での通常再生が可能か（再生可能なら配信URL取得までは成立）
   - iPhone版でも同じ動画・同じエラーが出るか（PC版固有か共通か）
   - モバイル回線（Wi-Fi オフ）でも同じ結果になるか（自宅IP制限かリクエスト/CDN仕様か）

## 3. Windows 開発版 Electron 起動時の注意
- 既存の配布フォルダーへ書き込まないよう、`FAVECUS_INSTALL_ROOT` は設定せずに `c:\Dev\FavecusPlayer` から起動する。
- `c:\Dev\FavecusPlayer\runtime\ffmpeg\ffmpeg.exe` が無い場合、転送（`transfer`）を通過しても結合（`format`）で FFmpeg 不在エラーになり得る点を事前に伝える。
- エージェント経由のバックグラウンド起動ではウィンドウが画面に出ない場合があるため、通常ウィンドウ指定（`Start-Process ... -WindowStyle Normal`）を使うか、表示されない場合はユーザー自身の端末で `cd c:\Dev\FavecusPlayer` → `npm start` を案内する。

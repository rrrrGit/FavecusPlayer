# AI 開発用コード＆パラメータ早見表 (AI Code Map)

AI が機能追加・不具合修正・パラメータ調整を行う際、全ファイルを検索せずに**最短のトークン・ターン数で対象ファイルへ到達するための索引**です。
FavecusPlayer は **PC 版（Electron / Node.js）**・**端末共通 JS バンドル（Node / iOS JavaScriptCore）**・**iOS 版（SwiftUI）**・**Windows ネイティブ（C）** で構成されています。

---

## 1. アーキテクチャ概要と連動ポイント

- **PC 版エントリーポイント**: `src/main.cjs`（起動・状態管理・ウィンドウ制御）→ `src/main/ipc-*.cjs`（領域別 IPC 登録）→ `src/preloads/*.cjs` → `src/ui/`
- **端末共通 JS（正本）**: `scripts/build-shared-bundle.cjs` の `MODULES` 許可リストに含まれるファイル群を単一の `shared/dist/favecus-core.js`（Git 除外）へ束ね、iOS は `ios/FavecusPlayer/Core/SharedCore.swift` の `JSContext` で実行する。
  - **制約**: 共通 JS 内では非相対 `require` や許可リスト外モジュールへの依存はビルドエラーになる。`URL` / `atob` / `structuredClone` は `shared/runtime/prelude.js` から注入される。
  - **変更時の連動**: 共通 JS の移動・追加・仕様変更時は `scripts/build-shared-bundle.cjs`、`shared/runtime/fixture-runner.js`、`shared/fixtures/cases.json`（`node scripts/update-shared-fixtures.cjs`）、`.github/workflows/ios.yml` の監視対象を確認する。
- **iOS 版**: `ios/project.yml`（XcodeGen）で定義。App 拡張は持たない（AltStore の App ID 上限対策）。データ規則は `SharedCore` に委譲し、Swift は永続化・通信・再生・認証・UI を担当。
- **Windows ネイティブ**: `native/`（ランチャー `main.c`、タスクバー埋め込みプレイヤー `taskbar.c`）。
- **同期サーバー**: `supabase/schema.sql`（追記専用ログ `sync_changes`・`sync_meta`・RLS・`sync_compact`）と `supabase/realtime.sql`。

---

## 2. 機能領域別・中心ファイル早見表

### A. PC メインプロセス・IPC・Preload（`src/main.cjs`, `src/main/`, `src/preloads/`）
- `src/main.cjs`: 起動、データディレクトリ準備、`favecus://` プロトコル、各種 Store / Service 初期化、`Emit()`、自動リストスナップショット、再生ビュー制御
- `src/main/ipc-library.cjs`: ライブラリ操作・追加・取り込み・書き出し・サムネイル・iPhoneへ送る（`lan:run`）
- `src/main/ipc-player.cjs`: プレイヤー制御（子から親リスト全体を続けて再生する `player:play-in-parent` を含む）・出力デバイス・再生速度・おやすみタイマー・再生ビュー境界・メディア状態受信
- `src/main/ipc-queue.cjs`: 再生キューの並べ替え・追加・ジャンプ
- `src/main/ipc-downloads.cjs`: オフライン保存（DL 開始・停止・削除・自動保存・重複音声の件数/容量確認 `downloads:duplicate-summary`・整理 `downloads:organize-audio`・どのリストにもない保存データの確認 `downloads:unused-summary`・整理 `downloads:organize-unused`・曲を残して保存データを消す `downloads:saved-summary` / `downloads:remove-saved`）
- `src/main/ipc-lists.cjs`: 自動リスト・お気に入り・最近削除（ゴミ箱。`trash:restore` はIDまたはIDの配列を受け取る）
- `src/main/ipc-account.cjs`: アカウント・Bilibili ブラウザ・ヘルプ
- `src/main/ipc-system.cjs`: 同期（`sync:run`）・初期状態・再生統計・自動リスト設定・リスト表示設定・ライブラリ点検・ミニプレイヤー
- `src/preloads/`: `ui.cjs`（メイン画面橋渡し）、`media.cjs`（Bilibili 再生ビュー）、`browse.cjs`（内蔵ブラウザ）、`mini.cjs`（ミニプレイヤー）

### B. ライブラリ・階層・検索・自動リスト・ゴミ箱（`src/core/library/`, `src/ui/`）
- **共通 JS（iOS 共有）**:
  - `src/core/library/library-data.cjs`: v1〜v3 検証、`MAX_PLAYLISTS` / `MAX_ENTRIES`、`CleanText`、`FastParseBilibili`
  - `src/core/library/library-identity.cjs`: `IDENTITY_SCHEMA_VERSION`、`LibraryMediaKey` / `LibrarySyncKey` / `LibrarySyncKeyForms`、`PlanMediaIds`、`AuditIds`
  - `src/core/library/library-actions.cjs`: 階層・名前・並び順・曲削除/並べ替えの純粋な編集操作
  - `src/core/library/library-app.cjs`: iOS 側入口（`Open` / `Apply` / `Queue*` / `Transfer*` / `Search` / `ListSearch`（リスト内検索。規則は `library-tree.js` の `Rows`）等）
  - `src/core/library/auto-lists.cjs` / `auto-list-settings.cjs`: 自動リスト選出（よく聴く・最近追加・未再生・お気に入り・最近聴いた）と設定規則
  - `src/core/library/favorites-core.cjs` / `trash.cjs` / `library-audit.cjs`: お気に入り規則・ゴミ箱規則・ライブラリ点検
  - `src/ui/library-tree.js` / `library-search.js` / `entry-view.js`: 親子 DAG 検証・パンくず経路・削除ロック・検索/所在・表示並び替え
- **PC 専用（Node I/O）**:
  - `src/core/library/store.cjs`: `library.json` 読み書き・原子的保存・`DEFAULT_SETTINGS`・`ValidateSettings`
  - `src/core/library/addition-review.cjs` / `duplicates.cjs`: 追加確認・重複候補判定
  - `src/core/library/favorites.cjs` / `trash-store.cjs` / `auto-list-settings-store.cjs` / `list-views.cjs`: 端末内 JSON ストア群

### C. 再生・キュー・シャッフル・履歴・音量（`src/core/playback/`）
- **共通 JS**:
  - `src/core/playback/queue.cjs`: 再生キュー・リピート・シャッフル・履歴ジャンプ・手動割り込み
  - `src/core/playback/shuffle-weight.cjs`: 最終再生順位＋区分別回数中央値による重み付けシャッフル係数（`PROFILES`）
  - `src/core/playback/play-ledger.cjs` / `play-history.cjs`: 再生台帳・統計集計・履歴キー
- **PC 専用**:
  - `src/core/playback/playback.cjs` / `player-recovery.cjs`: メディア状態正規化・再生復旧
  - `src/core/playback/play-counts.cjs` / `play-history-store.cjs` / `play-time.cjs` / `play-time-store.cjs`: 再生回数・履歴・再生時間ストア
  - `src/core/playback/loudness.cjs` / `playback-speed.cjs` / `output-device.cjs` / `resume-point.cjs` / `sleep-timer.cjs`: 音量均一化・速度・出力先・再開位置・おやすみタイマー

### D. ダウンロード・オフライン保存（`src/core/downloads/`）
- `src/core/downloads/offline-library.cjs`: オフライン保存カタログ（layout 4）・同時 5 曲保存・DASH 映像/音声並列転送・音声動画統合・1 枚絵音声フォールバック・1 曲 1 枚サムネイル統一・`DeviceMedia` 投影
- `src/core/downloads/offline-layout.cjs`: 保存フォルダ配置（`media/<videoId>-p<part>`）・`SafeName`
- `src/core/downloads/offline-migration.cjs` / `offline-cleanup.cjs`: 旧レイアウト移行・不要ファイル整理（自動整理と、手動の `UnusedSummary` / `OrganizeUnused`）
- `src/core/downloads/saved-removal.cjs`: 曲をリストに残したまま、保存した動画・音声を消す（1曲・リスト・すべて。画面は `03-downloads.js` の `RemoveSavedPopup`）
- `src/core/downloads/duplicate-audio.cjs`: 動画内の音声健全性検証（FFmpeg 全パケット検査）・重複単独音声の件数/容量集計と安全整理
- `src/core/downloads/download-fetch.cjs` / `download-transfer.cjs` / `download-estimate.cjs`: 取得・ストリーム転送（45 秒無進捗タイムアウト）・容量見積り（スロースタート 3 並列）
- `src/core/downloads/download-errors.cjs`: `FP-DOWNLOAD-*` エラーコード分類・診断（Cookie/署名付き URL 除外）
- `src/core/downloads/thumbnail-refresh.cjs`: 保存済みの曲のサムネイルを、今の規則で裏で 1 曲ずつ選び直す（選んだ場面は 1080p までの配信から取得。差し替えは `offline-library.cjs` の `ReplaceCover` / `MarkCovers`）
- `src/core/downloads/auto-downloads.cjs` / `still-image-cache.cjs`: 自動ダウンロード管理・1 枚絵判定結果キャッシュ（原子的保存＋`.bak`）

### E. Bilibili・メディア識別・画像/サムネイル（`src/core/bilibili/`, `src/core/media/`）
- **Bilibili**:
  - `src/core/bilibili/urls.cjs`（共通）: URL 正規化、`ParseBilibili`、`PlayerURL`、`IsAllowedRemote`、`MEDIA_EXTENSIONS`
  - `src/core/bilibili/bilibili-resolve.cjs` / `bilibili-runtime.cjs`（共通）: 動画・ストリーム解決ロジック（`thumbnailVideo` / 1 枚絵判定・場面探し用 `probeVideo` の選定、曲の表紙 `CoverURL` を含む）
  - `src/core/bilibili/bilibili.cjs` / `bilibili-download.cjs` / `bilibili-browser.cjs` / `short-url.cjs`: アカウント、DL 通信、内蔵ブラウザ、短縮 URL 展開
- **メディア・サムネイル**:
  - `src/core/media/media-identity.cjs` / `device-media.cjs` / `mp4-sidx.cjs` / `title-cleanup.cjs`（共通）: `VideoIdentity` / `MediaKey` / `DownloadIdentity` / `SameVideo`、`DeviceMedia` 状態機械、MP4 sidx 解析・1 枚絵サンプリング/フレーム比較、曲名掃除
  - `src/core/media/thumbnail-rule.cjs`: サムネイルの選び方の規則（題名ロゴか人物がはっきり分かる画像を選ぶ。採点・候補・合格点）。`THUMBNAIL_RULE` を上げると、保存済みの曲を裏で選び直す
  - `src/core/media/scene-shots.cjs` / `scene-net.cjs` / `scene-net.json`: 動画の場面分け・鮮明さ・字幕の量・題名の切り抜き、題名ロゴ・会社ロゴ・人物の判別器（自作）と学習済みの重み（PC/iOS 共通）
  - `src/core/media/scene-scan.cjs` / `scene-worker.cjs` / `thumbnail-picker.cjs` / `scene-picks.cjs`: 動画全体（0.5 秒ごと）の走査と決定（別スレッド）とその窓口、ローカル曲で選んだ時刻の記録
  - `src/core/media/anime-face.cjs` / `lbpcascade_animeface.json` / `windows-face.cjs` / `windows-face.ps1`: アニメ・イラストの顔検出（PC/iOS 共通カスケード）、実写の顔検出（Windows 標準機能を PowerShell の補助プロセスで使用。.ps1 は ASCII のみ）
  - `src/core/media/song-covers.cjs`: PCに追加した音声ファイルの曲の、自分で選んだサムネイル（選べるのはPC版だけ。IPC は `library:song-cover`、画面は `03-downloads.js` の `ChooseSongCover`。iPhoneへは `lan-share.cjs` の `covers` で渡し、iPhone版は `ArtworkStore.swift` の `setOwnCover` が `song-covers/` に置く）
  - `src/core/media/thumbnail.cjs` / `dash-frame.cjs` / `still-image.cjs`: 1 曲 1 枚キャッシュ（一覧の 16:9 の枠への収め方は `src/ui/list-artwork.js` の `ShowsWhole` と iPhone版 `Components.swift` の `PlaylistCover`）・画質の点数、保存直後のサムネイルの決定（`ImproveDownloadedThumbnail`、高画質の 1 場面の部分取得）、1 枚絵動画の 2 段階 Range 判別
  - `src/core/media/shared-cover.cjs`（共通）/ `shared-cover-store.cjs`（PC 専用）: 端末間で共有するサムネイルの決定（何ミリ秒の場面か・切り抜く範囲・規則の版）の形と優先順位、受け取った決定の保存と送る行。優先順位を変えるときは `supabase/schema.sql` の `sync_thumbnails_before` と `SharedCover.swift` も直す
  - `src/core/media/media-channel.cjs` / `media-duration.cjs` / `media-tags.cjs`: ローカルメディア配信・長さ計測・タグ読み取り

### F. 端末間同期・Supabase（`src/core/sync/`, `supabase/`）
- **共通 JS**:
  - `src/core/sync/sync-clock.cjs` / `sync-order.cjs`: HLC（ハイブリッド論理時計）、分数インデックス並び順キー
  - `src/core/sync/sync-state.cjs` / `sync-merge.cjs` / `sync-library.cjs`: レコード（`playlist`/`edge`/`track`/`alias`）の LWW マージ、循環切断・`ROOT` 化・復旧リスト・上限保留、既存 JSON 相互変換
  - `src/core/sync/sync-engine.cjs` / `sync-runtime.cjs` / `sync-supabase.cjs` / `sync-session.cjs` / `sync-statefile.cjs` / `sync-counts.cjs`: Pull/Push/Compact、Supabase REST/Auth クライアント、再生回数・お気に入り・再生履歴・自動消去単語・サムネイルに選んだ場面の同期（`sync-counts.cjs`）
- **PC 専用**:
  - `src/core/sync/sync-service.cjs` / `sync-storage.cjs` / `sync-realtime.cjs`: `sync/state.json`・`sync/config.json`・`sync/session.bin`（`safeStorage` 暗号化）の運用、定期同期、Realtime 更新通知購読
- **DB スキーマ**: `supabase/schema.sql`, `supabase/realtime.sql`

### G. インポート・エクスポート・ZIP/FVPA（`src/core/transfer/`）
- **共通 JS**: `library-transfer.cjs`（取り込み・書き出しの規則。届いたファイルを「ファイルのない曲」へ入れる `PlanFill`、同じリストの判定 `IdenticalIds`）, `library-share.cjs`, `library-json.cjs`, `import-identity.cjs`
- **PC 専用**: `library-archive.cjs`, `offline-archive.cjs`, `zip.cjs`, `folder-scan.cjs`, `audio-import.cjs`（WMA 変換等）
- **同じWi-Fiでの受け渡し（PC→iPhone）**: PC側 `lan-share.cjs`（HTTPSの待ち受け。状態は画面へ `lan` イベントで通知）, `lan-certificate.cjs`（自己署名の証明書）, `qr-code.cjs`（QRコード）。iPhone側 `LanClient.swift`（QRコードの中身 `LanLink`・通信・証明書の照合）, `LanReceiver.swift`（調べる・選ぶ・受け取る）, `LanViews.swift`（画面）。どの曲へ入れるかは `library-app.cjs` の `TransferFills`。約束は `docs/DESIGN.md` の「同じWi-Fiでの受け渡し」

### H. 永続化・デスクトップ統合・Windows ネイティブ（`src/core/storage/`, `src/core/desktop/`, `native/`）
- `src/core/storage/`: `json-file.cjs`（原子的保存・`.bak`）、`files.cjs`（`MediaResponse`）、`data-migration.cjs`（`PrepareDataDirectory`）
- `src/core/desktop/`: `taskbar-player.cjs`, `mini-player.cjs`, `thumbar.cjs`, `discord.cjs`, `media-keys.cjs`, `background-mode.cjs`, `track-notice.cjs`, `window-placement.cjs`, `windows-identity.cjs`, `releases.cjs`, `crash-diagnostics.cjs`
- `native/`: `main.c`（ランチャー）、`config.h`（`ELECTRON_FOLDER`）、`taskbar.c` / `taskbar-api.h` / `taskbar-model.h` / `taskbar-render.h` / `volume-panel.h` / `winapi.h`（タスクバー埋め込みプレイヤー）

### I. PC 版レンダラー UI（`src/ui/`）
`src/ui/index.html` で classic script として以下の順に読み込む（ビルド不要、グローバル共有）：
1. **補助モジュール**: `preview.js` → `keybindings.js` → `transport-model.js` → `playlist-reader.js` → `queue-follow.js` → `queue-drag.js` → `list-artwork.js` → `entry-view.js` → `library-tree.js` → `home-view.js` → `library-search.js` → `tree-view.js` → `parent-picker.js`
2. **メイン画面分割（`src/ui/app/`）**:
   - `01-core.js`: 状態・`Action()`・おやすみタイマー・お気に入り・自動リスト・モーダル基本・通知（**`Action()` の同期開始を維持**）
   - `01-popup.js`: 独自のポップアップの共通部品（`OpenPopup`・`OpenMenu`・`Chips`・`Switch`・`Confirm`・`TipButton`・`DressSelects`）。同時に開くのは1つだけ。動画に重なるときは `PopupCovers()` を見て `SendBounds()` が動画を隠す
   - `02-add.js`: 曲・リスト追加、既存の曲、リストの編集（`ListMenu`）・作成（`NewList`）・並べ替え・鍵・移動
   - `03-downloads.js`: 保存の印（`SavedState` / `PaintSavedBadge`。iPhone版は `Components.swift` の `SavedMark`）と操作、1曲の保存（`SaveEntryPopup`）、曲のメニュー（`EntryMenu`。「•••」と右クリックで共通）、移動
   - `04-settings.js`: アカウント・設定・同期・各種設定画面
   - `05-bulk.js`: 複数選択・一括操作
   - `05-insights.js`: 自動リスト設定・再生の記録・重複とリンク切れ
   - `05-transfer.js`: プレイリスト URL・取り込み・書き出し・iPhoneへ送る
   - `06-navigation-menus.js`: 曲の所在・再生中ジャンプ・代表単一サムネイル・パンくず遷移
   - `07-list-view.js`: 再生キュー・曲一覧・ホーム・全体描画
3. **終端**: `src/ui/app.js`（プレイヤー表示、`SendBounds()` による `WebContentsView` 退避制御、転送バー、イベント接続）
- **その他画面・資産**: `style.css`, `icons.svg`（絵文字禁止・SVG 統一）, `mini.html/js/css`, `browse.html/js/css`, `local.html/js`

### J. iOS 版（`ios/FavecusPlayer/`）
- **エントリー・設定・診断**: `FavecusPlayerApp.swift`, `AppInfo.swift`, `ios/project.yml`
- **Core**: `SharedCore.swift`（JSContext 実行・JSON 文字列 I/O）, `AtomicJsonFile.swift`, `ErrorText.swift`, `PCM16Buffer.swift`
- **Library**: `LibraryStore.swift`（JSON 文字列正本・`.bak` 復旧）, `LibraryModel.swift`, `LibraryTab.swift`, `LibraryViews.swift`, `LibraryComponents.swift`, `Components.swift`, `DownloadsTab.swift`（保存のタブ）, `SettingsTab.swift`（設定の一覧と `SettingsRoute`）, `SettingsPages.swift`（再生・保存・共有メニュー・語句・サムネイルのページ）, `TroublePage.swift`（動作の記録のコピー）, `PlaylistDetailView.swift`, `PlaylistDetailParts.swift`, `Popup.swift`（押した場所のそばに出す共通のポップアップ。メニュー・確認・短い入力はこれを使う）, `Controls.swift`（選択肢・スイッチ・入力欄・設定の行などの共通部品）, `SongMenu.swift`（曲の「…」）, `PlaylistMenus.swift`（リストの「…」・所在・並べ替え・新しいリスト）, `PlaylistSheets.swift`（移動とコピー・選んで追加・まとめて保存のシート）, `AddSongs.swift`（曲の追加）, `SaveFeedbackViews.swift`（トースト・保存の知らせ）, `Insights.swift` / `InsightsViews.swift`, `TrashStore.swift` / `TrashView.swift`, `AutoLists.swift`, `LibrarySearch.swift`, `ListViewStore.swift`, `AuditViews.swift`, `ClipboardLink.swift`, `Theme.swift`
- **Playback**: `PlaybackEngine.swift`（`+Queue.swift` / `+SessionExtras.swift` / `+Views.swift`）, `PlayerBackend.swift`, `SystemAudio.swift`, `FullPlayerView.swift`, `MiniPlayerView.swift`, `PlayerMenus.swift`, `VideoViews.swift`, `FavoritesStore.swift`, `FavoriteToggle.swift`, `PlayCountStore.swift`, `ResumeStore.swift`, `PlaybackSpeed.swift`, `SleepTimer.swift`, `VolumeLeveling.swift`, `LevelSample.swift`（補正前後の試聴）, `LevelTap.h`（1倍を超える増幅。`project.yml` のブリッジヘッダー）, `PlaybackShortcuts.swift`
- **Downloads**: `DownloadService.swift`（保存した動画の形式の記録 `codec` / `codecNote`、`+MediaAndCache.swift`、`+Cleanup.swift`＝参照のない保存データ・サムネイルの確認・整理、最大 4 曲同時の有界待機キュー・停滞自動回復・サムネイル並列更新、`+Thumbnails.swift`＝保存済みのサムネイルを裏で 1 曲ずつ選び直す）, `MediaDownloader.swift`, `MediaProcessor.swift`（`verifyVideoAudioIntact`）, `BackgroundTransfers.swift`, `AutoDownloadStore.swift`, `DeviceMedia.swift`
- **Bilibili / Artwork**: `BilibiliService.swift`, `BilibiliAccount.swift`, `BilibiliHost.swift` / `ThumbnailRule.swift`（サムネイルの選び方。`thumbnail-rule.cjs` と同じ規則で、`cases.json` の `Thumbnail*` で照合。片方を変えたら両方と版数を直す）, `SceneShots.swift` / `SceneNet.swift`（場面分けと判別器。`scene-shots.cjs` / `scene-net.cjs` と同じ計算で、`scenes.json` で照合）, `SceneScan.swift`（表紙・動画の読み取りと決定。専用の列で 1 件ずつ）, `SharedCover.swift`（ほかの端末が選んだ場面。`shared-cover.cjs` と同じ規則で、`cases.json` の `SharedCover*` で照合。受け取った決定の保存とまとめ送り）, `ArtworkStore.swift`（曲ごとの決定結果 `Pick`・差し替え、`+Analysis.swift`＝場面の画像の用意と高画質化、1 曲 1 枚 `covers/` 統一・中央 1:1 固定・同時 6 デコード）, `RowThumbnails.swift`（一覧の行・再生キューのサムネイル。行ごとに届ける・先読み）, `AnimeFaceDetector.swift`, `DashFrameFetcher.swift`, `StillImageDetector.swift`（1 枚絵 2 段階判定＋`StillImageCache`）
- **Sync / Transfer / Alarm**: `SyncCoordinator.swift`, `SyncCore.swift`, `StoreSyncHost.swift`, `KeychainVault.swift`, `SyncViews.swift` / `TransferService.swift`, `ImportCoordinator.swift`, `ExportService.swift`, `TransferViews.swift`（書き出しと取り込みの画面）, `LanClient.swift` / `LanReceiver.swift` / `LanViews.swift`（同じWi-FiのPCから受け取る）, `Fvpa.swift`, `ZipArchive.swift`, `ZipWriter.swift`, `MediaShareFile.swift` / `Alarm/*`（AlarmKit・通知。`AlarmViews.swift` の `AlarmTroublePage` で登録の状態を確かめて直す）

---

## 3. 主要パラメータ・定数・スキーマ仕様早見表

| 領域 | 項目・定数 | 値 / 仕様 | 定義場所 |
| --- | --- | --- | --- |
| **ライブラリ** | 上限 | `MAX_PLAYLISTS = 999`, `MAX_ENTRIES = 10000` | `src/core/library/library-data.cjs` |
| **ライブラリ** | スキーマ版 | `version: 3`, `identityVersion: 2`（`IDENTITY_SCHEMA_VERSION`） | `library-data.cjs`, `library-identity.cjs` |
| **ライブラリ** | 文字数・長さ上限 | 曲名 `CleanText` 180 文字、リスト名 60 文字、`duration` 最大 604800 秒 | `src/core/library/library-data.cjs` |
| **識別** | `SyncMediaKey` | `bili:<BV>:p<パート>` / `bili-av:<aid>:p<パート>` / ローカルは `null` | `src/core/library/library-identity.cjs` |
| **同期** | バージョン・保持 | `syncVersion = 1`、Tombstone 保持 **90 日** | `src/core/sync/sync-state.cjs` |
| **同期** | 通信・再試行 | Push 500 件/回、Pull 1000 件/頁、PC 再試行: 1 時間毎 / 保存 1.5 秒後 / 起動 5 秒後、Compact 1 日 1 回 | `sync-supabase.cjs`, `sync-service.cjs` |
| **シャッフル** | 重みプロファイル | `normal` (`k:1, boost:1`) / `favorite` (`k:1.3, boost:1.1`) / `reduced` (`k:0.8, boost:0.85`) | `src/core/playback/shuffle-weight.cjs` |
| **PC 既定設定** | `DEFAULT_SETTINGS` | `weightedShuffle: true`, `volumeLeveling: true`, `mergeAudioVideo: true`, `audioForStillVideo: true`, `taskbarWidth: 500`, `sidebarWidth: 218`, `volume: 1` 等 | `src/core/library/store.cjs` |
| **オフライン** | 保存配置・並列・エラー | `media/<videoId>-p<part>`、PC 同時 5 曲 / iOS 有界キュー同時 4 曲、`FP-DOWNLOAD-*`（14 種） | `offline-layout.cjs`, `offline-library.cjs`, `DownloadService.swift`, `download-errors.cjs` |
| **ZIP / FVPA** | 共有アーカイブ | 外側無圧縮（method 0, 4GB+ ZIP64）、内側 `playlists.fvpa` は `FVPA0002`（AES-256-GCM、上限 32MB）。`FVPA0001` は iOS 未対応 | `library-archive.cjs`, `library-transfer.cjs`, `Fvpa.swift` |
| **永続ファイル** | PC (`userData`) | `library.json`（正本）, `shared-covers.json`（受け取ったサムネイルの決定。消えても受け取り直す）, `sync/state.json`, `sync/config.json`, `sync/session.bin`（`safeStorage`）, `lan-share.bin`（iPhoneへ送るときの鍵と合言葉。`safeStorage`。消えたらQRコードを読み直す） | `store.cjs`, `sync-storage.cjs`, `lan-share.cjs` |
| **永続ファイル** | iOS | `Application Support/FavecusPlayer/library.json`（+ `.bak`）, `shared-covers.json`, 認証は `KeychainVault` | `LibraryStore.swift`, `KeychainVault.swift` |
| **UI テスト制約** | 回帰対象 | `.queue-timeline` 高さ指定、`#now-title` の `title` は曲名のみ、`SendBounds()` 5 経路退避 | `.agents/rules/pc-ui-and-renderer.md` |

---

## 4. テスト・検証・ビルド早見表

- **Node テスト（`test/`）**: 機能別ディレクトリ構成（`npm test` または個別 `node --test <file>`）
  - `desktop/`・`downloads/`・`integration/`・`library/`・`media/`・`playback/`・`sync/`・`transfer/`・`ui/`・`updates/`
  - テスト補助: `test/support/`（`env.cjs`, `fake-supabase.cjs`, `source.cjs`, `scenes.cjs`＝合成の絵と動画、`dom.cjs`＝簡易DOM、`ui-harness.cjs`＝画面全体を読み込む試験の土台）
  - C ネイティブテスト: `test/native/`（`launcher-native.c`, `native-startup.c`, `taskbar-native.c`）
- **端末共通フィクスチャ**: `shared/fixtures/cases.json`（Node の `test/integration/shared-runtime.test.cjs` と iOS の `SharedCoreTests.swift` の両方で一致検証）、`shared/fixtures/scenes.json`（場面分け・判別器・顔検出の合成の絵と期待値。更新は `node scripts/update-shared-fixtures.cjs --write`。iOS は `SceneTests.swift`）
- **iOS テスト**: `ios/FavecusPlayerTests/*Tests.swift`（GitHub Actions `.github/workflows/ios.yml` で実行）
- **自動実行（GitHub Actions、`release/v*` への push）**:
  - `.github/workflows/node-tests.yml`: 共通バンドルの生成・構文検査・Node 全テスト（Linux）。`src/`・`test/`・`shared/`・`scripts/`・`package*.json` の変更で動く。成果物なし
  - `.github/workflows/ios.yml`: iPhone 版のビルドと XCTest（macOS）。`ios/`・`shared/` と、iPhone 版が使う `src/` のファイルの変更で動く
  - `.github/workflows/windows-build.yml`: Setup / Patch の生成と検証。手動実行（とそのファイル自身の変更）のみ
- **主要スクリプト（`scripts/`）**:
  - `node scripts/check.cjs`: 静的チェック
  - `node scripts/build-shared-bundle.cjs`: `shared/dist/favecus-core.js` 生成
  - `node scripts/update-shared-fixtures.cjs`: 共通テスト期待値再生成
  - `node scripts/preview.cjs`: PC UI プレビュー確認
  - `node scripts/lan-test-server.cjs`: PC版の待ち受けを `127.0.0.1` で立て、iOS の `LanTests.swift` がつなぐ（`ios.yml`）
  - `python3 scripts/build-windows.py` / `verify-windows.py` / `package-release.py` / `audit-release.py`: Windows ビルド・検証・リリース梱包
  - `python3 scripts/test-taskbar-native.py` / `test-windows-startup.py`: ネイティブテスト

---

## 5. 更新ルール

以下の変更を行った際は、**同じ作業ステップ内で本ファイルも更新**してください。
1. ソースファイル・iOS ファイル・ネイティブファイル・テスト・スクリプトの**新規追加・削除・移動**
2. `scripts/build-shared-bundle.cjs` の共通バンドル対象モジュールの追加・削除
3. `src/main/ipc-*.cjs` や `src/ui/app/*.js` の責務分割・読み込み順の変更
4. 第 3 節に記載した上限値・スキーマバージョン・既定設定・同期/シャッフル/アーカイブ仕様の変更

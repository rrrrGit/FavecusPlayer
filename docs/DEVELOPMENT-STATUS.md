# FavecusPlayer 開発状況

更新日：2026-12-11（日本時間）
対象：v0.7.9（開発中） / `release/v0.7.9`
現在地：v0.7.8 は公開済み（タグ `v0.7.8` = `9ae353d`）・`main` 統合済み（`f30cd4f`）で、旧作業ブランチは削除。`release/v0.7.9` を作成して版数を `0.7.9` へ更新。プレイリスト表示の改善 案1は実装済み（下記）。ほかのスタック項目は未着手。`docs/CHANGELOG.md` の `0.7.9` 節は、変更内容が決まった後（梱包前）に追加する。

## v0.7.9 プレイリスト表示の改善 案1「現在地と所属」（PC・iPhone・2026-12-07 着手）
- 目的：いまどのリストにいるかと、その動画がどのリストにあるかを画面で分かるようにする（表示のみ。保存形式・ID・階層・並び順は変えない）。
- 範囲：PCは上部の経路表示（クリックで移動）と曲の行の「Nリスト」。iPhoneはリスト名の上の経路、検索結果のフルの経路、曲の行の「Nリスト」。
- 見送り（案2・案3）：子リストのタイル表示、見取り図。
- 実装済み：所在の規則は共通JS（`library-search.js` の `Places`、`library-app.cjs` の `SongPlaces`。`mediaId` で同一判定し、同じリスト内の重複は1件）。PC・iPhoneとも上記の範囲を実装。
- 仕様上の制限：2つの親を持つ共有の子は、どちらから開いても最初の親の経路を表示する（PCの「↑」と同じ）。
- 検証：`npm test` 736件（724 pass / 0 fail / 12 skip）・`check.cjs`。PCは開発用プレビューで経路・「Nリスト」・一覧を確認。iPhoneは GitHub Actions `iOS build` で確認。未検証：Windows版の実アプリ、iPhone実機の画面と操作、大きなライブラリでの iPhone の応答。

## v0.7.9 予定・スタック（未着手・2026-12-07 記録）
- **iPhone 版：プレイリスト再生ボタンの紫色化**
  - 現状：プレイリスト詳細画面の再生ボタンが白背景＋黒アイコンで味気ない（隣のシャッフルボタンは紫系）。
  - 目標：アプリらしい紫色へ変更する（UI 変更時はプレビュー提示）。
- **iPhone 版：子プレイリスト保有曲数の別色表示**
  - 現状：自身（直下）に登録曲がなく子プレイリスト以下に楽曲を持つリストでも、一覧上は `0曲` とだけ表示される。
  - 目標：子孫プレイリストが楽曲を持つ場合、その曲数が別色で見えるようにする（例：紫色 `10` : `0曲` のような表記。実装時に詳細デザインをプレビュー確認）。
- **iPhone 版：共有ボタンを押しても無反応になる不具合の調査・修正**
  - 現状：共有ボタンを押しても共有シート等のアクションが表示されない（画面録画で再現報告あり、着手時に `MediaSharePresenter` / 表示元 ViewController 等を調査）。
- **iPhone 版：アラーム音選択画面のプレイリスト階層（親子関係維持）選択＋横断検索**
  - 要望：アラーム音の選択画面をプレイリスト単位（親子関係をそのまま維持）で辿って選べるようにする。検索時はすべてのプレイリストを横断してヒットするようにする。
- **iPhone 版（必要に応じて共通検討）：保存絞り込みの拡張・静止画動画（OST等）の音声のみ保存対策・子プレイリストの絞り込み連動**
  - 現状：「曲の並べ替え・絞り込み」の「保存」フィルタが限定的（`すべて` / `未保存だけ` 等）で、保存状態に応じた細かい絞り込みができない。また、絞り込み適用時も対象曲を含まない子プレイリストが表示されたままになる。
  - 課題・目標：
    - 保存フィルタをカスタム拡張する（例：未保存・保存済み・音声のみ保存・動画保存済み 等）。
    - OST のような画面に動きがない動画は 720p 動画ではなく音声のみで保存し、通常の動画は 720p 動画で保存したいという運用課題に対し、良い解決策を設計・検討する。
    - 「保存済みのみ」「未保存のみ」などの絞り込みを行った際、条件に合う曲を含む子プレイリスト（子孫含む）のみを子一覧へ表示する。
- **iPhone 版：並び替え機能での子プレイリスト並び替え対応**
  - 現状：プレイリスト内の並び替え機能で対象になるのはそのプレイリスト内の楽曲のみで、子プレイリストの並び替えが行えない（PC 版では対応済み）。
  - 目標：PC 版と同様に子プレイリストも並び替えられるようにする。
- **iPhone 版：動画フルスクリーン画面のオーバーレイ調整**
  - 下部シークバーの黒半透明帯が画面下端から少し浮いているのを解消する。
  - 右上の「画面いっぱい」の説明文（テキスト）および下部の「下へスワイプで戻る・ダブルタップやピンチで拡大切替」の説明文を削除する。
  - 上部の動画タイトル付近にも、下部と同様の黒い半透明背景を付けて視認性を上げる。
- **iPhone 版：再生キューの赤い削除（`−`）ボタンの常時表示を解消**
  - 現状：再生キューの待機曲すべてに赤い `−` ボタンが常時表示されている。
  - 目標：常時は表示せず、左スワイプ操作時などにのみ削除ボタンが出るようにする（並べ替え操作との両立も確認）。
- **iPhone 版（＋「曲の情報」削除は対象範囲確認）：曲メニューの並び順変更・共有入り口の一本化・「曲の情報」機能の削除**
  - 並び順変更：上から `再生` 〜 `保存／保存削除` までは維持し、共有ボタンの上に `曲名を変更`・`別のリストへ移動`・`別のリストへ追加` を配置する。
  - 共有の一本化：「動画を共有・ファイルに保存」「音声を共有・ファイルに保存」を 1 つの入口へまとめ、動画／音声の保存状況に応じてポップアップ内で共有対象を選べるようにする。
  - 「曲の情報（アーティスト・タグ・メモ・チャプター）」の削除：メニュー項目だけでなく機能自体をコード側からも削除する（着手時に iPhone 版／PC 版・既存データ後方互換の扱いを確認）。
- **保存方式の見直し（動画保存時の音声重複保存の解消・既存音声の再利用）**
  - 現状：動画保存と音声保存が別管理のため、動画を保存済みでも別途音声保存ができ、同一曲で動画・音声の両方が重複保存され得る。
  - 目標：
    - 動画を保存していれば音声も保存済み扱いとし、動画と音声を二重に保存できない仕様へ変更する（動画保存から音声再生・共有・既存二重保存データの扱い・PC 版との整合を着手時に設計）。
    - すでに音声が保存済みの曲について動画を保存しようとした際、音声を再ダウンロードせず既存の保存済み音声データをそのまま映像ストリームと合成（mux）して動画保存に再利用できないか検討・設計する（DASH 映像のみ取得＋既存 `.m4a` 合成・互換性・失敗時フォールバック・完了後の旧単独音声整理等を確認）。
- **iPhone 版：プレイリスト三点リーダー「サムネイルを取得」の更新選択ポップアップ化（子プレイリスト対象トグル付き）**
  - 現状：設定画面「サムネイルの更新・管理」にある「古いサムネイルを削除してすべて更新」「未取得のサムネイルのみ取得」が、プレイリスト単位からは選べない。
  - 目標：プレイリスト三点リーダーの「サムネイルを取得」を押した際、選択ポップアップ（またはシート）で「古いサムネイルを削除してすべて更新」「未取得のサムネイルのみ取得」を選べるようにし、あわせて「子プレイリストも対象にする」トグルを提供する。
- **iPhone 版：プレイリスト名変更の編集モード統合（三点リーダー「名前を変更」の廃止）**
  - 現状：プレイリスト三点リーダー内に独立した「名前を変更」メニューがある。
  - 目標：三点リーダーから「名前を変更」メニューを削除し、「編集（曲の並べ替え・削除）」を押した編集モード中にプレイリスト名の先頭へペンマークを表示して、そこをタップすると名前を変更できるようにする。
- **iPhone 版：通知OFF・集中モード時は鳴らないアラーム設定（通常通知モード切替・2026-12-11 追加）**
  - 背景：AlarmKit はシステム仕様上、通知OFF・集中モード・消音でも鳴る。
  - 目標：アラーム単位（または設定）でローカル通知（`UNUserNotificationCenter`）方式へ切り替え、通知OFF／集中モード時は鳴らない運用を選べるようにする（30秒単発・バナー表示など通知側の制約も含めて設計）。
- **再生キューでのサムネイル表示（2026-12-11 追加）**
  - 目標：再生キュー一覧の各曲にサムネイルを表示する（iPhone 版中心、必要に応じ PC 版も確認）。
- **プレイリストのロック（鍵）保護と子プレイリスト一括削除（PC・iPhone・2026-12-11 追加）**
  - 目標：
    - プレイリストに鍵（ロック）をかけ、自身および配下の子プレイリストの削除を防止できるようにする。
    - プレイリスト削除時に子プレイリストもまとめて削除できる選択肢を追加する（ロック保護された子孫がある場合は保護）。
- **プレイリスト表示形式の見直し（PC・iPhone・2026-12-11 追加）**
  - 背景：深い階層・1階層あたり100件超の子プレイリストがある構成で、現在の表示形式に限界を感じている。
  - 目標：より見やすく移動しやすい表示案（パンくず兄弟ジャンプ・表示密度切替＋頭文字インデックス・ピン留め・2ペイン等）を検討し、方針決定後に実装。
- **お気に入りの逆：シャッフル出現頻度を下げる機能（PC・iPhone 共通・2026-12-11 追加）**
  - 目標：あまり好きではない曲のシャッフル抽選重みを下げるボタンを追加する（「バッド」ではない柔らかい名称・アイコンと重み倍率を検討・決定して実装）。
- **iPhone 版：特定操作時に PiP から戻らなくなる不具合の調査・修正（2026-12-11 追加）**
  - 現状：ユーザー提供の画面録画（`ScreenRecording_12-07-2026_19-50-39_1.mov`）の手順で PiP から戻らない事象が発生。着手時に録画と `PictureInPictureBridge` / `VideoViews.swift` 等を調査。
- **iPhone 版：フルプレイヤー画面で動画保存中の状態表示（2026-12-11 追加）**
  - 現状：フルプレイヤー右上の `...` メニューから「動画を保存 (720p)」を押しても、その画面上で保存中であることが分からない。
  - 目標：保存開始後、フルプレイヤー画面上にスピナーや進捗表示を出して保存中であることが一目で分かるようにする。

## v0.7.8 iPhone ホーム画面プレイリストカードの当たり判定修正と 2 列 16:10 横長カード化（2026-12-07）
- **症状**：ホーム画面の 3 列正方形カードで、中央カード（例：`EroGameSongs`）の右端 `>` 矢印付近をタップしても右隣のカード（例：`冴えカノ`）が開いてしまう。
- **原因**：`FocusedCoverImage` で 16:9 画像を拡大して `.clipped()` していたが、SwiftUI の `.clipped()` / `.clipShape()` は見た目だけを切り抜きタップ当たり判定を切り抜かないため、右隣カードの拡大画像が左右に約 40% はみ出して左隣カードの `>` 矢印上までタップを奪っていた（カードボタンにもタップ領域用の `.contentShape` がなかった）。
- **変更内容**：
  - `ios/FavecusPlayer/Library/Components.swift`：`FocusedCoverImage` の拡大画像本体へ `.allowsHitTesting(false)` を付与し、外枠へ `.clipped().contentShape(Rectangle())` を明示。`SquareCover` に `aspectRatio: CGFloat = 1` と `.clipped().contentShape(Rectangle())` を追加。
  - `ios/FavecusPlayer/Library/LibraryTab.swift`：ホームのグリッドを 2 列・16:10 横長カードへ変更し、カード・ボタン・ドラッグ対象へ `.contentShape(RoundedRectangle(cornerRadius: 10))` を明示して当たり判定を厳密にカード枠内へ限定。
  - `ios/FavecusPlayerTests/ArtworkTests.swift`：`SquareCover`（16:10・1920×1080 画像）のサイズ検証テストを追加。
- **検証**：インタラクティブ HTML プレビュー（修正前バグ再現・案A/B/C比較）でユーザーと方針確定。Push 後に GitHub Actions `iOS build`（XcodeGen・Swift ビルド・シミュレーター XCTest・unsigned IPA）で確認予定。未検証：iPhone 実機でのカード端タップ操作と長押し並べ替え。

## v0.7.8 iPhone サムネイルの一括削除＆全曲再更新機能（設定画面・2026-12-07）
- **背景・目的**：旧版で保存された 640px 上限の表紙や旧 `frames/`（videoshot）・旧 `video-frames/` が残っていると既取得扱いになり、最新の高画質（最大 1920px）＋スマートクロップ焦点へ更新されなかった。曲本体・プレイリスト・保存済み動画／音声には一切触れずに、古いサムネイルキャッシュをすべて削除して全曲を再取得・再生成できる機能を追加。
- **変更内容**：
  - `ios/FavecusPlayer/Artwork/ArtworkStore.swift`：アプリ管理下の 4 ディレクトリ（`thumbnails/`・`video-frames/`・旧 `frames/`・`focus/`）内の `.jpg` / `.json` / `.none` の通常ファイルだけを対象とする `cacheSummary()` と `clearAll()`（進行中 `inFlight` のキャンセル＋メモリキャッシュ／焦点キャッシュ／不在キーのリセット＋`revision` 更新）を追加。
  - `ios/FavecusPlayer/Downloads/DownloadService.swift`：`ArtworkRefreshState`、`rebuildAllArtwork(entries:mediaDirectory:clearExisting:)`、`cancelArtworkRefresh()` を追加。`clearExisting: true` では `artworkPostChain` キャンセル完了後に `clearAll()` で古い画像を全削除し、重複動画キーを 1 回にまとめてローカル動画抽出・Bilibili 最新表紙取得（負荷配慮間隔・制限時は安全停止して途中再開可能）を順次実行。`ensureFrame` / `ensureFrames` も旧 `frames/` のみではスキップしないよう補正。
  - `ios/FavecusPlayer/Library/OtherTabs.swift`：設定タブの「データ」に「サムネイルの更新・管理」（`ArtworkRefreshView`）を追加。キャッシュ件数／容量表示、「古いサムネイルを削除してすべて更新」（確認ダイアログ付き）、「未取得のサムネイルのみ取得」（中断・制限停止後の再開用）、実行中の進捗バー・曲名・中止ボタンを実装。
  - `ios/FavecusPlayerTests/ArtworkTests.swift`：`clearAll()` の全キャッシュ削除と非管理ファイル／保存済みメディア保護テスト、および `rebuildAllArtwork` による旧画像削除→1280px 表紙置換・重複排除テストを追加。
- **検証**：一時領域に確認用 HTML プレビューを作成。Push 後に GitHub Actions `iOS build`（XcodeGen・Swift ビルド・シミュレーター XCTest・unsigned IPA）で確認予定。未検証：iPhone 実機での実ライブラリ全曲更新および Bilibili 実通信。

## v0.7.8 iPhone アラーム範囲選択で左右ハンドル（丸つまみ）が画面外へ消える不具合の修正（2026-12-07）
- **症状**：アラーム範囲選択画面（`AlarmRangeEditor`）で、拡大波形の左右の丸つまみ・縦線・ミニマップ両端の文言／時間・開始／終了時刻・保存ボタンの左右端が画面外へ押し出されて見えなくなっていた。
- **原因**：`AlarmRangeEditor` のルート `ZStack` に背景ビュー（`AlarmRangeBackdrop`）を直接配置しており、16:9 高画質サムネイルに対するフレーム未制約の `.scaledToFill()` が `ZStack` と本体 `VStack` の横幅を画面幅の数倍に押し広げていた。また、曲の先頭（0秒）・末尾では長尺曲スクロール端が `x = 0` / `viewportWidth` に張り付いて丸つまみが半分欠ける状態だった。
- **変更内容**：
  - `ios/FavecusPlayer/Alarm/AlarmSoundViews.swift`：`AlarmRangeBackdrop` を `VStack` の `.background` へ移し、背景画像も `Color.clear.overlay { ... }.clipped()` へ収めて親の横幅に影響しないように修正。
  - `ios/FavecusPlayer/Alarm/AudioWaveform.swift`：`AlarmRangeState` に端余白 `edgeMarginSeconds = 3.0` と `ensuringHandlesVisible()` を追加し、曲の先頭・末尾や最大 30 秒伸縮時でも左右の丸つまみが画面内に収まるように調整。
  - `ios/FavecusPlayerTests/AlarmSoundTests.swift`：1920×1080（16:9）背景画像時の `UIHostingController.sizeThatFits` 横幅非膨張テストと、先頭・末尾・伸縮時のハンドル座標テストを追加。
- **検証**：一時領域に確認用 HTML プレビューを作成。Push 後に GitHub Actions `iOS build`（XcodeGen・Swift ビルド・シミュレーター XCTest）で確認予定。未検証：iPhone 実機でのドラッグ操作感と表示。

## v0.7.8 ダウンロード失敗時の自動再試行（5秒待機・最大4回）と HTTP 403 候補切替・バッチ継続（PC・iPhone・2026-12-07）
- **背景・課題**：iPhone 版の配信取得（`BackgroundTransfers` / `MediaDownloader`）では HTTP 403 が `refused` 扱いになっていたため、別候補 URL（`backupUrl`）すら試さず即失敗し `batchStopped = true` で後続曲の保存もすべて中断していた。PC 版でも API 側の HTTP 403 でバッチ全体が中断し、配信側の全候補 403 時も配信 URL の再取得や待機再試行を行わず即失敗していた。
- **共通・PC 版**：
  - `src/core/bilibili-download.cjs`・`src/core/bilibili-runtime.cjs`：HTTP 403 を `stopBatch`（全体即時停止）から外し、明確な認証切れ・レート制限・リスク制御（`401` / `412` / `429`・API コード `-101` / `-352` / `-412` / `-509`）のみ従来どおり即時停止を維持。
  - `src/core/offline-library.cjs`：`ShouldRetryDownload` と曲単位の再試行ループ（既定 `retryDelayMs = 5000`, `maxRetries = 4`・初回＋4 回＝計 5 回）を追加。HTTP 403・5xx・一時通信障害時は「再試行待機中（N/4回目）」を表示して 5 秒待機後に配信 URL の解決（`resolve`）から通常手順で再実行し、待機中キャンセルにも即応答。上限回数失敗時はその曲のみ正式にエラー（`FP-DOWNLOAD-HTTP` 等）として記録し、後続曲の保存を継続する。
- **iPhone 版**：
  - `ios/FavecusPlayer/Bilibili/BilibiliService.swift`：`BilibiliError.failed` に `httpStatus` を保持。
  - `ios/FavecusPlayer/Downloads/BackgroundTransfers.swift`・`MediaDownloader.swift`：配信 CDN の `refused` を `401` / `412` / `429` に限定し、HTTP 403 は PC 版と同じく次の候補 URL（`backupUrl`）へフォールバック。`StreamStatus.failed(..., refused:, retryable:)` と `DownloadJob`（`retryCount` / `requestedHeight`・旧 JSON 後方互換デコード）を追加。
  - `ios/FavecusPlayer/Downloads/DownloadService.swift`・`OtherTabs.swift`・`PlaylistSaveSheet.swift`：`begin`（API 解決）と `evaluate`→`scheduleRetry`（配信転送）の両方で 5 秒待機・最大 4 回（計 5 回）まで配信 URL の再解決から自動再試行し、待機中は「再試行待機中（N/4回目）」を表示・キャンセル即応答。上限超過時はその曲だけ `.failed` に確定し、`saveAll` の後続曲は中断せず継続。
- **検証**：`node scripts/build-shared-bundle.cjs`・`node scripts/check.cjs`（223 JS ファイル OK）・全 Node テスト（`test/*.test.cjs`：732 件中 719 pass / 0 fail / 13 環境スキップ、追加テスト含む）で確認。Push 後に GitHub Actions（`Windows build` / `iOS build`）で iOS ビルド・XCTest を確認予定。未検証：Windows 実 GUI・iPhone 実機・Bilibili 実通信での HTTP 403 再試行挙動。

## v0.7.7 版数更新とアプリ全体の動作最適化・`simplify-code` 再実行（Step A〜D・2026-12-07）
- **版数更新（`0.7.6` → `0.7.7`）**：`package.json`・`package-lock.json`・`ios/project.yml`・`ios/FavecusPlayer/AppInfo.swift`・`src/ui/index.html` を `0.7.7` へ更新。
- **Step A（Core JS・共通ランタイム最適化、`c38fa4f`）**：
  - `offline-library.cjs`（`RecordIndex` による `Find`/`TrackPath` の $O(1)$ 化、`AtomicJSON` 二重直列化回避）・`sync-session.cjs`（浅い CoW `CloneDevice`）・`sync-merge.cjs`（`DeepEqual` 短絡比較）・`short-url.cjs`（レスポンス破棄・正規表現整理）・`song-notes-store.cjs`（`Object.create(null)`・重複正規化削減）・`dash-frame.cjs`（`loadHeader` 失敗時キャッシュ解除）・`store.cjs`（保存直後の `referenceCache` 反映・不要 `PlanMediaIds` 削除）・`library-data.cjs`（正規 Bilibili URL の高速パース）・`shared/runtime/prelude.js`（1 パス UTF-8 / 128 テーブル `atob`）・`bilibili-resolve.cjs`（MD5 定数巻き上げ・候補事前ソート）・`bilibili.cjs`（`Details` の `inFlight` 統合＋LRU）・`anime-face.cjs`（バイリニア X 補間テーブル・1 パス輝度パッチ）・`thumbnail.cjs`（`med` から `tiny` 生成・`FrameQuality` 1 パス化・LRU 昇格）・`play-ledger.cjs` / `play-history.cjs` / `sync-library.cjs` / `discord.cjs` / `library-actions.cjs` / `sync-service.cjs` を最適化。
- **Step B（Windows Main / IPC / UI JS 最適化、`2d4c62c`）**：
  - `src/main.cjs`：`LoadThumbnail` のオフライン保存参照とオンライン既存キャッシュ時の不要な `pending` 抑止を修正、`appAssetNames` `Set` 化、`HasPlayableEntry` 軽量化、`presenceTimer` の有効時限定稼働、`DisposeActiveServices` 共通化。
  - `src/main/ipc-library.cjs`・`src/ui/library-tree.js`・`src/ui/entry-view.js`・`src/ui/app/05-bulk.js`・`05-notes.js`・`06-list-view.js`・`src/ui/app.js`・`home-view.js`・`tree-view.js`・`icons.svg`：`Intl.Collator` 遅延キャッシュとソートキー事前計算、選択トグル時の全走査回避、`RenderEntries` の `liveEntries` マップ化、DOM バッチ追記・未使用シンボル削除。
- **Step C（iOS Media / Artwork / Downloads / Playback / Alarm / Transfer 最適化、`b0bcf02`）**：
  - `BilibiliHost.swift`（Cookie ヘッダーキャッシュ）・`ZipArchive.swift`（`zlib.crc32` ネイティブ化）・`Insights.swift`（`jstCalendar`・`monthRegex` 静的化）・`DashFrameFetcher.swift`（`FileHandle` 逐次書込・`Set` 化）・`ArtworkStore.swift`（`NSCache` 64 MB コスト上限・不在キー負キャッシュ・非同期書込とデコード）・`AnimeFaceDetector.swift`（X 補間テーブル事前計算）・`AlarmViews.swift` / `AlarmSoundViews.swift` / `AlarmSoundMaker.swift` / `AlarmService.swift`（ピッカー内一括画像読込の遅延化・背景ブラー分離・ハプティクス再利用・`Task.yield`・移行済みフラグキャッシュ・期限切れ単発アラームの一括保存）・`BackgroundTransfers.swift`（`jobsCache`・150ms 進捗間引き）・`DownloadService.swift`（`entryKeys` 再利用・サムネイル後処理の直列化・`trimCache` バックグラウンド化）・`PlaybackEngine.swift`（$O(1)$ `entryIndex`）・`TransferService.swift` / `MediaShareFile.swift`（正規表現・`CharacterSet` 静的化）。
- **Step D（iOS SwiftUI / Library / Sync / App 最適化）**：
  - `LibraryModel.swift`（`LibraryDocument.playlist(_:)` の $O(1)$ 索引化と `flattenedChoices()` 共通化）・`Components.swift`（`ServicesObserver` から `downloads.$progress` 除外、`SongRow.extra` の遅延クロージャ化、`ArtworkTile` 未使用引数削除）・`PlaylistDetailView.swift`（`HeroScrollTracker`＋`PinnedPlaylistBar` 分離でスクロール中のリスト全体再描画を解消、フィルタ／選択集計の重複排除）・`MiniPlayerView.swift` / `FullPlayerView.swift`（`PlaybackProgress` 購読をシークバー／進捗バー子ビューへ隔離）・`OtherTabs.swift`（`DownloadsList` スナップショット集計の進捗独立化）・`LibraryViews.swift` / `FavecusPlayerApp.swift`（起動時二重 `refreshKeys` 抑止・ショートカット準備の既存キャッシュ再利用・エイリアス変換共通化）・`SyncCoordinator.swift`（`signedInCache`・デバウンス共通化・重複 `invalidateSession` 削除）・`LibraryStore.swift`（`mediaFiles` 同値ガード）・`LibraryTab.swift` / `AutoLists.swift` / `AddSongSheet.swift` / `BulkViews.swift`（不要引数・未使用プロパティ・重複 DFS 削除）。
- **最終再検査と修正**：アプリ全体（JS 層・Swift 層）の再検査で Critical 0 件を確認。検出した 6 点（`src/main.cjs`＋`src/core/thumbnail.cjs` の `HasCached` によるキャッシュキー一致化、`offline-library.cjs` の配列コピー削減、`03-downloads.js` の未使用分岐除去、`LibraryViews.swift` の `downloads.isStarted` ガード、`ArtworkStore.swift` の同一キー `fetch` 合流、`PlaybackEngine.swift` `countKeys` の `cachedSyncKey` 再利用）を修正。
- **iPhone 版再生キューの履歴さかのぼり対応**：`src/core/queue.cjs`（`JumpToHistory`）・`src/core/library-app.cjs`（`QueueList` へ `history` 追加・`QueueJumpHistory`）・`shared/runtime/fixture-runner.js`・`scripts/build-shared-bundle.cjs`・`PlaybackEngine.swift`（`queueHistory`）・`PlaybackEngine+Queue.swift`（`playQueuedHistory`）・`FullPlayerView.swift`（`QueuePanel` 上部へ「再生済み」一覧と `ScrollViewReader` による初期位置合わせを追加）を実装。
- **検証**：`node scripts/build-shared-bundle.cjs`・`node scripts/check.cjs`・全 Node テスト（`test/*.test.cjs`）・GitHub Actions（`Windows build` / `iOS build`）で確認。未検証：Windows 実 GUI・iPhone 実機・Bilibili／Supabase 実通信。

## v0.7.7 低画質動画・音声のみ保存時の 1080p サムネイル部分取得と 1920px 上限化（PC・iPhone・2026-12-07）
- **目的**：360p/720p 保存や音声のみ保存でも、動画全体をダウンロードせずに 1080p 相当の高画質サムネイルを得られるようにし、保存解像度上限を 1920px へ統一する。
- **共通 JS**：
  - `src/core/mp4-sidx.cjs`（新規）・`scripts/build-shared-bundle.cjs`：ISO BMFF（fMP4）の `sidx` ボックス解析（v0/v1）・目標秒数セグメント選択（`PickSegment`）・音声保存表紙不良時の代表 3 時点（`RepresentativeSeconds`）を純 JS で実装。
  - `src/core/bilibili-resolve.cjs`：`SelectStreams` の DASH 応答に `segment_base` 付きの 1080p 以下最高画質ストリーム情報（`thumbnailVideo`）を添付（既存の保存ストリーム選択・非 DASH 互換は維持）。
- **PC 版**：
  - `src/core/dash-frame.cjs`（新規）：Cookie 非送信・許可 CDN のみの HTTP `Range` で `init`＋`sidx`（1 回）と選択 1 セグメントのみを取得し 1920px JPEG 切り出しを行う `CreateDashFrameExtractor` と、動画保存（ローカル 2 段階探索→勝った 1 箇所のみ 1080p Range 取得）・音声保存案 2（表紙正常時は追加通信ゼロ、表紙未取得／不良時のみ代表 3 時点を 1080p Range 取得）を統合した `ImproveDownloadedThumbnail` を追加。
  - `src/core/thumbnail.cjs`・`src/core/offline-library.cjs`・`src/main.cjs`：`LocalImage` 上限を 1920px 化（候補走査は 720px で高速化し採用 1 コマのみ 1920px）、`SaveEntry` 完了時に高画質サムネイルを原子保存し `thumbnailImproved` を記録して再生時の低画質上書きを防止。`test/dash-frame.test.cjs` を追加。
- **iPhone 版**：
  - `ios/FavecusPlayer/Artwork/DashFrameFetcher.swift`（新規）：PC 版と同一規則の純 Swift `sidx` パーサー・HTTP `Range` 取得・`AVAssetImageGenerator` 1920px デコードを追加。
  - `ios/FavecusPlayer/Bilibili/BilibiliService.swift`・`BackgroundTransfers.swift`・`ArtworkStore.swift`・`DownloadService.swift`：保存上限 `maxSavedSide` を 640px→1920px（表紙取得上限 4 MB）へ引き上げ、`prepareForDownloadedVideo`（勝った 1 箇所を 1080p Range 差し替え）と `prepareForDownloadedAudio`（案 2：表紙不良時のみ代表 3 時点を 1080p Range 取得）を接続。`ios/FavecusPlayerTests/ArtworkTests.swift` へテストを追加。
- **検証**：`node scripts/build-shared-bundle.cjs`・`node scripts/check.cjs`・全 Node テスト（`test/*.test.cjs`）・GitHub Actions（`Windows build` / `iOS build`）で確認。未検証：Bilibili 実通信（実 1080p DASH `Range` 取得）・Windows 実 GUI・iPhone 実機表示。

## v0.7.7 プレイリストのカスタム画像機能を削除（PC・共通コア・iPhone・2026-12-07）
- **方針**：サムネイル高画質化＋共通スマートクロップへ統一したため、残存していたプレイリストのカスタム画像機能（`icon` 検証・保存・iPhone 側デコード表示）を機能ごと削除。既存の `library.json` や旧バックアップに `icon` フィールドが残っていても読み込みエラーにせず安全に無視し、次回保存時に除去する後方互換を維持。
- **変更内容**：
  - 削除：`src/core/playlist-icon.cjs`、`src/core/playlist-icon-data.cjs`。
  - 共通・PC：`src/core/library-data.cjs`・`library-actions.cjs`・`store.cjs`・`sync-library.cjs`・`sync-merge.cjs`・`sync-session.cjs`・`scripts/build-shared-bundle.cjs`・`shared/runtime/fixture-runner.js`・`shared/fixtures/cases.json` から `icon` / `ValidateIcon` 処理を除去（`test/infra.test.cjs`・`test/new-core-060.test.cjs`・`test/sync-service.test.cjs` を更新し、旧データ `icon` の安全な無視テストを追加）。
  - iPhone：`ios/FavecusPlayer/Library/Components.swift`（`PlaylistIcon` と `firstCoverInfo` のカスタム画像優先分岐を削除）・`ios/FavecusPlayer/Library/LibraryModel.swift`（`PlaylistItem.icon` を削除）。
- **検証**：`node scripts/build-shared-bundle.cjs`・`node scripts/check.cjs`（220 JS ファイル OK）・全 Node テスト（722 件中 709 pass / 0 fail / 13 環境スキップ）・GitHub Actions（`Windows build` / `iOS build`）で確認。
- **見送り判断（2026-12-07）**：実ライブラリ 40 曲計測の結果を踏まえ、歌詞表示（LRCLIB 正当ヒット 10%）およびアーティスト・タグ自動補完／検索／ブラウズ／同期（MusicBrainz 正当ヒット 57.5%）はいずれも v0.7.7 では見送りとした。

## v0.7.7 第3優先：共通 プレイリスト単位の自動オフライン保存（端末ごと独立設定・2026-12-07）
- **方針**：端末ごとに独立して設定を保持（同期スキーマ変更なし・既存データ無破壊）。プレイリストごとに「オフ / 音声を自動保存 / 動画を自動保存」＋「子リストも含める」を選べ、起動時・曲追加時・同期反映時・設定変更時（iPhone は Wi-Fi 復帰時も）に未保存の Bilibili 曲だけを自動で保存キューへ投入。手動 DL 進行中や手動キャンセル後は割り込まず、オフにしても保存済みファイルは削除しない。
- **PC 版**：
  - `src/core/auto-downloads.cjs`（新規）：`userData/auto-downloads.json` の原子保存（`.bak`・破損時退避）と未保存バッチ抽出（`NextPendingBatch`・セッション内重複試行防止）を実装。
  - `src/main.cjs` / `src/main/ipc-downloads.cjs` / `src/main/ipc-library.cjs` / `src/preloads/ui.cjs` / `src/ui/app/02-add.js`：スケジューラ（`ScheduleAutoDownload`）を起動・曲追加・同期反映・設定変更へ接続し、プレイリスト編集モーダル（`ListMenu`）に自動オフライン保存設定（形式・画質・子リスト含む）を追加。`test/auto-downloads.test.cjs` を追加。
- **iPhone 版**：
  - `ios/FavecusPlayer/Downloads/AutoDownloadStore.swift`（新規）：`Application Support/FavecusPlayer/auto-downloads.json` の原子保存、`NWPathMonitor` による Wi-Fi 監視（`WiFiStatusMonitor`）、`PlaylistAutoDownloadSheet` を実装。
  - `ios/FavecusPlayer/Downloads/DownloadService.swift` / `FavecusPlayerApp.swift` / `PlaylistDetailView.swift`：`scheduleAutoDownload` を起動・前面復帰・曲追加・同期反映・Wi-Fi 復帰へ接続（「Wi-Fi 接続時のみ保存」と「動画の画質」設定を厳守）し、プレイリスト右上メニューへ「自動オフライン保存」を追加。`ios/FavecusPlayerTests/AutoDownloadTests.swift` を追加。
- **検証**：`node scripts/check.cjs`・全 Node テスト（`test/*.test.cjs`）・GitHub Actions（`Windows build` / `iOS build`）で確認。未検証：Windows 実 GUI・iPhone 実機での実 Bilibili 通信を伴う自動保存・Wi-Fi 切替挙動。

## v0.7.7 第2優先パック：PCタスクバーボタン＆曲変更通知・iPhone動画PiP・ショートカット再生アクション（2026-12-06）
- **PC 版：タスクバーホバー時のサムネイルツールバー ＆ 曲変更デスクトップ通知（既定 OFF）**：
  - `src/core/thumbar.cjs`（新規）：Windows タスクバーのサムネイルホバー時に「前の曲 / 再生・一時停止 / 次の曲」を表示する `ThumbarController` を追加（20×20 BGRA ビットマップアイコンをコード生成し、状態変化時のみ `win.setThumbarButtons` を更新）。
  - `src/core/track-notice.cjs`（新規）・`src/core/store.cjs`・`src/main.cjs`・`src/ui/app/04-settings.js`：「再生・表示」設定へ `trackChangeNotice`（既定 OFF）を追加し、バックグラウンド再生中に曲が切り替わったときのみ音なし（`silent: true`）のデスクトップ通知を表示・クリックで前面復帰するようにした。`test/thumbar-notice.test.cjs` を追加。
- **iPhone 版：動画の Picture-in-Picture（PiP・背面小窓再生）**：
  - `ios/FavecusPlayer/Playback/VideoViews.swift` / `FullPlayerView.swift`：`AVPictureInPictureController`（`canStartPictureInPictureAutomaticallyFromInline = true`）と `PictureInPictureBridge` を追加。動画モード再生中にホームへ戻ると自動 PiP、通常動画枠右下と全画面右上のボタンから手動 PiP 切替に対応。PiP 非アクティブ時（画面ロック等）は従来通り背面でレイヤーを外して音声再生を継続。
- **iPhone 版：ショートカット用再生アクション（App Intents・App ID 追加消費なし）**：
  - `ios/FavecusPlayer/Playback/PlaybackShortcuts.swift`（新規）・`FavecusPlayerApp.swift`（`prepareForShortcut`）：iOS「ショートカット」アプリへ「プレイリストを再生（シャッフル切替可）」「すべての曲を再生」「自動リストを再生（お気に入り・よく聴く曲・最近追加・未再生・最近聴いた曲）」「再生 / 一時停止」「曲を送る / 戻す」の 5 アクションを公開。`PlaybackTests.swift` へロジックテストを追加。
- **検証**：`node scripts/check.cjs`・全 Node テスト（`test/*.test.cjs`）・GitHub Actions（`Windows build` / `iOS build`）で確認。未検証：Windows 実 GUI（タスクバーホバー／通知表示）、iPhone 実機での PiP 動作・ショートカットアプリ実行。

## v0.7.7 第1優先パック：キュー編集・リスト内検索・b23.tv展開・保存ファイル表示・一括動画保存・クロスフェード整理（2026-12-06）
- **共通：再生キュー個別削除・キュー全クリア**：
  - `src/core/queue.cjs`（`RemoveUpcoming` / `ClearUpcoming`、`dismissed`/`cleared` により `Sync` で勝手に復活しない制御）・`src/core/library-app.cjs`・`shared/runtime/fixture-runner.js`・`test/queue.test.cjs` を拡張。
  - PC 版：`src/main/ipc-queue.cjs`（`queue:remove` / `queue:clear`）・`src/preloads/ui.cjs`・`src/main.cjs`（`editableUpcoming`）・`src/ui/app/06-list-view.js`・`src/ui/style.css` へ「×（キューから外す）」「キューをクリア」を追加。
  - iPhone 版：`ios/FavecusPlayer/Playback/PlaybackEngine+Queue.swift`（`removeQueued` / `clearQueue`）・`FullPlayerView.swift`（`QueuePanel` の `.onDelete`＋「クリア」ボタン）を追加。
- **PC 版：`b23.tv` 短縮 URL 展開 ＆ 曲メニュー「保存ファイルをエクスプローラーで表示」**：
  - `src/core/short-url.cjs`（新規・Cookie 非送信・1 ホップ転送先が公式 Bilibili 動画ページのときのみ展開）を `src/main/ipc-library.cjs` の `library:prepare-add` へ接続。
  - `src/main/ipc-downloads.cjs`（`downloads:reveal`）・`src/preloads/ui.cjs`・`src/ui/app/03-downloads.js`（`EntryMenu`）へ保存済み動画／音声／ローカルファイルを `shell.showItemInFolder` で開く導線を追加。`test/short-url.test.cjs` を追加。
- **iPhone 版：プレイリスト内検索・一括選択バーの動画保存・クロスフェード削除**：
  - `ios/FavecusPlayer/Library/PlaylistDetailView.swift` にリスト内検索バー＋`PlaylistEntryFilter`（全角半角・かなカナ・空白 AND）を追加し、一括選択バーの「保存」ボタンから音声／動画保存を選べる確認ダイアログを追加。
  - 実効性が低く二重 `AVPlayer` を抱えていた iPhone 版クロスフェード機能（`Crossfade.swift` / `CrossfadeTests.swift` および `OtherTabs.swift` / `PlayerBackend.swift` / `PlaybackEngine*.swift` の関連処理）を削除し再生基盤を簡素化。`PlaybackTests.swift` へキュー削除・リスト内検索テストを追加。
- **検証**：`node scripts/build-shared-bundle.cjs`・`node scripts/check.cjs`・全 Node テスト（`test/*.test.cjs`）・GitHub Actions（`Windows build` / `iOS build`）で確認。未検証：Windows 実 GUI・Bilibili 実通信（`b23.tv` 実展開）・iPhone 実機操作。

## v0.7.7 iPhone 曲メニューからの保存済み動画・音声ファイル共有／ファイルアプリ保存（2026-12-06）
- **目的**：アプリ内サンドボックス（`Application Support`）に保存された動画（`.mp4`）・音声（`.m4a`）・ローカル曲ファイルを、既存データ構造を変えずに iOS 標準の共有シート（「ファイルに保存」「ビデオを保存」「AirDrop」等）から取り出せるようにする。
- **変更内容**：
  - `ios/FavecusPlayer/Transfer/MediaShareFile.swift`（新規）：曲名から安全なファイル名（例：`君色シグナル.mp4`・UTF-8 255 バイト上限対応）を生成して一時ディレクトリへ独立複製（APFS 上は Copy-on-Write）する `MediaShareFile` と、最前面 ViewController から `UIActivityViewController` を表示して終了後に一時フォルダを掃除する `MediaSharePresenter` を追加。
  - `ios/FavecusPlayer/Playback/PlaybackEngine.swift`：`localFile(for:)` を追加（パス区切り等を検証し実在ローカル曲の URL を返却）。
  - `ios/FavecusPlayer/Library/Components.swift`：`BiliSongRow` へ「動画を共有・ファイルに保存」「音声を共有・ファイルに保存」（それぞれ保存完了済みのとき表示）、`LocalSongRow` へ「ファイルを共有・ファイルに保存」を追加。
  - `ios/FavecusPlayerTests/MediaShareTests.swift`（新規）：ファイル名サニタイズ・独立複製・元ファイル保護・古い一時フォルダ自動掃除のテストを追加。
- **検証**：GitHub Actions `iOS build`（XcodeGen・Swift ビルド・シミュレーター XCTest・unsigned IPA）で確認予定。未検証：iPhone 実機での共有シート表示・「ファイルに保存」操作。

## v0.7.7 iPhone アラーム範囲選択の波形ドラッグ UI 刷新（2026-12-06）
- **目的**：従来の「開始位置・長さ」スライダー 2 本から、波形を見ながらサビ頭・範囲を直感的に合わせられるビジュアル区間選択 UI へ刷新する（App ID 追加消費なし・既存 `AlarmSound` データ形式維持）。
- **変更内容**：
  - `ios/FavecusPlayer/Alarm/AudioWaveform.swift`（新規）：保存済み音声／動画から 22.05 kHz モノラルで振幅波形をバックグラウンド抽出する `AudioWaveform` と、拡大波形スクロール・左右ハンドル伸縮（1〜30 秒）・全体ミニマップジャンプ・`−1秒/+1秒` 微調整・短尺曲対応の純粋計算 `AlarmRangeState` を追加。
  - `ios/FavecusPlayer/Alarm/AlarmSoundViews.swift` / `AlarmViews.swift`：`AlarmSongCatalog` へ `ArtworkStore` を接続し、`AlarmRangeEditor` をジャケット背景ぼかし＋正方形ジャケット（スマートクロップ焦点反映）＋全体ミニマップ＋拡大波形スクロール＋左右ミントハンドル＋再生位置連動試聴（`AVAudioPlayer` 不可の動画コンテナは `AVPlayer` フォールバック）＋下部フル幅保存ボタンへ刷新。
  - `ios/FavecusPlayerTests/AlarmSoundTests.swift`：実 WAV 波形強弱抽出テストと `AlarmRangeState` のスクロール／ハンドル／ミニマップ／微調整／短尺曲境界テストを追加。
- **検証**：インタラクティブ HTML プレビューで操作感・配色を確認。GitHub Actions `iOS build`（Run `47627422737`・XcodeGen・Swift ビルド・シミュレーター XCTest 全件・unsigned IPA）で通過確認。未検証：iPhone 実機でのドラッグ操作感と実曲波形表示。

## v0.7.7 iPhone アラーム鳴動時の音のこもり改善（2026-12-06）
- **症状**：通常再生・試聴では iPhone 本体スピーカーでもクリアだが、AlarmKit でのアラーム鳴動時だけ高域が抜けて遠くくぐもって聞こえる。
- **変更内容**：
  - `ios/FavecusPlayer/Alarm/AlarmSoundMaker.swift`：
    - 元トラックのサンプルレート（32〜48 kHz、主に 48 kHz / 44.1 kHz）をそのまま維持し、44.1 kHz 強制ダウンサンプリングを廃止（変換が必要なときも `AVSampleRateConverterAlgorithm_Mastering` を指定）。
    - `AVChannelLayoutKey`（`kAudioChannelLayoutTag_Stereo`）を CAF 出力へ明示。
    - アラーム専用 `.caf` 書き出し時のみ（元の保存曲ファイルは不変）、純 Swift の2次 IIR バイクワッドフィルタ `ClarityEQ`（120 Hz ハイパス＋3.5 kHz / +3.5 dB ハイシェルフ）を適用し、EQ＋フェードイン後の真のピークを −0.7 dBFS（0.92）へ 2 パス正規化して音割れなく明瞭度を補正。
  - `ios/FavecusPlayer/Alarm/AlarmService.swift`：`formatVersion = 2` と `Sounds/.sound-format-version` マーカーを導入し、アプリ起動後の `resync()` で旧フォーマットの既存アラーム音声（`.caf`）を 1 回だけ自動再生成・再予約するようにした。
  - `ios/FavecusPlayerTests/AlarmSoundTests.swift`：`ClarityEQ` の周波数応答・48 kHz 維持と音割れ防止正規化・`resync()` での 1 回限り自動移行テストを追加。
- **検証**：GitHub Actions `iOS build`（XcodeGen・Swift ビルド・シミュレーター XCTest・unsigned IPA）で確認。未検証：iPhone 実機での AlarmKit 実鳴動による聴感確認。

## v0.7.7 サムネイル採用方針の統一・共通LBPアニメ顔検出・2段階探索（案A）とスマートクロップ（2026-12-06）
- **方針統一（PC・iPhone とも表紙 `pic` 優先）**：オンライン曲・音声のみ保存曲では低解像度 `videoshot` 通信を行わず、高画質な表紙をそのまま採用。iPhone 版も `ArtworkStore` の優先順を `video-frames` → `covers` → 旧 `frames`（フォールバック読取のみ維持、既存ファイル非削除）へ変更し、大画面（ヒーロー・再生画面・ロック画面）の画質を改善。
- **PC・iPhone 共通の軽量アニメ顔検出（`lbpcascade_animeface`・MIT・86.8 KB）**：
  - `nagadomi/lbpcascade_animeface` の XML をコンパクト JSON（`src/core/lbpcascade_animeface.json`）へ変換して同梱（Windows `src/**/*` および `ios/project.yml` リソースで同一1ファイルを共有、ライセンス・出典・SHA-256 は `docs/ANIMEFACE-LICENSE.txt` と `docs/BUILD.md` に記録）。
  - 追加ネイティブランタイムなしで動作する純 JS 実装（`src/core/anime-face.cjs`）と同一ロジックの純 Swift 実装（`ios/FavecusPlayer/Artwork/AnimeFaceDetector.swift`）を追加。顔領域の鮮明度・コントラストによるぼかし誤検出除去および半透明フェード顔減点、高信頼顔のサイズ・信頼度評価、16:9 内の中央 1:1 ジャケット＋左右ぼかし帯（ピラーボックス）自動保護を備える。
- **ダウンロード済み動画・ローカル動画のベストコマ選定（案A・2段階探索 6→12候補）**：
  - 既存表紙を評価し、正常かつ「アニメ顔あり」または「中央 1:1 ジャケット」なら高画質な既存表紙を維持（動画抽出なし）。
  - 表紙なし・不良表紙（単色・暗転／白飛び＋字幕のみ・左右4:3黒帯／装飾帯の内側無地・ぼかし／白フェード・低スコア）・または「顔なし＆非ジャケット表紙」（イントロの空・背景など）のときは、動画から第1段階 6 候補（`[0.15, 0.28, 0.41, 0.54, 0.67, 0.80]`）を抽出し、アニメ顔が 0 件のときのみ第2段階 6 候補（`[0.21, 0.34, 0.47, 0.60, 0.73, 0.86]`・最大 12 候補）を追加探索。既存表紙が正常な場合は高画質ボーナス `+15` を加えた点数勝負で最良の 1 枚を採用し、16:9 表示・1:1 切り抜きともにその元画像を参照する（`src/core/thumbnail.cjs` `Thumbnails.Improve` / `AnalyzeImage` / `CandidateStages`、`ios/FavecusPlayer/Artwork/ArtworkStore.swift` `prepareForDownloadedVideo` / `bestFrame` / `analyzeImage`）。
- **正方形・ヒーロー枠のスマートクロップ（ダウンロード済み動画＋ローカル動画に限定）**：
  - PC・iPhone とも優先順を「中央 1:1 ジャケット保護 → LBP アニメ顔重心／主役顔 → （iOSのみ実写向け `VNDetectFaceRectanglesRequest` 補助）→ 実正方形窓＋四隅ロゴ減点＋中央 +12% ガードのヒューリスティック」へ統一。未ダウンロード曲は中央クロップ維持、ロック画面アートワーク比率は変更なし。
- **検証**：実ダウンロード済み動画 200 本（重複表紙除外）でプレビュー比較検証を実施。`node scripts/check.cjs`・全 Node テスト（`test/*.test.cjs`）・`ios/FavecusPlayerTests/ArtworkTests.swift` を含む GitHub Actions `iOS build` / `Windows build` で確認。未検証：iPhone 実機・Windows 実 GUI での実動画ダウンロード後の切り抜き見た目。

## v0.7.7 アプリ全体のコード最適化（`simplify-code` 4観点・2026-12-06）
- **目的**：既存データ・保存形式・UI・操作挙動を完全に保ったまま、v0.7.7 差分・共通JS/コア層・Windows Main/UI 層・iOS Swift 層の重複・$O(N^2)$・不要再計算・コンパイラ警告・テスト不整合を整理。
- **v0.7.7 差分＋CI修正（`771e09e`）**：`NativeConcurrencyTests.swift` から削除済み `BackgroundRefreshCancellation` のテストを除去し、`AlarmService.swift`（未使用カウンタ）・`ClipboardLink.swift`（`NSDataDetector` 静的キャッシュ化）・`AddSongSheet.swift`（`canAdd` 集約・`playlistChoices` 重複走査削減）・`FullPlayerView.swift`（未使用 `coordinateSpace` 削除・`fullscreenDragProgress` 集約・`toggleNoteTask` キャンセル）・`SystemAudio.swift`（`AVAudioSessionInterruptionReasonKey` 置換・`likeCommand` 変化時のみ反映）・`SyncCore.swift`（`@preconcurrency import JavaScriptCore`・`installHost` 整理）・`store.cjs`・`sync-counts.cjs` を整理。
- **共通JS・コア層（12件）**：`sync-library.cjs`（`Materialize` エイリアス検証の $O(M^2) \to O(M)$ 化・`Set` 化）・`sync-state.cjs`（`ParseId` 逆引きテーブル化）・`sync-engine.cjs`（`MemorySyncRepository.PushNow` の毎回全レコード複製解消）・`library-identity.cjs`（`LibrarySyncKeyForms` 二重計算解消）・`library-app.cjs`（削除以外での二重 `JSON.parse` 抑止）・`library-actions.cjs`／`store.cjs`（`keyOf` 括り出し・`TransferMany` マップ化）・`library-archive.cjs`（`Prepare`/`Commit` の URL/ID `Set` 化）・`trash.cjs`（`Restore` 1パス集計）・`offline-cleanup.cjs`（`Flush` 内の毎回全体再検証解消）・`offline-library.cjs`（`ReadIndex` 1回読込・`Reuse` `Cover` 重複回避・`Snapshot` エイリアス未登録時の再計算回避）・`bilibili-download.cjs`（`ViewQuery` 再利用）。
- **Windows Main/UI 層（12件＋バグ修正1件）**：`ui/library-tree.js`（`ids.length <= 1` 早期リターン・`Intl.Collator` 遅延キャッシュ・`WalkFromMap` 共有）・`ui/app.js`（再生中の不要な `PlaybackEntries()` 回避・長さ取得済み行の `durationObserver.unobserve`）・`ui/app/01-core.js`／`04-settings.js`（`SetTitle` の前面時 `closest` 走査回避と同値スキップ・`SetIcon` 同値スキップ）・`ui/app/05-bulk.js`（`BulkRemove` $O(N^2)$ 解消）・`ui/app/06-list-view.js`（`PlayingRow` `RawWalk` 化・`Render` 重複集計削減）・`ui/tree-view.js`（`parentsByChild` 必要時のみ構築）・`main.cjs`（`AutoEntries` 必要分のみ複製・`RunWithQueueRollback` 共通化・`OpenAccount` 二重 `accounts` 送信解消・`MakeContext()` への `get sync()` 追加で `titleCleanupWords` 変更時の即時 `ScheduleExtras()` 契約を修復）・`main/ipc-library.cjs`（`PublishLibraryUpdate` 共通化）。
- **iOS Swift 層（12件＋補足）**：`ClipboardLink.swift`（`pasteboardHasLink` の `withCheckedContinuation` 復元）・`MediaProcessor.swift`／`TrashStore.swift`／`ResumeStore.swift`／`BackgroundTransfers.swift`＋`DownloadTests.swift`（Swift 6 / 非推奨 API 警告 4種解消）・`LibraryTab.swift`／`PlaylistDetailView.swift`／`Components.swift`／`OtherTabs.swift`（SwiftUI `body` 内の重複走査・メニュー配列先行生成の削減、`DownloadsList`/`SleepTimer` のキャンセル後ガード）・`FavoritesStore.swift`（正規表現静的キャッシュ）・`TrashStore.swift`／`LibraryStore.swift`（`ISO8601DateFormatter` 再利用）・`SyncCoordinator.swift`（未使用 `observer` 削除）・`SyncCoordinator`/`StoreSyncHost`/`PlayCountStore`/`Insights` の `AtomicJsonFile` 統一。
- **検証**：`node scripts/build-shared-bundle.cjs`・`node scripts/check.cjs`・全 Node テスト（`test/*.test.cjs`）および GitHub Actions（`iOS build`・`Windows build`）で確認。未検証：iPhone 実機・Windows 実 GUI・実 Supabase/Bilibili 通信。

## v0.7.7 稼働履歴の削除と自動消去単語（titleCleanupWords）の同期追加（2026-12-05）
- **稼働履歴の削除**：v0.7.6 で追加した iPhone 版アプリ稼働履歴（Supabase 未反映のため）を削除。`ActivityLogStore.swift`・`ActivityLogTests.swift` を削除し、`supabase/schema.sql`（`sync_activity_logs`）・`sync-supabase.cjs`・`sync-runtime.cjs`・`fixture-runner.js`・`build-shared-bundle.cjs`・`fake-supabase.cjs`・`sync-supabase.test.cjs`・`ios/project.yml`（`fetch` / `BGTaskSchedulerPermittedIdentifiers`）・`FavecusPlayerApp.swift`・`SyncCoordinator.swift`・`AlarmService.swift` から関連コードを除去。
- **自動消去単語（`titleCleanupWords`）の同期追加**：
  - `supabase/schema.sql`：新テーブル `public.sync_title_words`（`words jsonb`・`updated_at bigint`・LWW トリガー・未来時刻クランプ・RLS）を追加（既存テーブル無変更・再実行安全）。
  - 共通 JS：`sync-supabase.cjs`（`GetTitleWords` / `PutTitleWords`）・`sync-counts.cjs`（`SyncTitleWordsBlock`、既存 PC の `at=0` 登録語句も初回同期で自動送信）・`sync-runtime.cjs`・`library-actions.cjs`（`title-cleanup-words`）・`library-app.cjs`（`Apply` で `settings.titleCleanupWords` の `TitleCleaner` を自動適用）を追加。
  - PC 版：`store.cjs` に `titleCleanupWordsUpdatedAt` を追加し、`main.cjs` の `SyncService.extras.titleWords` と `ipc-library.cjs` の `ScheduleExtras()` を接続。
  - iPhone 版：`LibraryModel.swift`・`LibraryStore.swift`・`SyncCore.swift`・`StoreSyncHost.swift`・`FavecusPlayerApp.swift` を接続し、設定タブ「データ」に「自動消去単語」（`TitleCleanupWordsView`）を追加。
- **検証**：`node scripts/build-shared-bundle.cjs`・`node scripts/check.cjs`・同期／ライブラリ Node テストで確認。未検証：macOS/Xcode での Swift ビルド・XCTest（Push 後の CI 待ち）、PC⇔iPhone 実機同期（実 Supabase への適用は下記）。
- **実 Supabase への適用（2026-12-07）**：適用前の本番定義は v0.7.5 の `schema.sql` と一致。HEAD の `schema.sql` 全体を SQL Editor で実行し成功（`sync_title_words` の追加、`sync_compact`・`sync_prefs_before` の更新）。適用後に11テーブルの RLS・権限・既存行数の不変、関数本体のハッシュ一致、トリガーを確認。使用量は Free 枠内（DB 6%・Egress 1%未満・MAU 1）、Advisor はエラー0（Security 警告4、Performance 警告24・情報1）。未検証：PC⇔iPhone 実機同期。

## v0.7.7 iPhone 下部UIがミニプレイヤーに隠れる不具合の修正（2026-12-05）
- **症状**：再生中に設定画面の「バージョン」やアラーム一覧の末尾など、各画面の最下部 UI がミニプレイヤー（`MiniPlayerBar`）の裏に隠れてスクロールしても止まらない状態になっていた。
- **原因**：各タブの `NavigationStack` の外側に `.safeAreaInset(edge: .bottom)` で `MiniPlayerBar` を重ねていたため、内部の `List` / `ScrollView` の下部スクロール余白へミニプレイヤーの高さが反映されなかった。
- **変更内容**：
  - `ios/FavecusPlayer/Library/LibraryViews.swift`：`.miniPlayer(...)` を `safeAreaInset(edge: .bottom)` から `VStack(spacing: 0)` に変更し、`NavigationStack` と `MiniPlayerBar` の領域を上下に分離。どのタブ・遷移先でも末尾がミニプレイヤーの上端で確実に止まるようにした。
  - `ios/FavecusPlayer/Library/LibraryComponents.swift`：`AddSongButton` に入れていたミニプレイヤー回避用の固定持ち上げ（`lift: 72`）を除去し、二重に浮くのを防いだ。
- **検証**：画面録画で原因箇所を特定・差分確認。Swift ビルド・XCTest は `release/v0.7.7` Push 後の GitHub Actions（`iOS build`）で確認予定。未検証：iPhone 実機での各タブ末尾スクロールと `+` ボタン位置。

## v0.7.7 iPhone ロック画面プレイヤーにお気に入りボタン・プレイリスト名表示を追加（2026-12-05）
- **目的**：ロック画面の Now Playing（拡大・コンパクト両表示）の 2 行目にプレイリスト名を表示し、再生ボタン付近にお気に入りボタン（`MPRemoteCommandCenter.likeCommand`）を追加する（アーティスト名・アートワーク比率・前後ボタンは現状維持）。
- **変更内容**：
  - `ios/FavecusPlayer/Playback/SystemAudio.swift`：`SystemAudioHooks.update` に `subtitle`（`MPMediaItemPropertyArtist` として 2 行目にプレイリスト名を設定）と `favorite`（`likeCommand.isEnabled` / `isActive` を同期）を追加し、`PlaybackControls` に `toggleFavorite()` を追加。
  - `ios/FavecusPlayer/Playback/PlaybackEngine.swift`：再生中の曲のプレイリスト名取得・メディアキーキャッシュによるお気に入り状態同期・`toggleFavorite()`・アプリ内お気に入り変更時の即時 `refresh()` 連動を追加。
  - `ios/FavecusPlayerTests/PlaybackTests.swift`：`FakeSystemAudio` でプレイリスト名配信とお気に入りトグルの双方向同期を検証するテストを追加。
- **検証**：HTML プレビューで仕様確認。Swift ビルド・XCTest は `release/v0.7.7` Push 後の GitHub Actions（`iOS build`）で確認予定。未検証：iPhone 実機ロック画面での `likeCommand` 表示・タップ動作。

## v0.7.7 iPhone アラーム鳴動画面のタイトル曲名表示（2026-12-05）
- **目的**：iOS 26 `AlarmKit` のフルスクリーンアラーム画面（時刻の上のタイトル欄）に、設定した曲の曲名を表示する（ラベル設定時は「ラベル・曲名」、未設定時は「曲名」、曲なし時は「アラーム」）。
- **変更内容**：
  - `ios/FavecusPlayer/Alarm/AlarmScheduler.swift`：`AlarmAlertTitle.make(label:songTitle:)` を追加し、`AlarmScheduling.schedule` に `songTitle` 引数を追加して `AlarmKitScheduler` の `AlarmPresentation.Alert.title` へ反映。
  - `ios/FavecusPlayer/Alarm/AlarmSoundViews.swift` / `AlarmService.swift` / `FavecusPlayerApp.swift` / `AlarmDemo.swift`：`AlarmSongCatalog.title(forKey:)` と `AlarmService.soundTitle` を接続し、保存時・再同期時（ランダム再抽選含む）に曲名を渡すようにした。
  - `ios/FavecusPlayerTests/AlarmTests.swift`：`AlarmAlertTitle.make` の 4 パターンと `AlarmService.save` からの曲名受け渡しテストを追加。
- **検証**：HTML プレビューで確認。Swift ビルド・XCTest は `release/v0.7.7` Push 後の GitHub Actions（`iOS build`）で確認予定。未検証：iPhone 実機での AlarmKit 鳴動時の曲名表示（長い曲名の折り返し／省略含む）。

## v0.7.7 iPhone 動画全画面の表示ズレ修正・シームレス遷移改善（2026-12-05）
- **症状**：iPhone 版で動画を全画面にすると上 1/3 が黒く動画が下にズレて見切れ、全画面から戻るときに横向きで崩れた縦 UI が一瞬見えてから回転する違和感があった。
- **原因**：`FullPlayerView` の通常 UI 用 `VStack`（横画面で高さ 600pt 超へ膨らむ）に `.overlay` で全画面を重ねていたこと、通常画面と全画面で `VideoSurface` を別インスタンスで切り替えていたこと、`OrientationLock.set(.portrait)` がフェードアウト完了後の `onDisappear` で呼ばれていたこと。
- **変更内容**：
  - `ios/FavecusPlayer/Playback/FullPlayerView.swift`：ルート `ZStack` で通常 UI を画面枠内に収め、単一の `VideoSurface`（`sharedVideoLayer`）を通常表示枠（`.global` 座標基準）と全画面（`.ignoresSafeArea()` 100%）の間でスプリングアニメーション共有する構成へ変更。終了時は黒背景（`transitionBackdrop`）を維持したまま即座に `OrientationLock.set(.portrait)` を呼ぶことで、戻り時の横 UI 映り込みとガクつきを解消。
  - `ios/FavecusPlayer/Playback/VideoViews.swift`：`VideoSurface` に `videoGravity`（`.resizeAspect` ⇔ `.resizeAspectFill`）を追加し、`FullscreenVideoOverlay`（シークバー、3 秒自動非表示、ダブルタップ／ピンチ／ボタンでの全体表示⇔画面いっぱい切替、下スワイプ縮小追従戻り）を実装。
- **検証**：インタラクティブ HTML プレビューで挙動案を比較・確定。Swift ビルド・XCTest は `release/v0.7.7` Push 後の GitHub Actions（`iOS build`）で確認予定。未検証：iPhone 実機での動画全画面・回転・スワイプ・ピンチ動作。

## v0.7.7 iPhone 共有シートからの楽曲追加対応（2026-12-05）
- **目的**：iPhone 版 Bilibili アプリの「共有」→「もっと」（iOS 標準共有シート）から、App ID を追加消費せずに FavecusPlayer の楽曲追加画面へ移動できるようにする。
- **変更内容**：
  - `ios/project.yml`：`CFBundleURLTypes` に URL スキーム `favecus` を追加（App Extension は増やさず AltStore の App ID 上限を消費しない）。
  - `ios/FavecusPlayer/Library/ClipboardLink.swift`：`IncomingAddLink` を追加し、`favecus://add?url=…`（`text`/`u`・未エンコードの `&` を含む URL・パラメータなし含む）を解析。意図しない自動追加を防ぐため、解析結果の自動登録は行わず確認画面へ渡す。
  - `ios/FavecusPlayer/Library/AddSongSheet.swift`：`initialText` と `allowPlaylistSelection` を追加。外部共有から開いたときは階層付きプレイリスト選択（前回選択リストを記憶）を表示し、`ClipboardLink.normalized` で `b23.tv` 短縮リンクを展開してから確認・追加できる。また URL 欄へ直接貼り付けた場合も `add()` 内で `ClipboardLink.normalized` を通し、キーボードの完了（`.onSubmit`）およびナビゲーションバー右上の「追加」ボタンから実行できるようにした。
  - `ios/FavecusPlayer/Library/BulkViews.swift`：`BulkAddSheet`（URL をまとめて追加）でも各行を `ClipboardLink.normalized` に通してから追加するようにした。
  - `ios/FavecusPlayer/Library/LibraryViews.swift`：`.onOpenURL` で `IncomingAddLink.parse` を受け取り、他モーダルや起動直後の読み込み中（`.loading`）との競合を避けて `AddSongSheet` を表示。
  - `ios/FavecusPlayer/Library/OtherTabs.swift`：設定タブの「データ」へ `ShareShortcutGuideView`（「共有シートから曲を追加」）を追加し、iOS ショートカットの作成手順・テンプレートコピー・ショートカットアプリ起動導線を設置。
  - `ios/FavecusPlayerTests/ClipboardLinkTests.swift`：`IncomingAddLink` の正常系・未エンコード救済・対象外 URL 拒否のテストを追加。
- **検証**：`release/v0.7.7` Push 後の GitHub Actions（`iOS build`：XcodeGen・Swift ビルド・XCTest）で確認予定。未検証：iPhone 実機でのショートカット経由起動・Bilibili アプリからの共有遷移。

## v0.7.6 ダウンロード不可（PC・iPhone）原因調査と修正（2026-12-03）
- **症状**：v0.7.5 で PC・iPhone とも保存が失敗。PC の `download-diagnostics.jsonl` は `phase=transfer`・HTTP 403／567（メタデータ取得は成功）。
- **原因**：アプリの退行ではない。`download-transfer.cjs`／`download-fetch.cjs` は v0.6.6 から v0.7.5 まで無変更で、監査修正（`4f043e5` 等）も原因ではない。Bilibili の配信 CDN（`bilivideo.com`）が `Range` なしの GET に HTTP 567 を返すようになった。実通信で、`Range: bytes=0-` を付けると 206（`Content-Range: bytes 0-N-1/N`）で全体が返ることを確認。従来コードは Range を送らず 206 を拒否していた。`akamaized.net`（海外配信）はこの検証PCでは Range 有無によらず 403（候補URLの次へ切り替わる）。
- **修正（Gemini 案を精査して採用）**：PC `DownloadStream`、iPhone `BackgroundTransfers`／`MediaDownloader` で `Origin`・`Range: bytes=0-` を付与し、206 は「先頭から全体を指す `Content-Range`」かつ長さ一致のときだけ受理（途中までの 206 は不完全として拒否）。回帰テストを PC・iPhone に追加。
- **戻しの要否**：不要と判断。監査修正を取り消す根拠は見つからなかった。
- **Patch 適用失敗（brand-runtime）の是正**：監査修正（`4f043e5`）が `brand-runtime.cjs` の PowerShell 呼び出しを `-Command`（内容渡し）から `-File` に変更しており、実行ポリシー RemoteSigned＋ダウンロード印（Zone.Identifier）の環境で `brand-runtime.ps1` の読込が拒否され、Setup/Patch が「アプリ名・アイコンを設定できません」で失敗した。`-Command` 方式へ戻し（エラー出力の取得は維持）、回帰テストを追加。同条件（RemoteSigned＋Zone.Identifier）で `-File` 失敗・`-Command` 成功を再現確認。未検証：修正版 Patch の実機適用。
- **検証**：`node --test test/*.test.cjs` 699成功・0失敗・13スキップ。実 CDN への直接GETで 567→206 を確認（音声ストリーム）。checker 検証で iPhone 追加テストの API 不一致（コンパイルエラー）を検出し修正済み。未検証：アプリ経由の実保存、iPhone 実機・Swift ビルド／XCTest（CI）。

## v0.7.6 全体検査（第4弾）是正記録（2026-12-01）
- **対象**：共通コア・同期・shared、PC版 Native/Main/IPC/UI、iPhone版 Swift/SwiftUI、Supabase スキーマ・Scripts・CI・ルート設定。既存データ・互換性・並び順を維持。
- **共通コア・同期**：`sync-clock.cjs` `Observe` の時刻進行漏れ是正、`queue.cjs` `available` 空＋`extra` 残存時のシャッフル全曲リピート `null` 返却防止、`sync-session.cjs` `Cycle` 中断時の未確定 `device` 反映防止、`favorites-core.cjs`/`list-views.cjs`/`loudness.cjs` の `Object.create(null)` と `__proto__` 拒否、`offline-library.cjs` `KeyOf`/`realpathSync` キャッシュ、`addition-review.cjs` コピー中 `StateKey` 計算軽減、`favorites.cjs` 一括 `SetMany` 1回ソート化＆`ResetSync` ロールバック、`library-archive.cjs`/`library-actions.cjs` 事前構築最適化、`bilibili-resolve.cjs`/`releases.cjs`/`store.cjs` null/URL ガード、`download-transfer.cjs` `segments.txt` クォート保護＆掃除、`sync-supabase.cjs` `deviceId` 検証・401二重リフレッシュ抑止・再同期2回目競合エラー化、`sync-service.cjs` `VerifyCode` vault事前確認・`Tick` `enabled` 確認、`zip.cjs` Overlapping ZIP 検出＆`Close` 後ガード、`thumbnail.cjs` タイマー解除、`taskbar-player.cjs` バッファ長判定位置是正、`mini-player.cjs` `&`→`&&` 等を実施。
- **PC版 Native / Main / UI**：`taskbar-api.h` `comctl32.dll` System32 フルパス読込、`winapi.h` `InitAPI` NULL チェック、`native/main.c` 未初期化バッファ・`WM_DESTROY` ハンドルクリア・`Run` 長さ超過チェック・末尾ログ読込、`native/taskbar.c` アライメント共用体化、`main.cjs` `releaseOffline` 二重実行防止・`ViewBounds` return・`AutoScopeEntries` $O(N+M)$ 化・IPC 入口検証・`encodeURIComponent`、`01-core.js`/`app.js`/`02-add.js`/`03-downloads.js`/`05-transfer.js`/`06-list-view.js`/`tree-view.js`/`home-view.js`/`queue-drag.js`/`mini.js`/`browse.js`/`local.js`/`parent-picker.js`/`04-settings.js`/`05-bulk.js`/`05-insights.js` の初期状態ガード・`estimateProgress` null ガード・キャンセル競合解消・ツリー/ホーム $O(N)$ 化・連打抑止・スクロール変化時のみドラッグ再計算を実施。
- **iPhone版**：`AlarmSoundMaker` キャンセル時 `markAsFinished` ガード・`reader.status` 確認、`MediaDownloader` `Job` 順序非依存化＆一時ファイル掃除、`BilibiliAccount` `decidePolicyFor` ホスト制限、`ArtworkStore` バックグラウンド画像加工、`DownloadService` `ZipArchive` ループ外オープン・`cancelAll` 進行中転送停止・フォールバック失敗時掃除、`BackgroundTransfers` `invalidate()`・`totals` 0キャッシュ、`BilibiliHost` `SESSDATA` 制御文字検証、`StoreSyncHost` `#if DEBUG` 限定 HTTP 許可＆保存失敗ログ、`SyncCoordinator` `storeChanged` 直列化・`deinit` 並行性整理、`Insights` `persist` 先行確認、`PlayCountStore` `weightedAt` 比較、`PlaybackEngine` `PlaybackProgress` 分離・`countsBeginTask` 待機・`stop()` タスクキャンセル・ローカル `fileName` 防御、`AutoLists`/`PlaylistDetailView`/`OtherTabs`/`AlarmViews`/`AlarmSoundViews`/`VolumeLeveling`/`AlarmStore`/`LibraryStore`/`Fvpa`/`ZipArchive`/`ExportService`/`ZipWriter` を是正。
- **Supabase / Scripts / CI / ルート**：`audit-release.py`/`verify-windows.py`/`package-release.py`/`test-windows-startup.py` の `assert` 廃止（`RuntimeError` 送出）・機密スキャン拡張・`source.zip` 除外整合、`install-core.cjs` Electron アセットハッシュ検証・二重検証解消、`supabase/schema.sql`（＋`fake-supabase.cjs`）の `sync_compact` 境界・`weighted_at` 未来時刻クランプ・`sync_activity_logs` `updated_at` トリガー、`brand-runtime.cjs`/`capture-pc-screenshots.cjs`/`fake-supabase-server.cjs`/`ios.yml`/`Start.cmd`/`Build-Windows.cmd`/`README.md`（版数除去）を是正。
- **検証**：`node scripts/build-shared-bundle.cjs`、`node scripts/check.cjs`（214 JS files OK）、`node --test --test-concurrency=4 test/*.test.cjs`（**711件中 698成功・0失敗・13環境依存スキップ**）。未検証：Python スクリプト構文/実行（環境未導入）、macOS/Xcode Swift コンパイル・XCTest（CI 待ち）、実 Electron / 実 GUI・実 Bilibili / 実 Supabase 通信・iPhone 実機。

## v0.7.6 全体検査（第3弾）是正記録（2026-11-27）
- **対象**：共通コア・同期（12件）、PC版 Main/IPC/Preload/Native/Scripts/CI（18件）、PC版 UI（12件）、iPhone版 Swift/SwiftUI（13件）の計55件。既存データ・識別形式・階層・並び順を維持。
- **共通コア・同期**：`Trash.Restore()` で既存曲・同時復元曲の `mediaId` を統一し親の記録位置欠落は末尾へ復元。`SyncSession.Converge()` リトライ時の端末状態ロールバック、`Cycle()` 後半の `token` 照合・`changed` 時再取り込み、`SupabaseSyncRepository.Token()` のリフレッシュ Promise 共有と `host.saveSession` `await` 化、`PushCounts` の `month`/`key` 事前検証、`PushActivityLogs` の 128KB 上限事前トリミング、`SyncService.Enable/Unblock` と `ResetLink` の競合保護、ZIP 展開上限（16GiB）とロールバック例外・`Prune()` 未処理 Rejection 保護、`library-transfer.cjs` `Import` のエイリアス矛盾保護、`library-json.cjs` の `TextDecoder` フォールバックを追加。
- **PC版 Main / IPC / Preload / Native / Scripts / CI**：`MakeView`/`SetVolume`/`BilibiliBrowser`/`MiniPlayer` の破棄確認・IPC 解放、`will-redirect` の `will-navigate` 共通制限適用、並行 `LoadEntry` 取消時のロールバック保護と `AllPlay(false)` 設定復元、`library:action` の最新 `state` 通知、終了時の `sleepTimer`・子窓解放、`media.cjs` 初期化タイマー上限、`native/main.c` の空/読込不能テキスト判定・末尾バックスラッシュ引数対策・埋込資産チェック・`runId` 境界、`native/taskbar.c` の `WM_MOUSELEAVE` ホバー解除、`build-windows.py` の `SafeRelative` 事前検証、`install-core.cjs` の `nested` 退避ロールバック・`setup.lock` 解放、`ios.yml` のテスト失敗時 driver 停止、`package.json` 配布補助スクリプト整理を実施。
- **PC版 UI**：`#entries`/`#queue-timeline` フォーカス時の `ArrowUp`/`ArrowDown`/`Space` スクロール通過、シークバー値不変リリース時の `seeking`/`scrubbing` 解除、`mini.css` 音量パネル展開時のエラーバナー重なり・クリップ解消、`BackgroundInteractive()` の最新 `title` 上書き防止、81曲目以降の遅延行 `Alt+↑/↓` フォーカス復元と `UpdateDuration` 反映、サイドバーツリー並べ替え後フォーカス復元、`local.js` 画質メニュー展開中の `mouseleave` 保護、`existingPopup` の `blur`/`resize` クローズ、`Favorites` ページ移動エラー時リカバリ、`Favorites`/`PlaylistURL` の戻り値統一、`BulkTransfer('copy')` 重複確認後の選択解除、`DownloadsDialog` 削除済みリスト時の `ParentPicker` 表示整合を実施。
- **iPhone版**：`AlarmSoundMaker` の `NSLock` ベースキャンセル再開保証と `.caf` 原子的置換、`ActivityLogStore`/`SyncCoordinator` の日次 0:00 同期の毎回発火解消、`player.message` `.alert` 5重バインドのルート集約・排他、`VideoSurface` バックグラウンド中 `AVPlayerLayer` 再接続防止、`PCM16Buffer` 導入による `CMBlockBuffer` 連続領域長チェック、`SwipeBackEnabler` の delegate 復元、`.fileImporter`/`onOpenURL` の `ImportSheet` 表示競合解消、`BackgroundTransfers` `didFinishDownloadingTo` のロック保護、`SyncCore`/`BilibiliHost` の `JSContext` 弱参照化、`DownloadService` `video+muxed` 映像検証、`PlayerBackend.seek` 時のクロスフェード終了、`PlaylistDetailView` オフライン 0 件時削除ボタン制御、`BGTaskScheduler` `expirationHandler` 同期登録を実施。
- **検証**：`node scripts/build-shared-bundle.cjs`、`node scripts/check.cjs`（214 JS files OK）、`node --test --test-concurrency=4 test/*.test.cjs`（**708件中 695成功・0失敗・13環境依存スキップ**）。Swift コンパイル・XCTest は `release/v0.7.6` Push 後の GitHub Actions で検証。未検証：実 Electron / 実 GUI・実 Bilibili / 実 Supabase 通信・iPhone 実機。

## v0.7.6 全体再スキャン是正記録（2026-11-26）
- **共通コア・同期・ZIP/DL**：`Store.Save()` の 32MB 上限検証・`.bak` 原子的置換・`Read()` 退避の例外保護・重複 `structuredClone` 削減、`OfflineLibrary.AtomicJSON` / `offline-migration.cjs` の `finally` 内 `rmSync` 保護と別画質再保存時の既存サムネイル引き継ぎ、`LoudnessStore` 読込検証、`FavoriteStore` / `HistoryStore` の `SyncApply` 保存失敗時例外化、`AdditionReview.Commit()` の `lastAddedAt` 更新、`SyncService.SignOut()` の世代保護、`SyncRuntime.Cycle()` → `SyncExtras` への `isAborted` 伝播、`SyncSession.Unblock('restore')` の `applying` 保護、`SupabaseSyncRepository` のページング上限エラー化と `Compact()` 1トランザクション化、`SyncHistoryBlock` の `PullHistory` 後 `GetHistoryState` 再確認、`play-ledger.cjs` / `favorites-core.cjs` の $O(N)$ 化、`PlayCounts` のエイリアスキャッシュ、`LibraryArchive` 4GB展開上限解除、`ZipReader.Content()` 失敗時削除、`Thumbnails.Frame()` の `page` 一致優先、`MediaResponse` 拡張子小文字化、`bilibili-download.cjs` HTTP 403 `stopBatch` 統一。
- **PC版 Main / IPC / Preload / Scripts / CI**：`StartShuffled` / `Step` / `queue:jump` の `LoadEntry` 失敗時ロールバック、`MakeView` `dom-ready` の `MatchesCurrentURL` 許容、`SetVolume` と `SyncPlayerExtras` 分離、`media:state` / `library:duration` の `duration` 保存失敗時ロールバック、`CloseView()` `frameChecks` クリア、`presenceTimer` 解放、`before-quit` 重複抑止、`OpenAccount` 破棄チェック、`QueueState` 安全参照、`trash:restore` `Remove` 失敗通知、`queue:reorder`/`queue:insert` の `Emit` 統一、`filePaths?.[0]` チェック統一、`media.cjs` 100ms タイマー不要時停止、`mini.cjs` 解除関数返却、`install-core.cjs` `keepStage` 保護、`audit-release.py` 現行データファイル追加、`build-windows.py` `as_posix()`、`ios.yml` に `permissions: contents: read`・Node `24.20.0`・`release/v*` 統一、`package.json` `test` スクリプト整理。
- **PC版 UI**：`ImportSelection` の `modalEpoch` 先行検証、`ExistingMenu` の `SendBounds()` 連動とフォーカス復元、`KeySettings` の `Tab`/`Escape` 通過、グローバル `Space`/`Enter` のボタン・メニュー除外、サイドバー幅スライダーの `oninput` CSS 更新＋`onchange` 保存、`ViewStatsFor` 世代トークン管理、`EntryMenu` からの `SongInfoDialog` 直接遷移、`Bulk` 選択同期・`BulkFavorite` 再描画・`aria-live`、`StatsSettings` の `.textContent` 統一、`RenderEntries`/`ExistingTracks` 一括 DOM 挿入、`Alt+↑/↓` フォーカス復元、`home-view.js` リスナー解除、`tree-view.js` スクロール位置復元、`RenderPlayer` サムネイル検証、`style.css` 1280px以下 `.entry.selecting` 列定義修正・`mini.css` エラー重なり解消。
- **iPhone版**：`PlaybackEngine` の `crossfadePending` 確実解除・`countsBeginTask` 順序保証・`queueSyncSerial` 競合防止・`seek()` 跳ね解消・`levelingTask` キャンセル・`goNext()` `restoredPending` 解除、`PlayerBackend` クロスフェード速度引き継ぎと `isPlaying` `timeControlStatus` 判定、`FullPlayerView` `GeometryReader` 化と二重 `AVPlayerLayer` 回避、`VideoSurface` 弱参照化、`SystemAudio` `deinit` コマンド解除、`FavecusPlayerApp`/`LibraryViews` 起動順で `downloads.start()` を先行、`BilibiliAccount` `authGeneration` 保護、`BiliCore`/`SyncCore` の `[weak self]`・キャンセル対応・`isAborted` 連携、`BilibiliCookieVault`/`KeychainVault` ロック保護、`BackgroundTransfers` 完全ロック・`taskIdentifier` 単位 `restarting`・`totals` 復元、`DownloadService` `reconcile`/`save`/`cancelAll`/`fetchOnline` 是正、`MediaDownloader` ホスト名統一、`MediaProcessor`/`AlarmSoundMaker` キャンセル対応、`AlarmService` 保存失敗通知・ランダム二重生成解消・孤立 `.caf` 掃除、`AlarmSoundViews` `file(forKey:)` 高速化と試聴セッション設定、`ArtworkStore` `session.download` 化と `NSCache` 上限、`SyncCoordinator` `enable`/`unblock`/`storeChanged` 排他と `signOut` エラークリア、`SyncViews` 文言整合と URL 変更検知、`PlayCountStore`/`PlayHistoryStore` 保存失敗ロールバック・UUID 退避名、`TrashStore` ファイル保護、`LoudnessCache` 初期化トリム、`OtherTabs` `downloads.message` 表示、`AddSongSheet` エラー表示、`PlaylistDetailView` 一括対象統一、`SwipeBackEnabler` インスタンス化、`PlaylistIcon` キャッシュ。
- **ドキュメント**：`README.md` を現行最新バージョン `0.7.5` へ更新、`docs/BUILD.md` のバージョン更新チェックリストを補完。
- **テスト整理**：重複テスト・バージョン別回帰ファイル（`bugfix-075` / `bugfix-075-2` / `bugfix-076` / `notice-layout`）・小規模ファイル群を機能ドメイン別（`queue.test.cjs` / `player-runtime.test.cjs` / `ui-components.test.cjs` / `infra.test.cjs` / `library-app.test.cjs` / `ui-regression.test.cjs` 等）へ統合し、同一ファイル内の細分化ケースもカバレッジを保ったまま集約。Node テストは **93ファイル → 68ファイル（-25）**、実行件数 **778件 → 678件（-100）** に整理。
- **検証**：`node scripts/build-shared-bundle.cjs`、`node scripts/check.cjs`（214 JS files OK）、`node --test --test-concurrency=4 test/*.test.cjs`（678件中 665成功・0失敗・13環境依存スキップ）。Swift コンパイル・XCTest は `release/v0.7.6` Push 後の GitHub Actions で検証予定。

## v0.7.6 稼働履歴・日次0:00 Supabase同期追加（2026-11-27）
- **目的**：v0.7.5 実機で発生した「平日 9:05 設定のアラームが 14:30 頃にも AlarmKit 画面付きで鳴動した事象」の事後追跡のため、アプリ稼働履歴（7日保持・個人データ除外）と日次 0:00 同期を追加。
- **変更内容**：
  - **Supabase・共通JS**：`supabase/schema.sql` に `sync_activity_logs` テーブル（`user_id`, `device_id`, `day`, `entries`, `updated_at`・RLS）を追加。`src/core/sync-supabase.cjs`（`PushActivityLogs`）・`src/core/sync-runtime.cjs`・`shared/runtime/fixture-runner.js`・`scripts/build-shared-bundle.cjs`・`test/fake-supabase.cjs`・`test/sync-supabase.test.cjs` へ日単位 upsert＋7日超削除を実装。
  - **iPhone版**：`ios/FavecusPlayer/Sync/ActivityLogStore.swift`（`activity-logs.json` 7日保持・1日300件上限・破損時退避）、`AlarmScheduler.swift`（`scheduledSnapshots()`）・`AlarmService.swift`（`save`/`remove`/`resync` のOS予約状態含む記録）、`SyncCoordinator.swift`（0:00 フォアグラウンドタイマー・起動/復帰時未送信キャッチアップ・`SyncPushActivityLogs` 呼び出し）、`FavecusPlayerApp.swift`（起動/復帰/背面移行/再生依頼、`BGAppRefreshTask` `dev.favecus.player.activity-sync`）、`ios/project.yml`（`UIBackgroundModes: fetch`・`BGTaskSchedulerPermittedIdentifiers`）、`ios/FavecusPlayerTests/ActivityLogTests.swift` を追加。
- **検証**：`node scripts/build-shared-bundle.cjs`、`node scripts/check.cjs`（214 JS files OK）、`node --test test/sync-supabase.test.cjs test/sync-runtime.test.cjs`（25/25 成功）。未検証：macOS/Xcode での Swift コンパイル・`ActivityLogTests` 実行、実機での `BGAppRefreshTask`・実 Supabase（利用者は `supabase/schema.sql` の再実行が必要）。
v0.7.0〜v0.7.4（配布済み・main）の詳細工程・検証記録は [DEVELOPMENT-STATUS-ARCHIVE.md](DEVELOPMENT-STATUS-ARCHIVE.md) と docs/VALIDATION-067.md（v0.6.7分）にあります。

## v0.7.5 の開発記録（2026-11-22）
- **目的**：未再生・よく聴く曲・お気に入り（ハート）・最近聴いた曲が端末間で同期されない問題の解消。
- **変更内容**：
  - **共通JS・Supabase スキーマ**：`src/core/favorites-core.cjs`（LWW＋同値 `fav: true` 優先、`at: 1` 旧形式移行、お気に入り上限20000と解除履歴上限20000の分離、未来時刻 +10分クランプ）と `src/core/play-history.cjs` 同期対応（リモート履歴クリア時は Bilibili 曲のみ削除しローカル曲は残存）を追加。`supabase/schema.sql` に `sync_favorites*`・`sync_history*`・`sync_history_state`（ロック 13 / 17・未来時刻クランプ・RLS）を追加。`sync-counts.cjs` は `counts`・`favorites`・`history` を独立 `try/catch` で実行。
  - **PC版**：`FavoriteStore`・`HistoryStore`・`PlayCounts` を `SyncService` の `extras` および `ResetLink()`（cursor リセット）に接続し、変更時の `ScheduleExtras()` 自動予約、`applyingExtras` による再同期ループ抑止、ホーム自動リスト件数（`RefreshAutoLists`）・並び替えキャッシュ・`#sync-extras-notice` 表示を更新。
  - **iPhone版**：`FavoritesStore`・`PlayHistoryStore`・`PlayCountStore`・`SyncCore`・`StoreSyncHost`・`SyncCoordinator`（前面時のみ `scheduleExtras()`・`extrasNotice` 表示）・`SyncViews` を接続し、`PlaybackEngine.extrasRevision` 経由で自動リスト・並べ替え結果・再生統計・ハート表示を自動更新。
- **検証**：`node scripts/check.cjs`（233 JavaScript files: syntax OK）、`node --test --test-concurrency=4 test/*.test.cjs`（758件中 745成功・0失敗・13環境依存スキップ）、`checker-pro` レビュー実施。Swift コンパイル・XCTest は `release/v0.7.5` Push 後の GitHub Actions で検証、実機・実 Supabase 接続は未検証（利用者は `supabase/schema.sql` の再実行が必要）。

### v0.7.5 既存不具合・競合の是正（2026-11-22）
- **PC版・共通・Supabase・CI・ドキュメント**：
  - `src/ui/app/05-insights.js`：再生統計バーのインライン `style` 属性を廃止して `data-pct` + DOM `.style.width` 設定へ変更（CSP `style-src 'self'` 準拠）。`AutoListSettings`・`StatsSettings`・`AuditSettings`・`OutputSettings` に `Settings` 戻り先を設定。
  - `src/main.cjs`・`src/main/ipc-library.cjs`・`src/main/ipc-lists.cjs`：`ResumeOffer()` / `MiniState()` / `Command('toggle')` で `ArrangedEntries` を使い絞り込み後と一致させ、`SyncPlayingQueue()` 内で `'queue'` を Emit。`onApplied` / `RememberVideo` / 曲追加・移動・復元・取込後に `'favorites'` を Emit。
  - `src/core/favorites.cjs` / `src/core/play-time-store.cjs`：`FavoriteStore.SetMany` 追加（全キー事前検証＋1回原子保存＋失敗時ロールバック＋1回通知）および `PlayTimeStore.Flush()` の書込成功時限定 `dirty = false` 更新。
  - `src/ui/app/05-bulk.js` / `src/ui/app/06-list-view.js`：`SyncSelectionScope()` により別リスト移動・ホーム切替時に複数選択モードを自動解除。
  - `supabase/schema.sql` / `test/fake-supabase.cjs`：`sync_counts_before` で `UPDATE` 時に `new.n <= old.n` なら `seq` を加算せずスキップ。
  - `docs/DEVELOPMENT-STATUS.md` の NUL バイト 3 箇所除去、`.github/workflows/windows-build.yml` に `release/v0.7.5` 追加、`CLAUDE.md`・コメントの整合。
- **iPhone版**：
  - `LibraryModel.swift` / `DownloadService.swift` / `FavecusPlayerApp.swift`：`VideoAlias` を追加し、`aliasesProvider` 経由で `MediaKeys` へ `videoAliases` を供給。
  - `PlayCountStore.swift` / `PlaybackEngine.swift`：`observe(..., playbackRate:)` 導入、全 `PlayBegin`/`PlayStop`/`PlayObserve` を `playChain` で直列化し `ended == true` のドロップ防止、`load` 冒頭の停止/フラッシュ、`ended`/`prepareRestoredQueue` の `generation` 検証と絞り込み対応、`foregroundObserver` の `deinit` 解除を実装。
  - `LibraryStore.swift` / `StoreSyncHost.swift` / `SyncCoordinator.swift`：`syncWriting` フラグ廃止（`replaceLibrary(..., bySync:)`）、`sessionLock` 内の世代検証＋`vault` 原子操作（`invalidateSession`/`clearSession`/`setSession`/`saveSession`）で TOCTOU 解消、`cycle`・`catch` の有効状態再確認、`signOut` 時の `.syncing` 残留抑止、`resetLink` の `pendingReset` 直列化、`foreground` の `deinit` 解除を実装。
  - `BackgroundTransfers.swift`（削除済みジョブの `.err` 再作成防止）、`AtomicJsonFile.swift`（`.completeFileProtectionUntilFirstUserAuthentication` 統一）、`Insights.swift`（`play-history.broken-*` 退避と `PlayTimeStore.flush` の書込失敗時 `dirty` 維持）、`FavoritesStore.swift`（`preserved` 復元時の `maxKeys` 上限保護）、`PlayerBackend.swift`（クロスフェード `seek` 後の `ghost === outgoing` 確認）を是正。
- **検証**：`test/bugfix-075.test.cjs`・`ios/FavecusPlayerTests/` 5ファイルへ回帰テストを追加。`node scripts/check.cjs`（234 files: syntax OK）、`node --test --test-concurrency=2 test/*.test.cjs`（764件中 751成功・0失敗・13環境依存スキップ）、最終パッチ後の影響テスト群 96/96 成功、`checker-pro` レビューを実施（Swift ビルド・XCTest は `release/v0.7.5` Push 後の GitHub Actions で検証予定）。

### v0.7.5 第2弾修正・PC再生バー整理（2026-11-23）
- **PC版再生バー整理**：`src/ui/index.html`・`src/ui/style.css`・`src/ui/app/01-core.js`・`src/ui/app.js` でおやすみタイマー（`#sleep`）・再生速度（`#speed`）・停止（`#stop`）を 3点リーダー（`#transport-more`）内のメニュー（`#transport-menu`）へまとめ、音量バー（`#transport-volume`）を延長（通常 右列 236px / スライダー 150px、1280px以下 196px / 118px）。メニュー展開時は `SendBounds()` で BrowserView を非表示にし、外側クリック・`Escape`・`blur`・`OpenModal`・`#stop` で閉じる。
- **共通・Supabase・Sync是正**：`CanonicalMediaKey` による `bili-av` → `bili:BV` 合算（`play-ledger.cjs`・`play-counts.cjs`・`favorites-core.cjs`・`play-history.cjs`・`song-notes-store.cjs`・`library-app.cjs`）、`SyncRows` 自端末行限定、`PushCounts` 重複排除、`FakeServer` `21000` 重複検査および `sync_history_state` 未来時刻 `+599000` クランプ（`supabase/schema.sql`・`test/fake-supabase.cjs`）、`SyncService` `SuppressChanged` と `ResetLink`/`Cycle` 競合解消。
- **PC版 Main・IPC・UI・ローカルストア・スクリプト是正**：各ローカルストア（`auto-list-settings-store.cjs`・`list-views.cjs`・`loudness.cjs`・`output-device.cjs`・`playback-speed.cjs`・`resume-point.cjs`・`trash-store.cjs`・`song-notes-store.cjs`・`play-history-store.cjs`）の `WriteJsonAtomic` 失敗時ロールバック、`AcceptPlayback` の自動リスト範囲維持、`MakeView` のナビゲーション制限、`SyncPlayingQueue(notify)` 重複抑止、`FinishModalClose` による `modalEpoch` 二重加算防止、各種モーダルの世代保護、`:focus-visible` タイポ修正、`06-list-view.js` 並べ替え/絞り込み中の `.entry-number` 無効化、`05-bulk.js` 選択保持・再描画、`check.cjs` / `audit-release.py` / `package-release.py` 改善。
- **iPhone版是正**：`FavoritesStore`・`PlayCountStore`・`PlayHistoryStore` のエイリアス移行・`syncPushed() async` 化・並行ローカル編集保護、`SyncCoordinator` の `pendingReset` / `onResetExtras` 直列化、`PlaybackEngine`/`PlayerBackend` のセッション検証とクロスフェード保護、`AlarmService` の `isLibraryReady` / 再入ループ / 欠損 `.caf` 保護、`BackgroundTransfers`/`DownloadService`/`MediaDownloader`/`Components`/`FullPlayerView`/`BulkViews`/`TrashStore`/`SongNotes`/`BilibiliAccount`/`ImportViews`/`ExportViews`/`AutoLists` を修正。
- **検証**：`test/bugfix-075-2.test.cjs`・`test/notice-layout.test.cjs`・`ios/FavecusPlayerTests/` 4ファイル（`PlayCountTests`・`FavoritesTests`・`AlarmTests`・`AlarmSoundTests`）を更新・追加し、`checker-pro` 指摘の是正後に `node scripts/build-shared-bundle.cjs`・`node scripts/check.cjs`・NUL バイト検査・`node --test --test-concurrency=2 test/*.test.cjs` を再実行。未検証：Python 未導入のため `audit-release.py` の実実行、macOS/Xcode（Swift コンパイル・XCTest は CI 待ち）、実 Electron/実 GUI・実 Supabase・実 Bilibili・iPhone 実機。

## v0.7.4の状況まとめ（2026-11-21。実装済み／実装予定／実装をあきらめたもの）
※「実装済み」は、ソース・自動テスト（PC 約750件）・iOS CI（シミュレーター・スクリーンショット）までの確認。実機・実Electron・実Bilibili・実際の音は未確認。詳細は、下の各Stepの記録を参照。

### 実装済み
- **共通**：お気に入り（シャッフルで1.5倍選ばれやすい・端末内のみ）／自動リスト「お気に入り」「最近聴いた曲」／自動リストの設定（件数・よく聴く曲の最低回数・最近追加の期間）／再生統計（月ごとの回数・再生時間・上位）／曲の並べ替え9種・絞り込み4種（再生順にも反映）／次に再生・キューの最後に追加／複数選択の一括操作（移動・追加・お気に入り・保存・外す。最近削除へ曲ごとに保管）／曲の情報（アーティスト・タグ・メモ・チャプター。端末内の別ファイル）／ライブラリの点検（重複・リンク切れの報告のみ）／検索の共通化／音量の自動調整（v0.7.3から）。
- **iPhone**：再生速度（0.5〜2.0）／ハートの位置（曲名の右・マークのみ）／曲を選ぶ・まとめ操作／曲名の変更／URLのまとめ追加（最大100件）／プレイリスト画像の表示／クロスフェード（保存済み・ローカルのみ。既定オフ）／チャプターメニュー／アラーム（一覧に曲名・ランダム曲名を表示）・おやすみタイマー・前回の続きから（v0.7.3から）／動画⇔音声の切替時の音量調整の修正／お気に入り・音量記録のファイル化。
- **Windows**：再生速度／メディアキー（ON/OFF切替対応）／キュー操作（並べ替え・ジャンプ）／選択モード／並べ替え・絞り込み画面／出力デバイスの選択／フォルダから追加（サブフォルダ・最大2000件・タグ）／曲の情報・チャプター／通知の重ね表示・ダイアログ後の続き操作／一覧の高速化（1万曲で約4.8秒→約0.3秒）／ffmpegの同時実行制限／環境依存テスト9件の理由つきスキップ／お気に入りハート配置の微調整（曲名のすぐ右）／library:durationのS.ffmpeg参照修正・不要コード整理。
- **内部の整理（Step3の一部）**：main.cjs・app.js の分割（main.cjs 884行）／行の遅延生成／iPhone画面の一部の分割／PC10ストア・iOS6クラスの原子JSON保存共通化（json-file.cjs・AtomicJsonFile.swift）／PC再生・UI重複整理。

### 実装予定（未着手。指示があれば着手）
- **Windows版 v0.7.4 のビルド・Patch・Release**：未生成。実機・実Electronでの確認が先。
- **Step7**：お気に入り・サムネイル選択の同期/ZIP／Supabase・Discordの診断／PCのb23.tv／アラームの改善／AltStoreの複数PC。
- **サムネイルの既定の統一**（表紙優先／場面優先／点数比較）：既定が未決定。
- **E1**：エラーの文面の提供待ち。
- **同期の作り直し（D）**：将来の課題。
- **見送り中の整理**：iOSの通知observerの解放・officialPreferredの保存・UIScreen.main／0.4秒遅延の整理・DownloadServiceの分割・main.cjsの残りの分割・media.cjsの分割（preloadがsandboxのため難しい）・サムネイル用プロトコル（サムネイルは128KB以下のため緊急性なし）。
- **ユーザー側**：GitHubのruleset「Restrict deletions」の再有効化（未確認）。

### 実装をあきらめた・見送ったもの
- **ABリピート**：ユーザー判断で、なし。
- **イコライザー**：評価のみ。PCはメディアが別ホスト（favecus://media・offline）のため、CORS・crossOrigin・AudioContextのsuspended（無音）の対策が要り、実Electronで確認できないため見送り。iPhoneはAVPlayerにEQがなく、再生方式の変更が要る。
- **PCのクロスフェード・ギャップレス**：PCは曲ごとに再生画面を作り直す構造のため、対象外。iPhoneも、独立したギャップレス（先読み）は未実装。
- **利用者が設定できるグローバルショートカット／Windowsの再生オーバーレイ（SMTC）**：未実装。
- **同期へのお気に入りの追加**：しない（ユーザー決定。同期は今のまま）。
- **キーボードの配色**：保留。


---
- 過去版（v0.7.0〜v0.7.4詳細）の開発・検証記録: [DEVELOPMENT-STATUS-ARCHIVE.md](DEVELOPMENT-STATUS-ARCHIVE.md)

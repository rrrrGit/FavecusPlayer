# FavecusPlayer 開発状況

更新日：2026-12-21（日本時間）
対象：v0.8.0 / `release/v0.8.0`
現在地：v0.8.0 の実装を終え、配布用の版数・記録を整備。以前の記録は [過去資料](archive/README.md) を参照。

<!-- release:v0.8.0 -->
## v0.8.0 同期通知による差分同期（2026-12-13）

本人の sync_meta の更新を受けたら、既存の同期処理で差分を取得する。Windows版は定期同期を維持し、iOS版は前面のみ購読する。既存プロジェクトでは本人限定のRLSを確認した上で supabase/realtime.sql を適用する。プレイリストの形式変更はない。

Windowsで自動テスト765件成功、13件スキップ。購読の開始を確認した。実機同士での反映時間、iOSの復帰・再接続は実機で未確認。

## v0.8.0 レビュー指摘の修正（2026-12-13）

- 削除ロック・最近削除：ロック拒否エラーに対象リスト名と親由来を明示。子孫込み一括削除の最近削除ラベルに子孫件数と合計曲数を表示。iPhoneの削除ロック見出しで親保護と子孫込みロックの併用時に親解除の案内が欠落する不具合を修正。
- シャッフル・キュー：Windows版の重みオフ時の抽選経路をiPhone版と同じFisher-Yatesへ統一。iPhone版の未変更時 `shuffleData` 再送と共通JSでの毎回パースを削減し、手動スキップ時刻の記録と次曲読み込みを並列化。
- 音声再利用・旧音声整理：Windows版の合成中に入力音声をピン留め保護。iPhone版の `retireAudio` で再生中ファイルの使用中チェックと使用解除後の遅延整理を追加。
- iPhone共有・PiP・アラーム：共有ファイルコピーをバックグラウンド実行へ移行し、動画からの音声抽出に古い一時フォルダ掃除とキャンセル対応を追加。アプリアイコンからのPiP復帰時にキュー表示等を閉じる通知を補完。アラーム音一覧の初期走査をディレクトリ1回の非同期処理へ軽量化。
- ローカル検証：共通JSバンドル生成、構文検査（222ファイル）、Node全テスト762件（749成功、環境依存13件スキップ、失敗0件）に成功。iOSシミュレーターはGitHub Actionsで確認、実機・実サーバー・Windows実画面は未確認。

## v0.8.0 PC鍵表示・Discordサムネイル・階層遷移サムネイル改善（2026-12-13）

- PC版の子リスト行・遷移メニューの削除ロック表示から絵文字（🔒）を廃止し、`icons.svg#lock` を用いたSVGバッジへ統一。
- Discord連携のサムネイル不整合を修正：オフライン保存済みBilibili曲でもDiscordサムネイル有効時は最新表紙（`details.pic`）を取得して反映（連続スキップ時の同時2件上限は維持し空き枠で現在曲を補完）、クリア直後の即時送信・タイムスタンプ微差の再送抑制・曲/サムネイル変更時の高速反映（1.5秒）へ改善。
- PC版の「同じ階層へ」遷移をネイティブ `<select>` からサムネイル付きポップオーバー（動画ビュー退避・遅延読込・現在地チェック・SVG鍵付き）へ刷新し、子リスト行・「この曲があるリスト」モーダルにもサムネイルを追加。
- iPhone版の経路タップからの同階層プレイリスト遷移をサムネイル付きシート（スマートクロップ・検索・現在地スクロール・鍵/曲数表示）へ刷新し、「この曲があるリスト」シートにもサムネイルを追加。
- ローカル検証：共通JSバンドル生成、構文検査（222ファイル）、Node全テスト766件（753成功、環境依存13件スキップ、失敗0件）に成功。iOSシミュレーターはGitHub Actionsで確認、実機・Windows実画面・Discord実表示は未確認。

## v0.8.0 操作性・サムネイル高速化・自動4分割・Undo・URL差し替え改善（2026-12-13）

- PC版同階層遷移検索＆再生中ジャンプ：`.crumb-jump-menu` にひらがな・カタカナ・英字大小・全角半角区別なしのリアルタイム検索と `↑`/`↓`/`Enter` キーボード移動を追加。下部再生バー（曲名・経路・アイコン）クリックで再生中の曲の所属リストへ移動し中央表示＋一時ハイライトするようにした。
- iPhone版サムネイル縮小・非同期デコード高速化：`ArtworkStore` に長辺320px上限の縮小キャッシュ・ImageIOダウンサンプリング非同期キュー（同時3本制限・世代管理）・画像有無キャッシュを追加し、一覧描画のメインスレッド同期フルデコードを廃止。
- PC版右クリックメニュー＆PC/iPhoneキュー強化：PC版曲行に右クリックメニュー（再生・次に再生・キュー末尾・お気に入り・移動・単品DL・URL差し替え・編集・除外）を追加。PC版再生キューにサムネイル・ドラッグ並べ替え・残り再生時間を追加し、iPhone版 `QueuePanel` にも残り曲数・残り再生時間を表示。
- 移動・追加先・親選択ピッカー改善：PC版・iPhone版の移動/追加先・親選択・DL対象選択にサムネイルと「最近使った追加先（最大5件）」を追加（iPhone版は検索対応も追加）。
- プレイリスト代表画像の自動4分割コラージュ：手動設定なしに、異なる4曲以上の動画/ローカル曲ソースを持つリストを自動で2×2の4分割コラージュ表示（親リストでは子リスト代表を優先バランス選出、同一動画の別パートは重複排除、4曲未満は1枚表示）。
- トースト「元に戻す（Undo）」：PC版・iPhone版ともに削除（最近削除からの復元）・名前変更・並び替え・階層変更・曲の移動の直後に取り消しボタンを表示し、正規の操作経由で同期整合を保ったまま復元可能にした。
- リンク切れURL差し替え（メタデータ引き継ぎ）：共通JSへ `replace-url` と同期 `Diff` のURL更新・再生回数台帳 `TransferKey` を追加し、曲名・登録曲ID・並び順・複数所属リスト・`mediaId` 一対一整合・再生回数・お気に入り・再生履歴を引き継いでBilibili動画URLのみを差し替えられるようにした（PC/iPhone両対応）。
- ローカル検証：共通JSバンドル生成、構文検査（222ファイル）、Node全テスト776件（763成功、環境依存13件スキップ、失敗0件）に成功。iOSシミュレーターはGitHub Actionsで確認、実機・Windows実画面・Discord実表示は未確認。

## v0.8.0 コード診断に基づく仕様統一・保存保護強化・ファイル分割整理（2026-12-20）

- 仕様差・制約差の統一：共通JS `LibraryApp.Apply` の `replace-url` 応答に `videoAliases` 解決済みの `oldKey` / `newKey` / `oldStillUsed` を追加し、iPhone版URL差し替えでの短縮URL展開・長さ取得・キー引き継ぎ・キー一覧更新をPC版と統一。`SupabaseSyncRepository` の送信時 `deviceId` 検証を `schema.sql` と一致する文字種・64文字上限へ統一し、リリース監査スクリプト（`audit-release.py`）にiOS版数一致検証を追加。
- 保存安全性と競合防止の強化：`main.cjs` 等からの `store.data` 直接変更を廃止して `Store` の検証・ロールバック付きメソッド（`SetVolume` / `PersistVolume` / `SetEntryDuration`）へ統一し、ファイル追加コミットに同期開始型の非同期排他直列化（`RunExclusive`）を導入。補助JSONストア（お気に入り・再生履歴・最近削除・再生時間・リスト表示設定・自動保存）に原子的 `.bak` 更新と破損原本退避（`.damaged-*`）＋自動復旧を追加。
- 保守性整理とテスト改善：PC版 `main.cjs` に残っていたIPC登録を `ipc-player.cjs` / `ipc-system.cjs` へ分離し、`06-list-view.js` を `06-navigation-menus.js` と `07-list-view.js` へ分割、`style.css` をトークン等価検証つきで複数行整形。iPhone版の肥大化した4ファイルを機能別ファイル（`PlaylistDetailSheets.swift`, `ArtworkStore+Analysis.swift`, `DownloadService+MediaAndCache.swift`, `PlaybackEngine+SessionExtras.swift`）へ分離し、ファイル分割や改行で壊れやすかった正規表現テストを意味契約ベースへ改善。
- 検証：共通JSバンドル生成、構文検査（227ファイル）、Node全テスト780件（767成功、環境依存13件スキップ、失敗0件）に成功。42640d6 の [iOSビルド](https://github.com/rrrrGit/FavecusPlayer/actions/runs/50565324605) でもシミュレーターXCTest・Windows取り込み検証・未署名IPA生成まで全工程の成功を確認。iPhone実機・Windows実画面・外部サービス実通信は未確認。

## v0.8.0 全ファイル点検（P0〜P3）およびユーザー要望の一括修正（2026-12-20）

- 共通コア・同期・シャッフル同期（`11c711d`）：`MergeView` の旧 `mediaId` 上書き・`Trash.Restore` の `mediaId` 衝突・`LedgerTransferKey` 公開漏れ・同期 `Pull` 中の削除曲復活・`Queue.Sync` の自動リスト/割り込み曲/履歴戻し破損・`prelude.js` 末尾サロゲート乖離を修正。PC⇔iPhone 間のシャッフル ON/OFF 同期（`sync_prefs.shuffle_enabled` / `shuffle_at`、旧スキーマ後方互換）を追加。
- データ保護・ダウンロード・Bilibili（`ad8bfe2`）：`Store.RunExclusive` 同期例外デッドロック・`version > 3` 保護・`.bak`/`.damaged-*` 退避統一・`DownloadErrors` の `TimeoutError` 分類・二重リトライ整理・HTTP 401/412/429 即時停止・`auto-downloads` 競合回避・`dash-frame` Range 検証を追加。
- PC メイン・IPC・ネイティブ（`563d6ce`）：`downloads:reveal` の `{ path }` 参照修正、再生中曲の `replace-url` 再読込追従、シャッフル同期配線、`session-end` フラッシュ・終了時 `ffmpeg` 停止、Preload ショートカットガード、Discord `opcode === 2` エラー保持、タスクバー狭幅ボタン径と音量パネルタイマーを修正。
- PC UI 改善と設定画面整理（`cbeba94`）：最近使った追加先チップ・パンくずキー二重発火・削除 Undo トースト上書き・絵文字残存（`⏭`）・ポップオーバー排他/リサイズ退避・右クリック下端見切れ・縦長モーダルのヘッダ/フッタ固定・全ネイティブ `confirm()` のアプリ内モーダル化・設定トップの4カテゴリ整理（ライブ状態表示・`← 戻る` 破棄統一・同期フォーム折りたたみ）・1280px バッジ表示とツールバー1行化を実装。
- iOS アラーム精査・全面修正（`2ba1a7a`）：OS 予約 UUID（`scheduledId`）の更新毎ローテーション、`stop`+`cancel`、`resync()` での `.blocked` 保護と不要・無効・方式違い・時刻不一致 OS 予約の一括整理、保存失敗時ロールバック、編集時の強制 `enabled = true` 撤廃、`AlarmDiagnosticsView`（「OS予約の確認・整理」）追加、`AlarmSoundMaker`/`AudioWaveform`/`AlarmRangeEditor` の並行性・SE レイアウト修正を実装。
- iOS 再生・同期・ダウンロード・データ保護（`bb1da0f`）：シャッフル/リピート永続化とクラウド同期、`PlaybackEngine`/`Shortcuts`/`SleepTimer`/`VolumeLeveling` の競合修正、`AtomicJsonFile` の `.bak` バックアップ/保護読込、`LibraryStore.buildUndo`・履歴時刻引き継ぎ、背景 DL の途中再開 206 検証・`retryable` 伝播・Wi-Fi 確定待ち・`ArtworkStore` ネガティブキャッシュ/世代管理・`SyncCoordinator` 再接続/エコー抑止・ZIP 重複領域検査を実装。
- iOS UI 整理と曲数表記・設定画面整理（`99ba514`）：ライブラリ・詳細・同階層ピッカーの曲数表記を子プレイリスト込みの純粋な `n曲` へ統一、設定タブを PC 版と同じ4カテゴリへ整理しライブ状態表示とテーマ化済み `AppDiagnosticsView`（アラーム診断導線付き）を実装。`FullPlayerView` 375pt 操作行修正・`compactHeader` の単一 `VideoSurface` 維持・`QueuePanel` 画像購読/直列編集/クリア確認、`PlaylistDetailView` の検索×複数選択誤削除防止・編集/選択排他・単一 sheet/dialog/alert 統合・子リスト4分割/階層移動/全体再生設定、`SongRow` 2行化と DL 進捗再描画分離、保存タブ検索/ページング/再生/削除確認、同期画面折りたたみ・ボタン別スピナー、一括追加中止対応を実装。
- ビルド・CI・文書・テスト整備：`.github/workflows/ios.yml` の間接依存 18 ファイル追加、`preview.js` / `capture-pc-screenshots.cjs` モック補完、`audit-release.py` / `package-release.py` / `build-windows.py` / `fetch-ipa.cjs` / `Start.cmd` 補修、`BUILD.md` / `DISCORD.md` / `ERROR-CODES.md` / `GUIDE.md` / `DESIGN.md` 更新と HTML 再生成、`IMPROVEMENT-PLAN.md` の `docs/archive/` 移動、共通フィクスチャ 5 件追加（計 307 件）・`update-path.test.cjs` の `v0.6.6`〜`v0.7.9` 全タグ対応・`.bak` 復旧および Realtime 異常系テストを追加。
- ローカル検証：共通 JS バンドル生成、構文検査（227 ファイル）、リリース監査（`audit-release.py`）、PC UI プレビュー撮影（24 画面・JS エラー 0 件）、Node 全テスト（803 件中 791 成功・環境依存 12 スキップ・失敗 0）を確認。iOS シミュレータービルド・XCTest は GitHub Actions `iOS build` で確認。未確認：Windows 実アプリ（Electron GUI / タスクバー実描画）、iPhone 実機（実画面 / AlarmKit / 通知 / PiP / AltStore）、Bilibili / Discord / Supabase 実通信。

## v0.8.0 iPhone版 PiP 終了時の継続再生と曲切替開始時の停止修正（2026-12-20）

- PiP 終了時の音声継続：`AVPlayerBackend` に `audiovisualBackgroundPlaybackPolicy = .continuesIfPossible` を設定し、`VideoSurface.LayerView` に `pictureInPictureControllerWillStopPictureInPicture`・`timeControlStatus` KVO・背面でのレイヤー分離後の継続通知を追加。`PlaybackEngine` 側で明示的な一時停止（`explicitlyPaused`）・PiP 内事前一時停止を尊重しつつ、PiP 終了直後および AVKit からの遅延一時停止に対して `AVAudioSession` 再有効化と継続再生を行うようにした。
- プレイリスト途中の曲切替開始時停止の解消：`PlaybackEngine.load()` で `prefersVideo` かつ前面（または PiP 中）の場合は保存済み動画を直接 1 回で読み込み、再生開始直後の音声→動画二重ロード・未準備 `AVPlayerItem` への精密シーク・`VideoSurface`/PiP 破棄の連鎖を排除。`AVPlayerBackend` で `.readyToPlay` 前のシークを保留実行し、`.readyToPlay` 到達時および `.AVPlayerItemPlaybackStalled` からの自動復帰・即時 `timeControlStatus` 通知を追加。
- 曲切替と同期・シャッフル・絞り込みの競合解消：`PlaybackEngine` に `transitionDepth` / `pendingResync` を導入して曲切替（`play` / `advance` / `playQueued` / `playQueuedHistory` / `load`）中の `resync()` / `onListViewChanged()` / `resyncShuffleQueue()` 割り込みによる停止やキュー上書きを防止。`PlaylistDetail` / `AutoListDetail` の通常再生開始は `play(..., setShuffle: false)` で原子的切替とし、絞り込み変化後の明示タップ曲・`restoredPending` からのキュー選択も安全に再生開始できるようにした。
- 検証：`PlaybackTests.swift` に PiP 終了継続再生・背面レイヤー分離・事前一時停止尊重・動画直接ロード・曲切替中 `resync` 割り込み・絞り込み変化後タップ・`AVPlayerBackend` 保留シークの回帰テスト 7 件を追加。270ff44 の [iOSビルド](https://github.com/rrrrGit/FavecusPlayer/actions/runs/50641520506) はシミュレーター 248 件すべて成功し、未署名 IPA を作成した。iPhone 実機での PiP × ボタン終了・背面継続・実操作は未確認。

## v0.8.0 配布準備（2026-12-21）

- 版数・変更履歴・説明書を 0.8.0 へ揃えた。ローカルでは Node 全テスト 803 件（791 成功、環境依存 12 件スキップ、失敗 0 件）、構文検査 227 ファイル、資料梱包テスト 3 件、UI リソース監査に成功。
- タスクバーのネイティブ検証で、マウスが外れたときの期待値が旧仕様の `-1` のままだったため、実装（`0`＝ボタン外）へ合わせ、押下状態の解除も検査するようにした。アプリ本体の処理は変更していない。
- Windows 実機での導入・更新・再生、iPhone 実機、Bilibili・Discord・Supabase の実通信は未確認。

<!-- /release -->

## release/v0.8.1 保存音声・音量調整の統合（2026-12-21）

- `feature/media-leveling`（194c6d3）を統合。v0.8.0 でのファイル分割に合わせ、ZIP取り込み時の音量測定は `DownloadService+MediaAndCache.swift`、保存曲を再生時に測らない判定は `PlaybackEngine+SessionExtras.swift` へ移植した。
- iPhone版の試聴ボタンは「再生・音量・シャッフル」の設定画面へ配置。重複音声の整理中は、保存済みデータの一括削除も押せない。
- 起動後の音量測定中に保存先を変更できない不具合を修正（変更前に測定を止め、変更後に新しい保存先を測り直す）。
- ローカル検証：構文検査、Node全テスト（失敗0件）、共通バンドルの期待値照合に成功。iOSはGitHub Actionsで確認。Windows実画面・実機・Bilibili実通信は未確認。
- 残る課題：保存中の「音量を測定中」に中止すると、その曲の測定が終わるまで（最長120秒）待つ。

## 音量調整の試聴（2026-12-15）

PC版の「再生・表示」とiPhone版の「音量」に補正前・補正後・停止ボタンを追加した。自作の同じフレーズを2.4秒ずつ鳴らす。再生中の曲は一時停止し、画面を離れると試聴を終了する。設定値や再生回数は変更しない。

PC側の試聴音をWAVに書き出して測定し、前後半の音量差が16 dBから0 dBに縮まることを確認した。関連するNodeテスト173件成功。次はElectron実再生とiOS実機で出力先・中断・停止時の挙動を確認する。

## 保存音声・音量・アラーム（2026-12-15）

- PC・iPhoneで配信中のAACを高ビットレート順に選択。ダウンロード完了前にRMSを測り、端末内に記録。既存の保存曲は起動後に順次測定する。再生時は記録から−16 dBFSを目標に0.25〜4倍の範囲で補正。無音に近い曲は増幅しない。未保存曲は再生時に測定し、PCの外部配信は同一オリジンのblob音源に限定。
- 保存画面から重複する単独音声を確認して整理。PCは同じ音声パケットのハッシュ、iPhoneは同じメディアキー・長さ・動画の再生可否・音声の推定ビットレートを検証する。再生中や検証不能な候補は見送る。
- iPhoneのアラーム用CAFは2.6 kHzから高域を最大8 dB補正し、ピークを整えて再生成。次は実機で同区間を再録し、通常再生との音色差と音割れの有無を確認する。
- Node全体で766件成功、13件スキップ。破損ファイルの扱いに関する4件は変更前のローカル環境でも失敗。FFmpegで異なる音量のAACと動画の測定、照合と再読込を確認。Electron実再生、配信元との実通信、iOSビルド・シミュレーター・実機は未確認。

## release/v0.8.1 自動消去単語の同期上限（2026-12-21）

- 既存の `sync_title_words` に旧上限 32KB の制約が残るため、`supabase/schema.sql` で 64KB の制約を付け直すようにした（再実行可能）。既存の同期先では `schema.sql` の再実行が必要。

## release/v0.8.1 1枚絵動画判別・サムネイル統一・音声動画統合・並列強化と大量DL詰まり解消（2026-12-21）

- プレイリスト4分割サムネイル廃止：PC版・iPhone版のホームカード・一覧・同階層ピッカー・プレイリスト詳細で自動4分割コラージュを廃止し、単一代表サムネイル表示へ統一。
- サムネイルキャッシュ1枚統一・中央1:1固定・精度向上：PC版・iPhone版とも1曲につき採用画像1枚のみを保持し、1:1切り抜きは中央の一定座標に固定。iPhone版の旧重複フォルダ（`video-frames/`・`frames/`・`focus/`）を起動時に安全整理。320px LBPアニメ顔検出＋実写人物補助・中央1:1重み・クレジット画面/レターボックス減点を追加。
- 音声・動画DL間のサムネイル不変と重複解消：音声保存と動画保存でサムネイル判定基準を統一し、正常な公式表紙（`!flat`）がある場合は後から動画を追加保存してもサムネイルが変わらないようにした。PC版では同一曲の音声・動画レコード間でサムネイルファイルを1枚へ共有・整理（`DeduplicateCovers`）し、iPhone版も確定済みサムネイルの上書きを防止。
- 設定への音声・動画データ統合と安全な重複音声削除：PC版（設定→「保存・データ統合」）およびiPhone版（設定タブ「保存・画質・データ統合」）に音声・動画統合のオン/オフ設定（既定オン）と重複音声削除ボタンを追加。削除前にPCはFFmpeg全パケット検証、iPhoneは `AVAssetReader` による実音声サンプル読取検証と再生中使用中保護を必須化。
- 1枚絵（静止画）動画の自動判別と音声のみ保存フォールバック：PC版・iPhone版のプレイリスト単位動画保存および自動動画保存で、最低画質（360p等）DASHの2段階Range取得（25%/70% → 10%/50%/90%＋セグメント内比較）により完全な1枚絵動画を自動判別し、映像を省いて音声のみ（M4A）で保存（既定オン）。判定結果は端末内キャッシュに保存し、個別1曲の動画保存では判定をバイパス可能。
- ダウンロード・サムネイル並列処理強化と50曲連続投入の詰まり解消：iPhone版 `DownloadService` に最大4曲同時進行の有界待機キュー・保存中追加投入対応・45秒無進捗の停滞自動回復ウォッチドッグを導入し、50曲以上が一気に来ても詰まらず着実に完了するようにした。PC版も最大5曲同時保存・DASH映像/音声の並列転送・45秒無進捗タイムアウト・見積もりスロースタート3並列化へ強化。サムネイルもPC一覧同時6・取得同時5・ローカル抽出3並列、iPhone縮小デコード同時6・完了後処理3並列・一括更新/ローカル抽出3〜4並列へ引き上げ。
- 検証：共通JSバンドル生成、構文検査（232ファイル）、Node全テスト820件（808成功・環境依存12スキップ・失敗0）、PC UIプレビュー撮影（25画面・JSエラー0件）に成功。iOSシミュレータービルド・XCTestはGitHub Actions `iOS build` で確認。未確認：Windows実アプリ（Electron GUI）、iPhone実機、Bilibili実通信。

## 残る確認

- 同期する端末を両方更新し、大きな階層や共有リストで削除ロックの範囲変更、解除を実機で確認する。

- シャッフルのStep 1〜6は完了。実機での大規模リストの応答、実環境のスキップ時刻同期は未確認。端末間で使うには同期先に最新の supabase/schema.sql と supabase/realtime.sql を適用する必要がある。
- iPhone実機で、アプリ切り替えからの小窓復帰、動画からの共有、音声再利用、通知の許可・消音・集中モードごとの動作を確認する。
- 両版で大きな階層と共有リストの移動・削除ロック・復元、同期とオフライン保存を実環境で確認する。リリース時は配布用の版とコミットをそろえて再ビルドする。

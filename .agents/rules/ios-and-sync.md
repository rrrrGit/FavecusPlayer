---
trigger: model_decision
description: iPhone版(ios/)、共有データ仕様(shared/)、プレイリスト同期の設計・実装・検証時に適用。
---

# iPhone版・共通処理・同期

- iPhone版は個人利用専用。DRM・コピー保護・アクセス制限・Bilibiliの拒否応答・Appleの署名制限を回避する処理は実装しない（署名更新はAltStore等の外部ツールに任せる）。
- データ規則（構造・識別・共有形式・同期）は端末共通の処理と `shared/` の共通テストデータを正本とし、Windows版・iPhone版の片方だけで仕様を変えない。
- ファイルパスを曲の識別や同期に使わない。メディア本体・端末パス・認証情報をクラウドへ同期しない。
- SwiftUIで `.scaledToFill()` を使う背景画像は `ZStack` へ直接置かず、`.background` や `Color.clear.overlay { ... }.clipped()` に収めて親レイアウト幅の横膨張を防ぐ（16:9 ワイド画像での `UIHostingController.sizeThatFits` 回帰テストを推奨）。
- SwiftUIの `.clipped()` / `.clipShape()` はタップ当たり判定を切り抜かないため、拡大表示する画像には `.allowsHitTesting(false)` を付け、カード・ボタン・ドラッグ対象には `.contentShape(...)`（`.dragPreview` のみでは不可）を明示して当たり判定を枠内へ限定する。
- アプリ管理下のキャッシュ一括削除（サムネイル更新等）は、管理ディレクトリの既知拡張子・通常ファイルのみを対象とし、曲・プレイリスト・保存済みメディア・非管理ファイルへ一切触れない。
- iOSのシミュレーター確認と実機確認はそれぞれ別に記録する。
- `scripts/build-shared-bundle.cjs` の `MODULES` に `src/` 配下のファイルを追加・削除したら、`.github/workflows/ios.yml` の `paths` も必ず同期する（`test/sync-identity.test.cjs` で検証）。
- Windows 環境から `ios/` 配下を検索・一括修正するときは `**\*.swift` ではなく再帰検索（`Get-ChildItem -Path ios -Recurse -Filter *.swift` 等）を使い、`ios/FavecusPlayerTests/` 直下ファイルを取りこぼさない。
- Swift 編集時は macOS CI 前に以下を静的に確認する：`??` 右辺（`@autoclosure`）に `await` を書かない、`struct` の非隔離プロパティ既定値から `@MainActor` クラスの `init()` を呼ばない、`NSLock` 保持中に同じロックを取るメソッドを再入呼び出ししない（`*Locked` 内部関数で分離する）。
- 共有子リストは複数の親に属する（DAG構造）ため、`flattenedChoices()` など平坦化配列から `Dictionary` を作るときは `Dictionary(uniqueKeysWithValues:)` を使わず `uniquingKeysWith:` で重複を安全に扱う。
- iPhone版の一覧系UI（ホームカード・曲行・子リスト・同階層/移動先ピッカー・キュー・ミニプレーヤー）ではフル画質 `artwork.image(for:)` を直接呼ばず、一覧用の縮小・非同期キャッシュ `artwork.thumbnailImage(for:)` と `hasKnownImage(for:)` を使う（フル画質はヒーローやフル画面プレーヤーに限定）。
- `src/core/library/library-actions.cjs` で既存エントリやリストの同期対象フィールド（例：`url`）を書き換える操作を追加するときは、`src/core/sync/sync-library.cjs` の `fastUnchanged` 判定と `Diff` の両方へ差分検出を必ず追加する。
- `LibraryStore.swift` のごみ箱登録 `for kept in items { trash.add(json: kept) }` は `test/library/bulk-actions.test.cjs` の検証対象のため形式を保ち、復元失敗時は `run(...)` が設定した本来のエラー理由（`notice`）を期限切れ文言で上書きしない。

---
trigger: model_decision
description: Windows版(PC)のレンダラーUI(src/ui/)・ポップオーバー・モーダル・スタイル・UIテストを設計・実装・修正するときに適用。
---

# PC版 UI・レンダラー開発ルール

- **アイコンは絵文字を使わず SVG で統一する**: 削除ロック鍵や操作アイコンなど状態表示にカラー絵文字（`🔒` 等）を使わず、`src/ui/icons.svg` の `<symbol>` を参照する SVG バッジ／ボタンで実装する。
- **ポップアップは共通部品で作る**: 編集・選択・メニューは `src/ui/app/01-popup.js` の `OpenPopup`／`OpenMenu` を使い、押したボタンのそばに1つだけ開く（中に重ねない）。補助の説明は画面に並べず `TipButton`（「?」）へ、オンとオフは `Switch`、選択は `Chips` か `DressSelects` を使う。
- **ポップオーバー／コンテキストメニューのネイティブ動画退避**: 共通部品は退避と閉じる経路を備えている。それ以外で動画領域に重なり得るメニューを作るときは、`src/ui/app.js` の `SendBounds()` の `visible` 条件へ含めて `WebContentsView` を退避し、外側 `pointerdown`・`Escape`・`window blur`・`window resize`・`OpenModal` の 5 経路で確実に閉じ、閉じた後に `SendBounds()` を再送する。
- **一覧遷移・ピッカーのサムネイル表示**: プレイリスト遷移や追加・移動先ピッカーにはサムネイルを表示し、ネイティブ `<select>` ではなくカスタムポップオーバー／ツリー＋`ListArtwork`（`IntersectionObserver` 遅延読込・モーダル終了時 `Reset()`）を使う。
- **`Action()` の同期開始を維持する**: `src/ui/app/01-core.js` の `Action(action)` は、削除系など事前の非同期取得が不可欠な操作を除き、呼び出し直後に同期的に `api.action(action)` を開始する（設定保存のキャンセル回帰テスト `test/ui/list-picker.test.cjs` の前提）。
- **DOM と既存 UI テストとの互換性**:
  - モーダル内の補助ショートカット（最近使った追加先など）は `<input>` ではなく `<button aria-pressed>` で実装し、ツリーの `input:checked` 集計と衝突させない。
  - 初期チェックが必要な `<input type="checkbox">` は HTML 属性だけでなく JS で `.checked = true` を設定する（UI テストハーネス互換）。
  - `#now-title` の `title` 属性は曲名のみを保ち、`.queue-timeline{height:156px` 等の回帰テスト対象プロパティを不用意に崩さない。
- **言葉をそろえる**: 「中のリスト」「上のリスト」「サムネイル／動画」「次に再生」「並べ替え」「再生の記録」「重複とリンク切れ」「曲名から消す語句」を使う（「子」「親」「キュー」「統計」などは使わない）。iPhone版も同じ言葉にする。

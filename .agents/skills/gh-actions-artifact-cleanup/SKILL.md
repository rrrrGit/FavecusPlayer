---
name: gh-actions-artifact-cleanup
description: >-
  Diagnose and resolve GitHub Actions artifact storage quota exhaustion
  ("Artifact storage quota has been hit") by auditing artifact usage via gh api,
  safely deleting expired/old artifacts while retaining the latest required builds,
  and re-running failed workflows. Use when Actions upload-artifact fails with a
  quota error or when the user asks to clean up old GitHub Actions artifacts.
---

# GitHub Actions Artifact 容量整理手順

GitHub Actions の `Upload artifacts` が容量超過（`Artifact storage quota has been hit`）で失敗したとき、またはユーザーが古い Artifact の整理を依頼したときに実行する手順です。

## 1. 現状の Artifact 一覧と容量を確認する

リポジトリ内の全 Artifact をページネーション付きで取得し、名前別・件数・合計容量（MB）を把握する（`gh` は認証設定ファイルとネットワークを使うため、サンドボックスで失敗する場合は必要に応じて昇格実行する）。

```pwsh
gh api --paginate repos/{owner}/{repo}/actions/artifacts --jq '.artifacts[] | [.id, .name, .size_in_bytes, .created_at, .expired] | @tsv'
```

## 2. 残すべき Artifact と削除対象を切り分ける

削除前に必ず以下を確認する：
- **保護対象**:
  - 各主要 Artifact 名（例：`FavecusPlayer-ios-unsigned-ipa`、`windows-release` 等）の**最新 1〜2 件**
  - 現在作業中のブランチ／直近リリースの検証に必要な成果物
- **削除候補**:
  - 上記保護対象を除いた古い世代（特に大容量の `windows-release` や過去ブランチのログ・スクリーンショット等）

ユーザーから明示的な一括整理指示がある場合を除き、保護対象と削除件数・削減見込み容量を提示してから削除する。

## 3. 古い Artifact を削除して残容量を確認する

削除対象の Artifact ID を 1 件ずつ `DELETE` する。

```pwsh
gh api -X DELETE repos/{owner}/{repo}/actions/artifacts/<artifact_id>
```

削除後、再度一覧を取得して残件数と合計容量（MB）が十分下がったことを確認する。

## 4. 失敗していたワークフローを再実行して検証する

容量超過で失敗していたランを再実行し、完了まで確認する。

```pwsh
gh run rerun <run_id>
gh run watch <run_id> --exit-status
```

#!/bin/sh
# Cloud Build (manifest-sync) のビルド開始前（pre-build）および :platform タグ更新直前（pre-tag）に、
# 対象コミットが main ブランチの最新先端であることを検証する。
# 古いビルドによる巻き戻しや、手動 gcloud builds submit による未コミット反映を防ぐ。
set -eu

mode="${1:-pre-build}"
commit_sha="${COMMIT_SHA:-}"
repo_url="${REPO_URL:-}"

if ! printf '%s' "${commit_sha}" | grep -Eq '^[0-9a-f]{40}$'; then
  echo "ERROR: COMMIT_SHA が 40 桁の SHA ではありません。" >&2
  echo "このビルドは manifest-sync トリガー（main への push）から起動する必要があります。gcloud builds submit では実行できません。" >&2
  exit 1
fi

if [ -z "${repo_url}" ]; then
  echo "ERROR: REPO_URL が設定されていません。" >&2
  exit 1
fi

if ! ls_out="$(git ls-remote "${repo_url}" refs/heads/main)"; then
  if [ "${mode}" = "pre-tag" ]; then
    echo "ERROR: タグ更新前の git ls-remote が失敗しました。main の先端を確認できないため中断します。" >&2
  else
    echo "ERROR: git ls-remote が失敗しました。main の先端を確認できないためビルドを中断します。" >&2
  fi
  exit 1
fi

main_sha="$(printf '%s\n' "${ls_out}" | cut -f1)"
if ! printf '%s' "${main_sha}" | grep -Eq '^[0-9a-f]{40}$'; then
  echo "ERROR: main の先端コミットを取得できませんでした。" >&2
  exit 1
fi

if [ "${main_sha}" != "${commit_sha}" ]; then
  if [ "${mode}" = "pre-tag" ]; then
    echo "ERROR: ビルド中に main が進みました（main: ${main_sha}, build: ${commit_sha}）。" >&2
    echo "新しいコミットのビルドが platform タグを更新するため、このビルドのタグ付けは中断します。" >&2
  else
    echo "ERROR: main にはこのコミットより新しいコミットがあります（main: ${main_sha}）。" >&2
    echo "新しいコミットのビルドが platform タグを更新するため、このビルドは中断します。古いビルドで platform を巻き戻さないための措置です。" >&2
  fi
  exit 1
fi

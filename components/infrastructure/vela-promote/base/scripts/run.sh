#!/usr/bin/env bash
set -eufo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case ":${PATH}:" in
  *":/tools:"*) ;;
  *) export PATH="${PATH}:/tools" ;;
esac

# Secret Manager 登録時の末尾改行を除去し、空白・制御文字・設定インジェクション文字を拒否する
while [[ "${GITHUB_TOKEN:-}" == *$'\n' ]] || [[ "${GITHUB_TOKEN:-}" == *$'\r' ]]; do
  GITHUB_TOKEN="${GITHUB_TOKEN%[$'\r\n']}"
done
if [ -z "${GITHUB_TOKEN:-}" ]; then
  echo "ERROR: GITHUB_TOKEN が設定されていません" >&2
  exit 1
fi
if [[ "${GITHUB_TOKEN}" =~ [[:space:][:cntrl:]\"\\] ]]; then
  echo "ERROR: GITHUB_TOKEN に不正な文字（空白・制御文字・引用符・バックスラッシュ）が含まれています" >&2
  exit 1
fi

WORK=$(mktemp -d /tmp/promote.XXXXXX)
trap 'rm -rf "${WORK}"' EXIT

export HOME="${WORK}/home"
mkdir -m 700 "${HOME}"

is_dns_label() {
  local val=$1
  local LC_ALL=C
  [ "${#val}" -ge 1 ] && [ "${#val}" -le 63 ] && [[ "${val}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]
}

is_reserved_namespace() {
  case "$1" in
    default | kube-* | vela-system | velaux-store | infra | kyverno | external-secrets | reloader | headlamp | dev-access | config-management-* | resource-group-system | gmp-* | gke-* | prod | prod-*)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# tg-local-prod-<app> (ConfigMap 名) と local-prod-<app> (ラベル値) が DNS-1123 ラベル上限 (63 文字) に
# 収まるよう 1〜49 文字に制限し、予約済み Namespace 名・dev-*・プラットフォーム予約名も拒否する。
is_valid_app_name() {
  local app=$1
  local LC_ALL=C
  [ "${#app}" -ge 1 ] && [ "${#app}" -le 49 ] || return 1
  [[ "${app}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || return 1
  if is_reserved_namespace "${app}"; then
    return 1
  fi
  case "${app}" in
    dev-* | vela | velaux | kubevela | dashboard | backup)
      return 1
      ;;
  esac
  return 0
}

# Config Sync 管理下の Namespace は昇格の元にしない。
is_config_sync_managed() {
  [ "$(kubectl get ns "$1" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null)" = "configmanagement.gke.io" ]
}

# KubeVela / VelaUX が作った dev の Namespace かどうか（ラベル usage.oam.dev/runtime=target）。
# 取得に失敗したときは空になるので、偽（対象外）として扱う。
is_vela_dev_namespace() {
  [ "$(kubectl get ns "$1" -o jsonpath='{.metadata.labels.usage\.oam\.dev/runtime}' 2>/dev/null)" = "target" ]
}

matches_open_pr_head() {
  local head_ref=$1
  local target_app=$2
  local LC_ALL=C
  case "${head_ref}" in
    "promote/${target_app}-"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

reset_repo_to_main() {
  git reset --hard -q
  git clean -fdq
  git checkout -f -q main
  git reset --hard -q origin/main
  git clean -fdq
}

git config --global user.email "vela-promote@wax100.io"
git config --global user.name "vela-promote"
git config --global http.lowSpeedLimit 1000
git config --global http.lowSpeedTime 60
# トークンを remote URL や curl のコマンドライン引数 (-H) に渡すと、失敗時ログや
# /proc/<pid>/cmdline に残る。両方とも 0600 の設定ファイル経由で渡す。
git config --global credential.helper "store --file=${HOME}/.git-credentials"
(
  umask 077
  printf 'https://x-access-token:%s@github.com\n' "${GITHUB_TOKEN}" > "${HOME}/.git-credentials"
  printf 'header = "Authorization: Bearer %s"\n' "${GITHUB_TOKEN}" > "${HOME}/.curl-auth"
)
git clone --depth 1 "https://github.com/${PLATFORM_REPO}.git" "${WORK}/repo"
cd "${WORK}/repo"

# 対象は 2 種類（どちらも dev の Namespace で集める）:
#   1. 初回昇格: wax100.io/promote=true のラベルが付いた Namespace
#   2. 追従: すでに components/apps/<app> に居るアプリ（ラベル不要で差分を拾う）。
#      dev の Namespace は dev-<app> か <app>（この順で、あるほうを使う）
# アプリ名 <app> は dev の Namespace 名から先頭の dev- を外したもの（無ければそのまま）。
# 本番の Namespace（prod-<app>）・ホスト名・components/apps/<app> はこの名前で作る。
LABELED_RAW=$(kubectl get ns -l wax100.io/promote=true -o jsonpath='{.items[*].metadata.name}')
read -r -a labeled_candidates <<< "${LABELED_RAW}"
LABELED=()
for ns in "${labeled_candidates[@]}"; do
  [ -z "${ns}" ] && continue
  if ! is_dns_label "${ns}"; then
    echo "skip ${ns}: Namespace 名が DNS-1123 ラベル形式ではありません"
    continue
  fi
  if is_reserved_namespace "${ns}"; then
    echo "skip ${ns}: システム・プラットフォーム・本番の Namespace は昇格の元にできない"
    continue
  fi
  if is_config_sync_managed "${ns}"; then
    echo "skip ${ns}: Config Sync 管理下の Namespace は昇格の元にできない"
    continue
  fi
  # ラベルを付けるだけで任意の Namespace の中身を PR に出せないよう、追従と同じ条件にする。
  # vela-promote-boundary（VAP）も usage.oam.dev/runtime=target の Namespace にしか印を付けさせない。
  if ! is_vela_dev_namespace "${ns}"; then
    echo "skip ${ns}: VelaUX が作った dev の Namespace（usage.oam.dev/runtime=target）ではありません"
    continue
  fi
  LABELED+=("${ns}")
done

TRACKED=()
# ディレクトリだけを拾う。components/apps には kustomization.yaml など
# アプリではないファイルも居るため、ls では取り違える。
if [ -d components/apps ]; then
  while IFS= read -r tracked_app; do
    [ -z "${tracked_app}" ] && continue
    if ! is_valid_app_name "${tracked_app}"; then
      echo "skip components/apps/${tracked_app}: アプリ名が昇格先の命名規則に適合しません"
      continue
    fi
    # 2 つの候補のどちらも、VelaUX が作った dev の Namespace（usage.oam.dev/runtime=target）に限る。
    # bare の <app> は、dev- を付けない Namespace 名のアプリを拾うための候補（app は ${ns#dev-} で決まる）。
    # dev-<app> が消えた後に、同じ名前の無関係な Namespace を昇格元にしないよう、
    # 両方に同じ確認を通す（予約済み・本番・Config Sync 管理下の Namespace は外す）。
    for ns in "dev-${tracked_app}" "${tracked_app}"; do
      if ! is_dns_label "${ns}" || is_reserved_namespace "${ns}" || is_config_sync_managed "${ns}"; then
        continue
      fi
      if kubectl get ns "${ns}" >/dev/null 2>&1 && is_vela_dev_namespace "${ns}"; then
        TRACKED+=("${ns}")
        break
      fi
    done
  done < <(find components/apps -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort)
fi

TARGETS=()
APPS=""
for ns in "${LABELED[@]}" "${TRACKED[@]}"; do
  [ -z "${ns}" ] && continue
  if ! is_dns_label "${ns}"; then
    echo "skip ${ns}: Namespace 名が DNS-1123 ラベル形式ではありません"
    continue
  fi
  if is_reserved_namespace "${ns}"; then
    echo "skip ${ns}: システム・プラットフォーム・本番の Namespace は昇格の元にできない"
    continue
  fi
  if is_config_sync_managed "${ns}"; then
    echo "skip ${ns}: Config Sync 管理下の Namespace は昇格の元にできない"
    continue
  fi
  app="${ns#dev-}"
  if ! is_valid_app_name "${app}"; then
    echo "skip ${ns}: アプリ名 (${app}) が昇格先の命名規則に適合しません（1〜49文字・予約名/dev-*/プラットフォームホスト名不可）"
    continue
  fi
  # 同じアプリ名になる Namespace（dev-x と x）は 1 つだけ扱う（ラベルを付けた方を優先）
  case " ${APPS} " in *" ${app} "*) echo "skip ${ns}: ${app} は別の Namespace で扱う"; continue ;; esac
  if ! kubectl get ns "${ns}" >/dev/null 2>&1; then
    echo "skip ${ns}: dev namespace は存在しない"
    continue
  fi
  TARGETS+=("${ns}")
  APPS="${APPS} ${app}"
done

if [ "${#TARGETS[@]}" -eq 0 ]; then
  echo "対象なし"
  exit 0
fi

# 既に開いている昇格 PR の head ブランチ一覧（同じアプリで PR を乱立させない）
# ページングする。100 件を超えたときに古い PR を見落として
# 同じアプリの PR を二重に立てないため。HTTP エラー時は -f で即中断する。
OPEN_HEADS=()
page=1
max_pages=20
while [ "${page}" -le "${max_pages}" ]; do
  pulls_json="${WORK}/pulls-${page}.json"
  if ! curl -fsSL \
    --connect-timeout 15 --max-time 60 --proto =https \
    -K "${HOME}/.curl-auth" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${PLATFORM_REPO}/pulls?state=open&per_page=100&page=${page}" \
    > "${pulls_json}"; then
    echo "ERROR: GitHub の open PR 一覧の取得に失敗しました (page=${page})" >&2
    exit 1
  fi
  parsed=$(PLATFORM_REPO="${PLATFORM_REPO}" ruby -EUTF-8:UTF-8 "${SCRIPT_DIR}/github_pr.rb" parse-open-prs "${pulls_json}")
  rm -f "${pulls_json}"
  pr_count=${parsed%%$'\n'*}
  chunk=""
  if [[ "${parsed}" == *$'\n'* ]]; then
    chunk=${parsed#*$'\n'}
  fi
  if [ -n "${chunk// /}" ]; then
    read -r -a chunk_refs <<< "${chunk}"
    OPEN_HEADS+=("${chunk_refs[@]}")
  fi
  if [ "${pr_count}" -lt 100 ]; then
    break
  fi
  if [ "${page}" -eq "${max_pages}" ]; then
    echo "ERROR: open PR が $((max_pages * 100)) 件以上あり全件確認できないため中断します" >&2
    exit 1
  fi
  page=$((page + 1))
done

KINDS="applications.core.oam.dev,deployment,statefulset,daemonset,cronjob,service,ingress,configmap,pvc,hpa,serviceaccount,networkpolicy"
failed=0

for ns in "${TARGETS[@]}"; do
  # dev-<app> / <app> → <app>（上の対象集めと同じ規則）
  app="${ns#dev-}"
  echo "=== ${ns} → prod-${app} ==="

  skip=0
  for head in "${OPEN_HEADS[@]}"; do
    # promote/<app>-<14桁UTCタイムスタンプ> と厳密に照合する。
    # promote/${app}-* のような前方一致にすると foo-admin の PR が foo を塞いでしまう。
    if matches_open_pr_head "${head}" "${app}"; then
      echo "skip ${app}: 昇格 PR が既に開いている (${head})"
      skip=1
      break
    fi
  done
  [ "${skip}" = "1" ] && continue

  # 前の Namespace の生成物を持ち越さない
  reset_repo_to_main
  branch="promote/${app}-$(date -u +%Y%m%d%H%M%S)"
  git checkout -B "${branch}" origin/main -q

  notes="${WORK}/notes-${app}.md"
  raw_yaml="${WORK}/raw-${app}.yaml"
  rm -f "${notes}" "${raw_yaml}"

  if ! single=$(kubectl get ns "${ns}" -o jsonpath='{.metadata.labels.wax100\.io/single-replica}'); then
    echo "ERROR: ${ns} のラベル取得に失敗しました。ラベルは残したままにする" >&2
    failed=1
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi
  if ! public_ingress=$(kubectl get ns "${ns}" -o jsonpath='{.metadata.labels.wax100\.io/public}'); then
    echo "ERROR: ${ns} のラベル取得に失敗しました。ラベルは残したままにする" >&2
    failed=1
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi
  [ "${single}" = "true" ] && echo "${ns}: 1 台で動かす (wax100.io/single-replica=true)"
  [ "${public_ingress}" = "true" ] && echo "${ns}: 公開 Ingress を自動生成する (wax100.io/public=true)"

  # NOTE: `{ kubectl get ...; } | ruby promote.rb || rc=$?` のようにパイプの左辺に
  # 複合コマンドを置くと bash の仕様で `{ ... }` 内の set -e が無効になり、一部の
  # 取得に失敗した不完全な YAML がそのまま promote.rb に渡ってしまう。
  # kubectl get の終了コードを個別に検査してから promote.rb を実行する。
  if ! kubectl get "${KINDS}" -n "${ns}" -o yaml --show-managed-fields=false > "${raw_yaml}"; then
    echo "ERROR: ${ns} のリソース取得に失敗しました。ラベルは残したままにする" >&2
    rm -f "${raw_yaml}" "${notes}"
    failed=1
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi

  # promote.rb の終了コード:
  #   0 = 生成した / 3 = 昇格対象が無い (正常) / それ以外 = 失敗
  rc=0
  APP="${app}" OUT="components/apps/${app}" NOTES="${notes}" \
    SOURCE_NAMESPACE="${ns}" \
    SINGLE_REPLICA="${single}" PUBLIC_INGRESS="${public_ingress}" \
    APPS_DOMAIN="${APPS_DOMAIN}" ruby -EUTF-8:UTF-8 "${SCRIPT_DIR}/promote.rb" < "${raw_yaml}" || rc=$?
  rm -f "${raw_yaml}"

  if [ "${rc}" = "3" ]; then
    echo "skip ${ns}: 昇格できるリソースが無い"
    rm -f "${notes}"
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi
  if [ "${rc}" != "0" ]; then
    echo "ERROR: ${ns} のエクスポートに失敗。ラベルは残したままにする"
    rm -f "${notes}"
    failed=1
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi

  # components/apps/kustomization.yaml の一覧に追記する（重複はしない）。
  # コメントが消えないようヘッダを維持し、Prettier (format-and-lint.yml) と一致する
  # 2 スペースインデントで書き出す。
  if ! NS="${app}" ruby -EUTF-8:UTF-8 "${SCRIPT_DIR}/update_apps_kustomization.rb"; then
    echo "ERROR: ${ns} の components/apps/kustomization.yaml 更新に失敗。ラベルは残したままにする" >&2
    rm -f "${notes}"
    failed=1
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi

  # NOTE: git diff は追跡済みファイルしか見ない。生成物は
  #       新規ファイルのことがあるため、先に add してから判定する。
  #       これを怠ると「差分なし」と誤判定して PR が立たない。
  git add -A
  if git diff --cached --quiet; then
    echo "${ns}: 差分なし"
    kubectl label ns "${ns}" wax100.io/promote=tracked --overwrite >/dev/null \
      || echo "WARN: ${ns} に追従ラベルを付けられませんでした" >&2
    rm -f "${notes}"
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi

  git commit -q -m "promote(${app}): sync app definition from KubeVela dev environment (${ns})"
  if ! git push -q -u origin "${branch}"; then
    echo "ERROR: ${ns} のブランチ push に失敗 (${branch})。ラベルは残したままにする" >&2
    rm -f "${notes}"
    failed=1
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi

  # コマンドライン引数 (-d "...") やパイプ直結だと失敗時の切り分けと HTTP 応答の記録ができないため、
  # 一時ファイル経由で POST し（POST に -L は付けない）、失敗時は push 済みブランチも片付ける。
  pr_body_json="${WORK}/pr-body.json"
  pr_resp_json="${WORK}/pr-resp.json"
  rm -f "${pr_body_json}" "${pr_resp_json}"
  if ! NOTES_FILE="${notes}" NS="${ns}" APP="${app}" BRANCH="${branch}" \
    ruby -EUTF-8:UTF-8 "${SCRIPT_DIR}/github_pr.rb" build-pr-body > "${pr_body_json}"; then
    echo "ERROR: ${ns} の Pull Request 本文 JSON 生成に失敗。push 済みブランチ (${branch}) を削除します" >&2
    git push -q origin --delete "${branch}" >/dev/null 2>&1 || true
    rm -f "${notes}" "${pr_body_json}" "${pr_resp_json}"
    failed=1
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi

  http_code=""
  curl_rc=0
  http_code=$(curl -sS \
    --connect-timeout 15 --max-time 60 --proto =https \
    -K "${HOME}/.curl-auth" \
    -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/json" \
    -w '%{http_code}' \
    -o "${pr_resp_json}" \
    "https://api.github.com/repos/${PLATFORM_REPO}/pulls" \
    --data-binary "@${pr_body_json}") || curl_rc=$?
  if [ "${curl_rc}" -ne 0 ] || [ "${http_code}" != "201" ]; then
    err_snippet=""
    if [ -f "${pr_resp_json}" ]; then
      err_snippet=$(head -c 500 "${pr_resp_json}" | tr '\r\n' '  ')
      err_snippet="${err_snippet//"${GITHUB_TOKEN}"/[REDACTED]}"
    fi
    echo "ERROR: ${ns} の Pull Request 作成に失敗 (curl_rc=${curl_rc}, http=${http_code:-none}): ${err_snippet}" >&2
    echo "  push 済みブランチ (${branch}) を削除します。" >&2
    git push -q origin --delete "${branch}" >/dev/null 2>&1 || true
    rm -f "${notes}" "${pr_body_json}" "${pr_resp_json}"
    failed=1
    reset_repo_to_main
    git branch -D "${branch}" >/dev/null 2>&1 || true
    continue
  fi
  rm -f "${pr_body_json}" "${pr_resp_json}"

  OPEN_HEADS+=("${branch}")
  rm -f "${notes}"

  # PR が立った Namespace は追従対象として記録する
  kubectl label ns "${ns}" wax100.io/promote=tracked --overwrite >/dev/null \
    || echo "WARN: ${ns} に追従ラベルを付けられませんでした（次回も初回昇格として扱われます）" >&2
  reset_repo_to_main
  git branch -D "${branch}" >/dev/null 2>&1 || true
done

exit "${failed}"

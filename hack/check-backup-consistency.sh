#!/usr/bin/env bash
# バックアップ・セキュリティポリシー・KubeVela 定義・イメージ固定の整合性チェックラッパー。
# 検証本体は hack/check-consistency.rb に分離している（cargo make validate / CI から呼ばれる）。
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
cd "${script_dir}/.."

# NOTE: 読み込む YAML やスクリプトはロケール既定の文字コードで解釈されるため、
#       LANG=C / POSIX の端末でも落ちないよう UTF-8 を明示する。
exec ruby -E UTF-8:UTF-8 "${script_dir}/check-consistency.rb" "$@"

#!/usr/bin/env ruby
# frozen_string_literal: true

# vela-promote が GitHub Pull Request API の応答解析およびリクエスト JSON 構築を行うヘルパー。
#
# サブコマンド:
#   parse-open-prs <json_path>  - open PR 一覧 JSON から件数（1行目）と対象リポの head ref 一覧（2行目）を出力
#                                 環境変数: PLATFORM_REPO
#   build-pr-body               - 昇格 PR の作成 JSON を標準出力へ出力
#                                 環境変数: NS, APP, BRANCH, NOTES_FILE (任意)

require "json"

def parse_open_prs(json_path)
  platform_repo = ENV.fetch("PLATFORM_REPO")
  # 読めない応答を「PR なし」と扱うと、同じアプリの昇格 PR を二重に立てる。
  # 黙って空にせず失敗させる（呼び出し元の set -e でジョブごと止まる）。
  begin
    data = JSON.parse(File.read(json_path, encoding: "UTF-8"))
  rescue JSON::ParserError => e
    abort "GitHub の PR 一覧を解釈できません: #{e.message}"
  end
  abort "GitHub の PR 一覧が配列ではありません: #{data.inspect[0, 200]}" unless data.is_a?(Array)

  refs = data.filter_map do |pr|
    next unless pr.is_a?(Hash)

    head = pr["head"]
    next unless head.is_a?(Hash)

    if head.key?("repo")
      repo = head["repo"]
      next unless repo.is_a?(Hash) && repo["full_name"] == platform_repo
    end
    ref = head["ref"].to_s
    ref unless ref.empty? || ref.match?(/\s/)
  end
  puts data.size
  puts refs.join(" ")
end

def build_pr_body
  # NOTE: encoding を明示しないと、ロケールが POSIX のコンテナでは
  #       US-ASCII として読まれ、UTF-8 の本文と連結した瞬間に
  #       Encoding::CompatibilityError で落ちる。
  notes_path = ENV["NOTES_FILE"].to_s
  notes = !notes_path.empty? && File.exist?(notes_path) ? File.read(notes_path, encoding: "UTF-8").scrub : ""
  ns = ENV.fetch("NS")
  app = ENV.fetch("APP")
  branch = ENV.fetch("BRANCH")

  body = <<~BODY + notes
    KubeVela / VelaUX の dev 環境 `#{ns}` から自動生成された昇格 PR です。
    マージすると Config Sync が `prod-#{app}` へ同期し、`overlays/production/velaux-sync.yaml` 経由で
    VelaUX の **Production (GitOps Read-Only)** プロジェクトからも状態・ログ・トポロジを閲覧できます。

    - `base/` … dev の KubeVela Application（および補助リソース。再昇格で上書きされる）
    - `overlays/production/` … 本番の差分（`namespace.yaml` と `velaux-sync.yaml` 以外は初回のみ生成し、以降は上書きしない）

    ## この PR で必要な作業

  BODY
  if body.length > 60_000
    body = "#{body[0, 60_000]}\n\n...(本文が長すぎるため以降を省略しました)\n"
  end

  puts JSON.dump(
    title: "promote(#{app}): 本番へ昇格",
    head: branch,
    base: "main",
    body: body
  )
end

case ARGV[0]
when "parse-open-prs"
  abort "usage: github_pr.rb parse-open-prs <pulls_json>" unless ARGV.size == 2
  parse_open_prs(ARGV[1])
when "build-pr-body"
  abort "usage: github_pr.rb build-pr-body" unless ARGV.size == 1
  build_pr_body
else
  abort "unknown subcommand: #{ARGV[0].inspect}"
end

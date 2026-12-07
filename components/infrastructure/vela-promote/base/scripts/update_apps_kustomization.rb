#!/usr/bin/env ruby
# frozen_string_literal: true

# components/apps/kustomization.yaml に昇格対象アプリ (<NS>/overlays/production) を
# 重複なく追記する。コメントヘッダを維持し、Prettier (format-and-lint.yml) と一致する
# 2 スペースインデントで書き出す。
#
# 環境変数:
#   NS                     - アプリ名（例: robopolice）
#   APPS_KUSTOMIZATION_PATH - 対象ファイルパス（既定: components/apps/kustomization.yaml）

require "fileutils"
require_relative "yaml_codec"
require_relative "secret_scanner"

path = ENV.fetch("APPS_KUSTOMIZATION_PATH", "components/apps/kustomization.yaml")
orig_raw = File.exist?(path) ? File.read(path, encoding: "UTF-8") : ""
abort "#{path} に不正な UTF-8 バイト列が含まれています" unless orig_raw.valid_encoding?

raw = orig_raw.sub(/\A\uFEFF/, "").gsub("\r\n", "\n").tr("\r", "\n")
raw = "" if raw.match?(/\A\s*\z/)
raw = "#{raw}\n" if !raw.empty? && !raw.end_with?("\n")

docs = safe_load_yaml_docs(raw)
abort "#{path} に複数の YAML ドキュメントが含まれています" if docs.size > 1
doc = docs.first
abort "#{path} のトップレベルがマッピングではありません: #{doc.class}" if !doc.nil? && !doc.is_a?(Hash)
doc ||= {}

res_val = doc["resources"]
abort "#{path} の resources が配列ではありません: #{res_val.class}" unless res_val.nil? || res_val.is_a?(Array)
abort "#{path} の resources に非スカラ要素が含まれています" if Array(res_val).any? { |x| x.is_a?(Hash) || x.is_a?(Array) }

entries = Array(res_val).filter_map do |x|
  s = normalize_utf8(x.to_s).strip
  s unless s.empty?
end
entry = "#{ENV.fetch('NS')}/overlays/production"
if orig_raw == raw &&
   res_val == entries &&
   res_val.all? { |x| x.encoding == Encoding::UTF_8 } &&
   entries.include?(entry) &&
   entries.uniq.length == entries.length
  exit 0
end
entries = (entries + [entry]).uniq.sort

header = <<~HEAD
  apiVersion: kustomize.config.k8s.io/v1beta1
  kind: Kustomization

  # 本番で稼働するアプリケーション。
  # KubeVela / VelaUX の dev 環境から昇格された Pull Request がこの一覧に追記する。
  # ここに載ったものは Config Sync が管理し、VelaUX / KubeVela からは変更できない
  # (addons/kyverno/base/ の velaux-namespace-boundary / velaux-cluster-boundary / vela-core-boundary)。
HEAD
rendered_res = yaml_doc({ "resources" => entries })

FileUtils.mkdir_p(File.dirname(path))
if doc.keys.all? { |k| %w[apiVersion kind resources].include?(k) } &&
   (doc["apiVersion"].nil? || doc["apiVersion"] == "kustomize.config.k8s.io/v1beta1") &&
   (doc["kind"].nil? || doc["kind"] == "Kustomization")
  File.write(path, header + rendered_res)
  exit 0
end

lead = []
raw.split("\n", -1).each do |line|
  if line.match?(/\A[ \t]*\z/)
    lead << "" if !lead.empty? && lead.last != ""
  elsif line.match?(/\A(?:---(?:[ \t]+(?:#.*)?)?|%.*)\z/)
    next
  elsif line.match?(/\A[ \t]*#/)
    c = line.sub(/\A[ \t]+/, "").sub(/[ \t]+\z/, "")
    lead << c unless c.match?(/[\x00-\x08\x0B-\x1F\x7F\u0085\u2028\u2029\uFEFF\uFFFE\uFFFF]/)
  else
    break
  end
end
lead_prefix = lead.empty? ? "" : "#{lead.join("\n")}\n"

merged = {}
merged["apiVersion"] = doc["apiVersion"].nil? ? "kustomize.config.k8s.io/v1beta1" : doc["apiVersion"]
merged["kind"] = doc["kind"].nil? ? "Kustomization" : doc["kind"]
doc.each { |k, v| merged[k] = v unless %w[apiVersion kind resources].include?(k) }
merged["resources"] = entries
File.write(path, "#{lead_prefix}#{yaml_doc(merged)}")

#!/usr/bin/env ruby
# frozen_string_literal: true

# KubeVela / VelaUX の dev Namespace にデプロイされた Application と補助リソースを、
# components/apps/<app>/{base,overlays/production} の形に整形する。
#
# 入力 : STDIN に kubectl get ... -o yaml (List)
# 引数 : APP=アプリ名（dev の Namespace dev-<app> から dev- を外したもの。1〜49 文字）
#        SOURCE_NAMESPACE=アプリの dev の Namespace
#        OUT=出力先ディレクトリ  NOTES=PR 本文に差し込むメモの出力先
#        APPS_DOMAIN=公開ドメイン (既定 wax100.io)
#        SINGLE_REPLICA=true なら Deployment 系コンポーネント (webservice / worker) をすべて
#                       1 台固定 (scaler: replicas 1 + k8s-update-strategy: Recreate) にする
#        PUBLIC_INGRESS=true なら dev に Ingress / gateway trait が無くても
#                       overlays/production/ingress.yaml を初回生成する
#
# 生成物:
#   base/application.yaml                    サニタイズ済み KubeVela Application CR（再昇格で上書き）
#   base/resources.yaml                      非所有の補助リソース（存在するときのみ。無ければ削除）
#   base/kustomization.yaml
#   overlays/production/kustomization.yaml   初回のみ（NamespaceTransformer / unsetOnly: true）
#   overlays/production/namespace.yaml       毎回上書き
#   overlays/production/velaux-sync.yaml     毎回上書き（VelaUX Production 読取専用可視化用）
#   overlays/production/ingress.yaml         初回のみ（dev に Ingress/gateway があるか PUBLIC_INGRESS=true のとき）
#   overlays/production/external-secret.yaml 初回のみ。値は Secret Manager に入れる
#   overlays/production/hpa.yaml             初回のみ。CPU 使用率で Deployment の台数を変える
#   overlays/production/pdb.yaml             初回のみ。ノードの入れ替え時も最低 1 台を残す
#
# 終了コード: 0 = 生成した / 3 = 昇格対象が無い（正常） / それ以外 = 失敗
require "yaml"
require "json"
require "date"
require "fileutils"
require "digest"
require "set"

APP = ENV.fetch("APP")
OUT = ENV.fetch("OUT")
NOTES = ENV["NOTES"]
APPS_DOMAIN = ENV.fetch("APPS_DOMAIN", "wax100.io")
SOURCE_NAMESPACE = ENV["SOURCE_NAMESPACE"].to_s
SINGLE_REPLICA = ENV["SINGLE_REPLICA"].to_s == "true"
PUBLIC_INGRESS = ENV["PUBLIC_INGRESS"].to_s == "true"

DNS_LABEL_RE = /\A[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\z/
RESERVED_NS_RE = /\A(?:
  default |
  kube-.* |
  vela-system |
  velaux-store |
  infra |
  kyverno |
  external-secrets |
  reloader |
  headlamp |
  dev-access |
  config-management-.* |
  resource-group-system |
  gmp-.* |
  gke-.* |
  prod | prod-.*
)\z/x
# プラットフォーム管理 UI・予約 Namespace が使用する予約名（PROJECT.md / terraform/cloudflare-tunnel.tf）
RESERVED_APP_NAMES = %w[
  vela velaux kubevela dashboard backup
  infra kyverno headlamp reloader dev-access default prod
].freeze

EXIT_NOTHING_TO_DO = 3

# ---------------------------------------------------------------------------
# 何を持ち込むか（KubeVela curated definitions との 1:1 許可リスト）
# ---------------------------------------------------------------------------

# 許可した Kind のみを Git に書き出す。KubeVela Application が生成する子リソース
# (Deployment / Service / ConfigMap / PVC / SA 等) は ownerReferences または OAM ラベルで除外し、
# Application CR 自体と非所有の補助 ConfigMap / ServiceAccount / PersistentVolumeClaim のみを昇格する。
ALLOWED_KINDS = %w[
  Application ConfigMap ServiceAccount PersistentVolumeClaim
].freeze

# addons/kubevela/base/definitions/ の 5 ComponentDefinitions
ALLOWED_COMPONENT_TYPES = %w[
  webservice worker task cron-task statefulset
].freeze
DEPLOYMENT_COMPONENT_TYPES = %w[webservice worker].freeze

# Dev のホスト名を持つ Ingress 系 trait は除去し、必要に応じて ClusterIP の expose trait を合成する
INGRESS_TRAIT_TYPES = %w[
  gateway ingress ingress-1-20 pure-ingress
].freeze

# addons/kubevela/base/definitions/ の 25 TraitDefinitions から Ingress 系を除いた許可リスト
ALLOWED_TRAIT_TYPES = %w[
  scaler env storage volumes pvc resource cpuscaler hpa expose command
  init-container sidecar startup-probe lifecycle labels annotations
  securitycontext podsecuritycontext service-account k8s-update-strategy
  affinity topologyspreadconstraints hostalias
].freeze

# addons/kubevela/base/definitions/ の 6 PolicyDefinitions
ALLOWED_POLICY_TYPES = %w[
  topology override apply-once read-only garbage-collect shared-resource
].freeze

# addons/kubevela/base/definitions/ の 7 WorkflowStepDefinitions
ALLOWED_WORKFLOW_STEP_TYPES = %w[
  deploy apply-component apply-application suspend step-group
  clean-jobs print-message-in-status
].freeze

# Kyverno の generate ルール（clusterpolicy-environment-isolation.yaml）が配る NetworkPolicy。
KYVERNO_NETWORK_POLICIES = %w[
  environment-isolation
  dev-access-relay
  dev-to-dev
].freeze

VOLATILE_META = %w[
  resourceVersion uid creationTimestamp generation selfLink managedFields
  ownerReferences finalizers namespace
].freeze

VELA_VOLATILE_ANNO = %w[
  deployment.kubernetes.io/revision
  kubectl.kubernetes.io/last-applied-configuration
  kubectl.kubernetes.io/restartedAt
  meta.helm.sh/release-namespace
  app.oam.dev/deployVersion
  app.oam.dev/publishVersion
  app.oam.dev/workflowVersion
  app.oam.dev/appName
  app.oam.dev/appAlias
  app.oam.dev/workflowName
  app.oam.dev/kubevela-version
  oam.dev/kubevela-version
  app.oam.dev/restart-workflow
  app.oam.dev/username
  app.oam.dev/group
  app.oam.dev/service-account-name
  app.oam.dev/last-applied-configuration
  app.oam.dev/last-applied-time
  config.k8s.io/owning-inventory
].freeze

VOLATILE_ANNO_PREFIX = /\A(?:(?:pv|volume\.beta|volume)\.kubernetes\.io|config(?:sync|management)\.gke\.io)\//

VELA_VOLATILE_LABELS = %w[
  app.oam.dev/source-of-truth
  app.oam.dev/appName
  app.oam.dev/name
].freeze
VELA_VOLATILE_LABEL_PREFIX = /\Aux\.oam\.dev\//

VOLATILE_PVC_FIELDS = %w[volumeName dataSource dataSourceRef selector].freeze
RWO_ACCESS_MODES = %w[ReadWriteOnce ReadWriteOncePod].freeze

# addons/kyverno/base/clusterpolicy-app-hardening.yaml (deny-dangerous-capabilities) と完全一致する
# Baseline PSS 許可 capability 12 種（CAP_ 接頭辞あり/なし両対応、大文字比較）
ALLOWED_BASELINE_CAPABILITIES = %w[
  AUDIT_WRITE CAP_AUDIT_WRITE
  CHOWN CAP_CHOWN
  FOWNER CAP_FOWNER
  FSETID CAP_FSETID
  KILL CAP_KILL
  MKNOD CAP_MKNOD
  NET_BIND_SERVICE CAP_NET_BIND_SERVICE
  SETFCAP CAP_SETFCAP
  SETGID CAP_SETGID
  SETPCAP CAP_SETPCAP
  SETUID CAP_SETUID
  SYS_CHROOT CAP_SYS_CHROOT
].to_set.freeze

ESO_DEPENDS_ON = "apps/namespaces/external-secrets/Deployment/external-secrets," \
                 "apps/namespaces/external-secrets/Deployment/external-secrets-webhook," \
                 "apps/namespaces/external-secrets/Deployment/external-secrets-cert-controller," \
                 "external-secrets.io/ClusterSecretStore/gcp-secret-store"

VELAUX_SYNC_TIMESTAMP = "2026-01-01T00:00:00Z"


DEV_ONLY_MARKER_KEY = "wax100.io/dev-only"

APP_DEPENDS_ON = "/namespaces/velaux-store/ConfigMap/tg-local-prod-#{APP}," \
                 "/namespaces/velaux-store/ConfigMap/ev-prod-#{APP}," \
                 "apps/namespaces/vela-system/Deployment/kubevela-vela-core"

$dropped = Hash.new { |h, k| h[k] = [] }
$dropped_externalname_services = []
$downgraded_services = []
$synthesized_expose_services = []
$updated_component_expose_ports = []
$stripped_external_revisions = []
$skipped_dev_only_components = []
$forced_secret_mount_only = []
$gateway_secret_refs = Set.new
$gateway_existing_services = [] # [svc_name, [ports]]
$gateway_preferred_ports = Hash.new { |h, k| h[k] = Set.new } # svc_name => Set<Integer>
$dev_has_ingress = false
$dev_ingress_hosts = []
$manual_pvcs = []

require_relative "yaml_codec"
require_relative "secret_scanner"
require_relative "validator"
require_relative "sanitizer"

# ---------------------------------------------------------------------------
# 本体
# ---------------------------------------------------------------------------

# tg-local-prod-<APP> (ConfigMap 名・接頭辞 14 文字) が DNS-1123 ラベル上限 (63 文字) に収まるよう
# APP は 1〜49 文字に制限し、予約名・dev-*・プラットフォーム予約ホスト名も拒否する。
unless APP.match?(/\A[a-z0-9]([-a-z0-9]{0,47}[a-z0-9])?\z/) &&
       !APP.match?(RESERVED_NS_RE) &&
       !APP.start_with?("dev-") &&
       !RESERVED_APP_NAMES.include?(APP)
  abort "APP が昇格先の命名規則に適合しません（1〜49文字・DNSラベル・予約名/dev-*/プラットフォームホスト名不可）: #{redact_inspect(APP)}"
end

if !SOURCE_NAMESPACE.empty? && (!SOURCE_NAMESPACE.match?(DNS_LABEL_RE) || SOURCE_NAMESPACE.match?(RESERVED_NS_RE))
  abort "システム・プラットフォーム・本番または不正な Namespace は昇格の元にできません: #{redact_secret_label(SOURCE_NAMESPACE)}"
end

$stdin.set_encoding(Encoding::UTF_8)
docs = safe_load_yaml_docs($stdin.read)
items = docs.flat_map do |d|
  next [] unless d.is_a?(Hash)

  if d["kind"].to_s.end_with?("List")
    abort "List の items が配列ではありません" unless d["items"].nil? || d["items"].is_a?(Array)
    d["items"] || []
  elsif d["items"].is_a?(Array) && d["kind"].nil?
    d["items"]
  else
    [d]
  end
end.select { |i| i.is_a?(Hash) }

source_of = lambda do |i|
  ns = safe_dig(i, "metadata", "namespace")
  abort "metadata.namespace が文字列ではありません" if !ns.nil? && !ns.is_a?(String)
  ns.to_s
end
unknown = items.map(&source_of).uniq - [SOURCE_NAMESPACE, ""]
if !SOURCE_NAMESPACE.empty? && unknown.any?
  abort "想定していない Namespace のリソースが入力にあります: #{unknown.map { |ns| redact_secret_label(ns) }.join(', ')}"
end

# フィルタ前に dev Namespace 内の Ingress / PVC / Service を事前走査する
# （vela-core が描画した子リソースから公開有無・RWO PVC・existingServiceName ポート情報を得るため）
dev_pvc_rwo = {}
dev_service_ports = {}
items.each do |i|
  kind = non_empty_str(i["kind"])
  name = non_empty_str(safe_dig(i, "metadata", "name"))
  next unless kind && name

  case kind
  when "Ingress"
    $dev_has_ingress = true
    safe_array(safe_dig(i, "spec", "rules")).each do |r|
      host = r.is_a?(Hash) ? non_empty_str(r["host"]) : nil
      $dev_ingress_hosts << host if host
    end
  when "PersistentVolumeClaim"
    modes = safe_array(safe_dig(i, "spec", "accessModes"))
    dev_pvc_rwo[name] = (modes & RWO_ACCESS_MODES).any?
  when "Service"
    if safe_dig(i, "spec", "clusterIP") != "None" && safe_dig(i, "spec", "type") != "ExternalName"
      dev_service_ports[name] = safe_array(safe_dig(i, "spec", "ports"))
    end
  end
end

sts_pvcs = statefulset_pvc_names(items)
items = items.reject do |i|
  i["kind"] == "PersistentVolumeClaim" && sts_pvcs.any? { |re| re.match?(safe_dig(i, "metadata", "name").to_s) }
end

resources = items.filter_map { |i| clean(i) }

duplicates = resources.group_by { |r| [r["kind"], safe_dig(r, "metadata", "name")] }.select { |_, v| v.size > 1 }.keys
unless duplicates.empty?
  abort "同じ Kind・名前のリソースが重複しています（#{duplicates.map { |k, n| "#{k}/#{redact_secret_label(n)}" }.join(', ')}）"
end

rewritten = []
rewrite_hosts(resources, SOURCE_NAMESPACE, rewritten)

if resources.empty?
  safe_app = redact_secret_label(APP)
  if Dir.exist?(OUT)
    warn "昇格対象のリソースがありません (#{safe_app})。本番の定義は変更しません。" \
         "本番から外す場合は components/apps/#{safe_app} を削除する PR を手で出してください。"
  else
    warn "昇格対象のリソースがありません (#{safe_app})。何もしません。"
  end
  exit EXIT_NOTHING_TO_DO
end

# 機密らしい値が 1 つでもあれば、何も書き出さずに止める（公開リポジトリへ push される前に止めるため）。
secret_hits = secret_like_hits(resources)
unless secret_hits.empty?
  lines = secret_hits.map { |target, where, rules| "  - #{target}: #{where}（#{rules.join('、')}）" }
  abort <<~MSG.chomp
    機密らしい値が見つかったため、#{redact_secret_label(APP)} の昇格を中止しました。何も書き出していません。
    このリポジトリは公開されており、昇格 PR はレビューより前に push されるため、ここで止めます。
    見つかった箇所（値は表示しません）:
    #{lines.join("\n")}
    対処: 値を Secret に移し、dev では env の valueFrom.secretKeyRef または storage.secret (mountOnly: true) で参照してください
    （昇格時に ExternalSecret の雛形が作られます）。そのうえで昇格をやり直してください。
    値が機密ではない場合は、変数名や内容を変えてください。
  MSG
end

apps = resources.select { |r| r["kind"] == "Application" }
companions = resources.reject { |r| r["kind"] == "Application" }

enforce_storage_secret_mount_only!(apps)

# 複数 Application 間でコンポーネント名（Deployment / StatefulSet / CronJob / Service / PDB 名）が衝突していないか確認する
all_comp_entries = []
deployment_entries = []
statefulset_entries = []
apps.each do |app|
  app_name = app["metadata"]["name"]
  safe_array(safe_dig(app, "spec", "components")).each do |comp|
    entry = { app: app, app_name: app_name, comp: comp, comp_name: comp["name"] }
    all_comp_entries << entry
    if DEPLOYMENT_COMPONENT_TYPES.include?(comp["type"])
      deployment_entries << entry
    elsif comp["type"] == "statefulset"
      statefulset_entries << entry
    end
  end
end

dup_comps = all_comp_entries.group_by { |e| e[:comp_name] }.select { |_, v| v.size > 1 }.keys
unless dup_comps.empty?
  abort "複数の Application で同じコンポーネント名が重複しています: #{dup_comps.map { |n| redact_secret_label(n) }.join(', ')}"
end

companion_rwo_pvcs = companions.select do |r|
  r["kind"] == "PersistentVolumeClaim" && (safe_array(safe_dig(r, "spec", "accessModes")) & RWO_ACCESS_MODES).any?
end.map { |r| r["metadata"]["name"] }.to_set

rwo_entries = deployment_entries.select { |e| component_has_rwo_pvc?(e[:comp], dev_pvc_rwo, companion_rwo_pvcs) }
labeled_entries = SINGLE_REPLICA ? (deployment_entries - rwo_entries) : []
single_entries = rwo_entries + labeled_entries
single_names = single_entries.map { |e| e[:comp_name] }
multi_entries = deployment_entries - single_entries
multi_names = multi_entries.map { |e| e[:comp_name] }

dropped_single_hpas = []
single_entries.each do |e|
  comp = e[:comp]
  comp["properties"].delete("replicas") if comp["properties"].is_a?(Hash)
  upsert_trait!(comp, "scaler", { "replicas" => 1 })
  upsert_trait!(comp, "k8s-update-strategy", { "targetKind" => "Deployment", "strategy" => { "type" => "Recreate" } })
  removed = remove_traits!(comp, %w[hpa cpuscaler])
  removed.each { |t| dropped_single_hpas << "#{e[:comp_name]} (#{t['type']} trait)" }
end

replaced_dev_hpa_traits = []
multi_entries.each do |e|
  comp = e[:comp]
  removed = remove_traits!(comp, %w[hpa cpuscaler])
  removed.each { |t| replaced_dev_hpa_traits << "#{e[:comp_name]} (#{t['type']} trait)" }
  ensure_hostname_spread_trait!(comp, e[:app_name], e[:comp_name])
end

base = File.join(OUT, "base")
prod = File.join(OUT, "overlays", "production")
overlay = File.join(prod, "kustomization.yaml")
hpa_path = File.join(prod, "hpa.yaml")
pdb_path = File.join(prod, "pdb.yaml")
ingress_path = File.join(prod, "ingress.yaml")
es_path = File.join(prod, "external-secret.yaml")

# 既存または初回生成される overlays/production/hpa.yaml の対象 Deployment を確定し、
# 該当コンポーネントの scaler trait 除去 + Application の hpa-replicas-apply-once policy を適用する。
HPA_MIN = 2
HPA_MAX = 5
HPA_CPU = 70

will_create_hpa = !File.exist?(overlay) && multi_names.any? && !File.exist?(hpa_path)
file_hpa_targets =
  if File.exist?(hpa_path)
    safe_load_yaml_docs(File.read(hpa_path, encoding: "UTF-8")).filter_map do |doc|
      next nil unless doc.is_a?(Hash) && (safe_dig(doc, "spec", "scaleTargetRef", "kind") || "Deployment") == "Deployment"

      non_empty_str(safe_dig(doc, "spec", "scaleTargetRef", "name"))
    end
  elsif will_create_hpa
    multi_names.dup
  else
    []
  end

scaled = file_hpa_targets.uniq & multi_names
scaled_set = scaled.to_set

multi_entries.each do |e|
  next unless scaled_set.include?(e[:comp_name])

  e[:comp]["properties"].delete("replicas") if e[:comp]["properties"].is_a?(Hash)
  remove_traits!(e[:comp], %w[scaler])
end

apps.each do |app|
  scaled_in_app = multi_entries.select { |e| e[:app].equal?(app) && scaled_set.include?(e[:comp_name]) }
                               .map { |e| e[:comp_name] }
  upsert_hpa_apply_once_policy!(app, scaled_in_app) unless scaled_in_app.empty?
end

# ---------------------------------------------------------------------------
# ファイル出力（すべての検査・変換が完了してから書き出す）
# ---------------------------------------------------------------------------

FileUtils.mkdir_p(base)
FileUtils.mkdir_p(prod)

app_file = File.join(base, "application.yaml")
res_file = File.join(base, "resources.yaml")
base_resources = []

if apps.any?
  File.write(app_file, apps.map { |a| yaml_doc(deep_copy(a)) }.join("---\n"))
  base_resources << "application.yaml"
else
  FileUtils.rm_f(app_file)
end

if companions.any?
  File.write(res_file, companions.map { |r| yaml_doc(deep_copy(r)) }.join("---\n"))
  base_resources << "resources.yaml"
else
  FileUtils.rm_f(res_file)
end

base_kust_header = <<~YAML
  apiVersion: kustomize.config.k8s.io/v1beta1
  kind: Kustomization

  # NOTE: このディレクトリは KubeVela / VelaUX の dev 環境から昇格されたものです。
  #       base/application.yaml（および補助 base/resources.yaml）は再昇格のたびに上書きされます。
  #       環境固有の調整は overlays/production/ 側で行ってください。
YAML
File.write(File.join(base, "kustomization.yaml"), base_kust_header + yaml_doc({ "resources" => base_resources }))

# Pod Security Admission (enforce: baseline, warn/audit: restricted)
File.write(File.join(prod, "namespace.yaml"),
           yaml_doc({
                      "apiVersion" => "v1",
                      "kind" => "Namespace",
                      "metadata" => {
                        "name" => "prod-#{APP}",
                        "labels" => {
                          "wax100.io/tier" => "app",
                          "wax100.io/environment" => "production",
                          "pod-security.kubernetes.io/enforce" => "baseline",
                          "pod-security.kubernetes.io/warn" => "restricted",
                          "pod-security.kubernetes.io/audit" => "restricted"
                        }
                      }
                    }))

# VelaUX Production (GitOps Read-Only) 同期用 ConfigMap（毎回冪等に書き出す）
File.write(File.join(prod, "velaux-sync.yaml"), velaux_sync_yaml)

notes = []
overlay_extra = []

notes << "- VelaUX の **Production (GitOps Read-Only)** プロジェクトへ自動登録されます" \
         "（`overlays/production/velaux-sync.yaml`: `tg-local-prod-#{APP}` / `ev-prod-#{APP}`）。"

unless rewritten.empty?
  notes << ("- **接続先のホスト名を書き換えました**（dev Namespace 宛ての FQDN を同一 Namespace 内の短縮名へ統一）: " +
            rewritten.uniq.map { |from, to| "`#{from}` → `#{to}`" }.join(", "))
end

unless $synthesized_expose_services.empty?
  notes << "- **dev の Ingress 系 trait (`gateway` / `ingress-1-20`) を除去し、代わりに ClusterIP の `expose` trait で公開ポートを補完しました**" \
           "（#{$synthesized_expose_services.uniq.map { |s| "`#{s}`" }.join(', ')}）。本番 Ingress の転送先 Service を維持するためです。"
end
unless $updated_component_expose_ports.empty?
  notes << "- **dev の Ingress 系 trait (`gateway` / `ingress-1-20`) を除去し、コンポーネントの `ports[].expose: true` に公開ポートを補完しました**" \
           "（#{$updated_component_expose_ports.uniq.map { |s| "`#{s}`" }.join(', ')}）。既存の Component Service と衝突させずに本番 Ingress の転送先を維持するためです。"
end

unless $stripped_external_revisions.empty?
  notes << "- dev の `externalRevision` 指定を外しました（#{$stripped_external_revisions.uniq.map { |s| "`#{s}`" }.join(', ')}）。"
end

unless $forced_secret_mount_only.empty?
  notes << "- **`storage.secret` に `mountOnly: true` を設定しました**（#{$forced_secret_mount_only.uniq.map { |s| "`#{s}`" }.join(', ')}）。" \
           "本番 Secret の作成は ExternalSecret に一元化します。"
end

# --- 公開用 Ingress（初回のみ生成） ---
web_candidates = collect_web_candidates(apps, dev_service_ports)
web = pick_web_service(web_candidates)
should_generate_ingress = $dev_has_ingress || PUBLIC_INGRESS

if web
  _score, svc_name, svc_port = web
  if !File.exist?(ingress_path) && should_generate_ingress
    ingress = {
      "apiVersion" => "networking.k8s.io/v1",
      "kind" => "Ingress",
      "metadata" => { "name" => APP },
      "spec" => {
        "ingressClassName" => "nginx",
        "rules" => [{
          "host" => "#{APP}.#{APPS_DOMAIN}",
          "http" => { "paths" => [{
            "path" => "/", "pathType" => "Prefix",
            "backend" => { "service" => { "name" => svc_name, "port" => { "number" => svc_port } } }
          }] }
        }]
      }
    }
    File.write(ingress_path, <<~HEAD + yaml_doc(ingress))
      # cloudflared は *.#{APPS_DOMAIN} をまとめて ingress-nginx に流している。
      # このリソースがあるだけで https://#{APP}.#{APPS_DOMAIN} が生える。
      # Cloudflare 側の設定も DNS レコードの追加も不要。
    HEAD
  end
  if File.exist?(ingress_path)
    notes << "- 公開 URL: `https://#{APP}.#{APPS_DOMAIN}`（`#{svc_name}:#{svc_port}` へ転送）"
  else
    src_ns_hint = SOURCE_NAMESPACE.empty? ? "<dev の Namespace>" : SOURCE_NAMESPACE
    notes << "- dev に Ingress / gateway trait が無く `wax100.io/public=true` ラベルも付いていないため、本番 Ingress は自動生成していません。" \
             "外部公開する場合は `kubectl label ns #{src_ns_hint} wax100.io/public=true` を付けて再昇格するか、" \
             "`overlays/production/ingress.yaml` を手で追加してください。"
  end
elsif !File.exist?(ingress_path)
  if should_generate_ingress
    notes << "- Ingress の転送先になる TCP Service が見つからなかったため、Ingress は生成していません。公開が必要なら手で追加してください。"
  else
    notes << "- dev に Ingress / gateway trait が無く `wax100.io/public=true` ラベルも付いていないため、本番 Ingress は自動生成していません。公開が必要なら手で追加してください。"
  end
end
overlay_extra << "ingress.yaml" if File.exist?(ingress_path)

unless $dev_ingress_hosts.empty?
  notes << "- dev の Ingress / gateway ホスト（#{$dev_ingress_hosts.uniq.map { |h| "`#{redact_secret_label(h)}`" }.join(', ')}）は持ち込んでいません。" \
           "本番は `overlays/production/ingress.yaml` のホストで公開されます。"
end

# --- ExternalSecret の雛形（初回のみ生成） ---
secret_refs, optional_only_secrets = collect_secret_refs(apps, companions)

if secret_refs.any?
  secret_notes = []
  taken = Set.new
  blocks = secret_refs.keys.sort.map { |name| external_secret_for(name, secret_refs[name], taken, secret_notes) }

  unless File.exist?(es_path)
    header = <<~YAML
      # 昇格時に自動生成された雛形です（Secret の値は読んでいません。
      # Application / ServiceAccount が参照している Secret 名とキーだけから組み立てています）。
      #
      # **値は Secret Manager に登録してください。** 下の remoteRef.key が
      # そのままシークレット ID です。dev と本番で別の値を入れられます。
      #
      # 初回のみ生成され、再昇格でも上書きされません。
    YAML
    File.write(es_path, header + blocks.join("---\n"))
    notes << "- **Secret Manager に登録が必要**:"
    notes.concat(secret_notes)
    notes << "  登録するまで本番の Pod は起動しません。"
  else
    notes << "- `overlays/production/external-secret.yaml` は既にあるため上書きしていません。" \
             "dev で参照する Secret が増えていないか確認してください（dev の参照: #{secret_refs.keys.sort.map { |n| "`#{n}`" }.join(', ')}）。"
  end
end
unless optional_only_secrets.empty?
  notes << "- 任意の Secret 参照（`optional: true` のみ）は ExternalSecret の生成から除外しました（" \
           "#{optional_only_secrets.map { |n| "`#{n}`" }.join(', ')}）。本番でも使う場合は `overlays/production/external-secret.yaml` に追加してください。"
end
overlay_extra << "external-secret.yaml" if File.exist?(es_path)

# --- HPA・PDB（初回のみ生成） ---
unless rwo_entries.empty?
  notes << "- **1 台で動かします**（#{rwo_entries.map { |e| "`#{e[:comp_name]}`" }.join(', ')}）。ReadWriteOnce の PVC を付けているため、" \
           "HPA を付けず、`scaler (replicas: 1)`・更新方法 `Recreate` にしました（更新時は数十秒止まります）。"
end
unless labeled_entries.empty?
  notes << "- **1 台で動かします**（#{labeled_entries.map { |e| "`#{e[:comp_name]}`" }.join(', ')}）。dev の Namespace に " \
           "`wax100.io/single-replica=true` が付いているため、HPA を付けず、`scaler (replicas: 1)`・更新方法 `Recreate` にしました" \
           "（更新時と Spot の回収時は数十秒〜数分止まります）。"
end
unless dropped_single_hpas.empty?
  notes << "- **1 台固定のコンポーネントに付いていた dev の HPA trait を除外しました**（#{dropped_single_hpas.map { |s| "`#{s}`" }.join(', ')}）。"
end
unless replaced_dev_hpa_traits.empty?
  notes << "- **dev の `hpa` / `cpuscaler` trait を外し、本番は `overlays/production/hpa.yaml` に統一しました**" \
           "（#{replaced_dev_hpa_traits.map { |s| "`#{s}`" }.join(', ')}）。"
end

if will_create_hpa
  hpas = multi_names.map do |name|
    yaml_doc({
      "apiVersion" => "autoscaling/v2",
      "kind" => "HorizontalPodAutoscaler",
      "metadata" => { "name" => name },
      "spec" => {
        "scaleTargetRef" => { "apiVersion" => "apps/v1", "kind" => "Deployment", "name" => name },
        "minReplicas" => HPA_MIN,
        "maxReplicas" => HPA_MAX,
        "metrics" => [{
          "type" => "Resource",
          "resource" => { "name" => "cpu", "target" => { "type" => "Utilization", "averageUtilization" => HPA_CPU } }
        }]
      }
    })
  end
  File.write(hpa_path, <<~HEAD + hpas.join("---\n"))
    # 昇格時に自動生成（初回のみ）。本番は CPU 使用率で台数を変える。
    # 最小・最大・目標値は自由に変えてよい。Application 側には hpa-replicas-apply-once
    # ポリシーが付与されているため、vela-core の定期 StateKeep が台数を巻き戻さない。
  HEAD
end
overlay_extra << "hpa.yaml" if File.exist?(hpa_path)

multi_sts_entries = statefulset_entries.select { |e| component_scaler_replicas(e[:comp]) >= 2 }
pdb_entries = multi_entries + multi_sts_entries

if !File.exist?(overlay) && pdb_entries.any? && !File.exist?(pdb_path)
  pdbs = pdb_entries.map do |e|
    yaml_doc({
      "apiVersion" => "policy/v1",
      "kind" => "PodDisruptionBudget",
      "metadata" => { "name" => e[:comp_name] },
      "spec" => {
        "minAvailable" => 1,
        "selector" => {
          "matchLabels" => {
            "app.oam.dev/name" => e[:app_name],
            "app.oam.dev/component" => e[:comp_name]
          }
        }
      }
    })
  end
  File.write(pdb_path, <<~HEAD + pdbs.join("---\n"))
    # 昇格時に自動生成（初回のみ）。Spot ノードの入れ替えやメンテナンスでも最低 1 台を残す。
    # replicas: 1 に戻すときは、ドレインが詰まらないようこの定義も外すこと。
  HEAD
end
overlay_extra << "pdb.yaml" if File.exist?(pdb_path)

conflicting_hpa = file_hpa_targets.uniq & single_names
unless conflicting_hpa.empty?
  notes << "- **HPA が 1 台でしか動かせない Deployment を指しています**（#{conflicting_hpa.map { |n| "`#{n}`" }.join(', ')}）。" \
           "`overlays/production/hpa.yaml` から外してください。"
end
missing_hpa = multi_names - scaled
if File.exist?(overlay) && missing_hpa.any?
  notes << "- HPA が無い Deployment コンポーネントがあります（#{missing_hpa.map { |n| "`#{n}`" }.join(', ')}）。" \
           "負荷で台数を変えるなら `overlays/production/hpa.yaml` に追加してください。"
end

file_pdb_names =
  if File.exist?(pdb_path)
    safe_load_yaml_docs(File.read(pdb_path, encoding: "UTF-8")).filter_map do |doc|
      non_empty_str(safe_dig(doc, "metadata", "name")) if doc.is_a?(Hash) && doc["kind"] == "PodDisruptionBudget"
    end
  else
    []
  end
pdb_eligible_names = pdb_entries.map { |e| e[:comp_name] }
active_pdbs = file_pdb_names.uniq & pdb_eligible_names
conflicting_pdb = file_pdb_names.uniq & single_names
unless conflicting_pdb.empty?
  notes << "- **PodDisruptionBudget が 1 台でしか動かせない Deployment に残っています**（#{conflicting_pdb.map { |n| "`#{n}`" }.join(', ')}）。" \
           "ノードのドレインが止まるため、`overlays/production/pdb.yaml` から外してください。"
end
missing_pdb = pdb_eligible_names - active_pdbs
if File.exist?(overlay) && missing_pdb.any?
  notes << "- PodDisruptionBudget が無い複数台コンポーネントがあります（#{missing_pdb.map { |n| "`#{n}`" }.join(', ')}）。" \
           "ノード入れ替え時の瞬断を防ぐため `overlays/production/pdb.yaml` への追加を検討してください。"
end

if scaled.any?
  notes << "- **本番は HPA（`overlays/production/hpa.yaml`）で台数が変わります**（#{scaled.map { |n| "`#{n}`" }.join(', ')}。" \
           "初回生成の既定は最小 #{HPA_MIN} / 最大 #{HPA_MAX} / 目標 CPU #{HPA_CPU}%）。Application に `hpa-replicas-apply-once` を付与済みです。"
end
if active_pdbs.any?
  notes << "- **PodDisruptionBudget で最低 1 台を維持します**（#{active_pdbs.map { |n| "`#{n}`" }.join(', ')}: `minAvailable: 1`）。" \
           "調整は `overlays/production/pdb.yaml` で。"
end

unscaled_targets = multi_entries.select { |e| scaled_set.include?(e[:comp_name]) && component_missing_cpu_request?(e[:comp]) }
                                .map { |e| "#{e[:app_name]}/#{e[:comp_name]}" }
unless unscaled_targets.empty?
  notes << "- **CPU の requests が無いコンポーネントがあります**（#{unscaled_targets.join(', ')}）。" \
           "このままでは HPA が CPU 使用率を計算できず、台数が変わりません。dev の Application または overlay で CPU を指定してください。"
end

# --- 持ち込まなかったもの / 変えたもの ---
unless $skipped_dev_only_components.empty?
  notes << "- **Dev 専用コンポーネントを本番昇格から除外しました**（#{$skipped_dev_only_components.uniq.map { |n| "`#{n}`" }.join(', ')}）。" \
           "`annotations` / `labels` トレイトに `#{DEV_ONLY_MARKER_KEY}: \"true\"` が付いています（依存元の `dependsOn` やポリシー参照からも自動除去済み）。" \
           "本番で外部 DB（Cloud SQL Auth Proxy 等）に差し替える場合は `overlays/production/` に配置してください。"
end

unless $dropped_externalname_services.empty?
  notes << "- **ExternalName 型の expose trait を除外しました**（#{$dropped_externalname_services.uniq.map { |n| "`#{n}`" }.join(', ')}）。" \
           "本番ではクラスタ外・他 Namespace への暗黙の転送（ExternalName）を禁止しています。"
end

unless $downgraded_services.empty?
  notes << "- **Service 公開種別を ClusterIP に変えました**（" \
           "#{$downgraded_services.uniq.map { |n, t| "`#{n}`: #{t}" }.join(', ')}）。" \
           "本番の入口は Cloudflare Tunnel → ingress-nginx だけです。LoadBalancer は外部 LB を作ります。"
end

other_dropped = $dropped.reject { |k, _| k == "Ingress" }
unless other_dropped.empty?
  dropped_line = "- 昇格の対象外として除外（KubeVela Application 管理外のリソース）: " +
                 other_dropped.map { |k, names| "#{k.empty? ? '(kind 無し)' : redact_secret_label(k)} (#{names.select { |n| non_empty_str(n) }.map { |n| redact_secret_label(n) }.join(', ')})" }.join(" / ")
  if $dropped.key?("NetworkPolicy")
    dropped_line += "。NetworkPolicy は持ち込んでいません。本番で許可が必要な通信は、レビューのうえで overlays/production に NetworkPolicy を手で追加してください"
  end
  notes << dropped_line
end

# --- ConfigMap の警告 ---
cms = companions.select { |r| r["kind"] == "ConfigMap" }
storage_cms = apps.flat_map do |app|
  safe_array(safe_dig(app, "spec", "components")).flat_map do |comp|
    safe_array(comp["traits"]).select { |t| t.is_a?(Hash) && t["type"] == "storage" }.flat_map do |t|
      safe_array(safe_dig(t, "properties", "configMap")).filter_map do |cm|
        "#{comp['name']}/#{non_empty_str(cm['name']) || '(configMap)'}" if cm.is_a?(Hash) && cm["data"].is_a?(Hash) && !cm["data"].empty?
      end
    end
  end
end
all_cm_names = cms.map { |c| c["metadata"]["name"] } + storage_cms
if all_cm_names.any?
  notes << "- **ConfigMap が中身ごとコミットされます**（#{all_cm_names.join(', ')}）。" \
           "機密が混ざっていないかレビューで確認してください。混ざっている場合は Secret に移し、" \
           "`overlays/production/external-secret.yaml` 経由で渡してください。"
end

# --- env の平文の警告 ---
env_plain = apps.flat_map do |app|
  app_name = app["metadata"]["name"]
  safe_array(safe_dig(app, "spec", "components")).filter_map do |comp|
    names = []
    safe_array(safe_dig(comp, "properties", "env")).each do |e|
      names << e["name"] if e.is_a?(Hash) && e["name"].is_a?(String) && non_empty_str(e["value"])
    end
    safe_array(comp["traits"]).each do |t|
      next unless t.is_a?(Hash) && t["properties"].is_a?(Hash)

      tp = t["properties"]
      case t["type"]
      when "env"
        tp["env"].each { |k, v| names << k.to_s if non_empty_str(v) } if tp["env"].is_a?(Hash)
        safe_array(tp["containers"]).each do |c|
          c["env"].each { |k, v| names << k.to_s if non_empty_str(v) } if c.is_a?(Hash) && c["env"].is_a?(Hash)
        end
      when "init-container", "sidecar"
        safe_array(tp["env"]).each do |e|
          names << e["name"] if e.is_a?(Hash) && e["name"].is_a?(String) && non_empty_str(e["value"])
        end
      end
    end
    names.uniq!
    next nil if names.empty?

    "`Application/#{app_name}/#{comp['name']}`（#{names.map { |n| "`#{n}`" }.join(', ')}）"
  end
end
if env_plain.any?
  notes << "- **env の値が平文のままコミットされます**（変数名のみ記載: #{env_plain.join('、')}）。" \
           "値はそのまま Git に入ります。機密が混ざっていないかレビューで確認してください。" \
           "混ざっている場合は Secret に移し、`overlays/production/external-secret.yaml` 経由で渡してください。"
end

# --- PVC / ストレージの警告 ---
pvcs = companions.select { |r| r["kind"] == "PersistentVolumeClaim" }.map { |p| p["metadata"]["name"] }
trait_pvcs = apps.flat_map do |app|
  safe_array(safe_dig(app, "spec", "components")).flat_map do |comp|
    safe_array(comp["traits"]).flat_map do |t|
      next [] unless t.is_a?(Hash) && t["properties"].is_a?(Hash)

      if t["type"] == "storage"
        safe_array(t["properties"]["pvc"]).filter_map { |p| "#{comp['name']}/#{p['name']}" if p.is_a?(Hash) && non_empty_str(p["name"]) }
      elsif t["type"] == "pvc"
        cn = non_empty_str(t["properties"]["claimName"])
        cn ? ["#{comp['name']}/#{cn}"] : []
      else
        []
      end
    end
  end
end
unless $manual_pvcs.empty?
  notes << "- **PVC の StorageClass を既定に変えました**（#{$manual_pvcs.uniq.map { |n| "`#{n}`" }.join(', ')}）。" \
           "本番ではクラスタ既定の Persistent Disk が割り当てられます。"
end
storage_items = (pvcs + trait_pvcs).uniq
if storage_items.any?
  notes << "- **永続ボリューム（PVC）があります**（#{storage_items.join(', ')}）。" \
           "定義だけが昇格され、中身は空で作られます。データ移行が要る場合は別途。" \
           "容量や StorageClass を本番だけ変えるときは `overlays/production` でパッチを当ててください" \
           "（作成後の PVC は容量の拡張しかできません）。"
end

# --- overlay の kustomization（初回のみ生成） ---
# NOTE: top-level の `namespace: prod-<app>` は書かない。書くと velaux-sync.yaml
#       (`namespace: velaux-store`) の namespace まで prod-<app> に上書きされるため、
#       `unsetOnly: true` の組み込み NamespaceTransformer を使用する。
unless File.exist?(overlay)
  overlay_res = ["namespace.yaml", "../../base", "velaux-sync.yaml", *overlay_extra]
  res_yaml = overlay_res.map { |r| "  - #{r}" }.join("\n")
  File.write(overlay, <<~YAML)
    apiVersion: kustomize.config.k8s.io/v1beta1
    kind: Kustomization

    resources:
    #{res_yaml}

    # NOTE: top-level の namespace: は設定しない。設定すると velaux-sync.yaml
    #       (namespace: velaux-store) まで prod-#{APP} に書き換わってしまうため、
    #       unsetOnly: true の NamespaceTransformer で namespace 未設定リソースのみ prod-#{APP} に設定する。
    #       本番固有の差分（リソース、HPA、PVC 容量など）はこのファイルに追記する（再昇格で上書きしない）。
    transformers:
      - |-
        apiVersion: builtin
        kind: NamespaceTransformer
        metadata:
          name: set-prod-namespace
          namespace: prod-#{APP}
        unsetOnly: true
        setRoleBindingSubjects: none
  YAML
end

File.write(NOTES, "#{notes.join("\n")}\n") if NOTES && !notes.empty?

puts "generated #{OUT} (#{apps.size} applications, #{companions.size} companion resources, #{secret_refs.size} secret refs)"

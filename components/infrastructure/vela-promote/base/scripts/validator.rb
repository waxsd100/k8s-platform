# frozen_string_literal: true

# KubeVela Application / 補助リソースの所有関係・Kyverno 判定・構造およびセキュリティ検証。
require "set"
require_relative "secret_scanner"

# ---------------------------------------------------------------------------
# 所有関係・Kyverno 判定・構造検証
# ---------------------------------------------------------------------------

def kyverno_managed?(meta)
  return false unless meta.is_a?(Hash)

  labels = meta["labels"]
  if labels.is_a?(Hash)
    return true if labels["app.kubernetes.io/managed-by"] == "kyverno"
    return true if labels.key?("generate.kyverno.io/policy-name")
    return true if labels.keys.any? { |k| k.to_s.start_with?("generate.kyverno.io/") }
  end

  annos = meta["annotations"]
  annos.is_a?(Hash) && annos.keys.any? { |k| k.to_s.start_with?("generate.kyverno.io/") }
end

# KubeVela v1.11.2 は ownerReferences ではなく OAM ラベルとクラスタスコープの ResourceTracker で
# 生成リソースを管理する。非 Application リソースが OAM ラベルを持つ場合、Application から再生成
# されるため base/resources.yaml に重複出力してはならない（MustBeControlledByApp 衝突防止）。
def vela_managed?(meta)
  return false unless meta.is_a?(Hash)

  labels = meta["labels"]
  if labels.is_a?(Hash)
    return true if non_empty_str(labels["app.oam.dev/name"]) && non_empty_str(labels["app.oam.dev/namespace"])
    return true if labels.key?("app.oam.dev/appRevision")
    return true if labels.key?("app.oam.dev/resourceType")
  end

  annos = meta["annotations"]
  annos.is_a?(Hash) && annos.key?("app.oam.dev/last-applied-configuration")
end

def check_configmap_shape!(name, data, binary_data)
  safe_name = redact_secret_label(name)
  unless data.nil?
    abort "ConfigMap/#{safe_name} の data がマッピングではありません" unless data.is_a?(Hash)
    abort "ConfigMap/#{safe_name} の data に文字列ではない値があります" unless data.values.all? { |v| v.is_a?(String) }
  end
  return if binary_data.nil?

  abort "ConfigMap/#{safe_name} の binaryData がマッピングではありません" unless binary_data.is_a?(Hash)
  abort "ConfigMap/#{safe_name} の binaryData に文字列ではない値があります" unless binary_data.values.all? { |v| v.is_a?(String) }
end

def check_env_array_shape!(label, env)
  return if env.nil?

  abort "#{label} の env が配列ではありません" unless env.is_a?(Array)
  env.each do |e|
    abort "#{label} の env にマッピングではない要素があります" unless e.is_a?(Hash)
    abort "#{label} の env の name が文字列ではありません" unless e["name"].is_a?(String)
    abort "#{label} の env の value が文字列ではありません" unless e["value"].nil? || e["value"].is_a?(String)
  end
end

def check_argv_shape!(label, field, val)
  return if val.nil?

  abort "#{label} の #{field} が配列ではありません" unless val.is_a?(Array)
  abort "#{label} の #{field} に文字列ではない要素があります" unless val.all? { |v| v.is_a?(String) }
end

def check_probe_shape!(label, probe)
  return if probe.nil?

  abort "#{label} がマッピングではありません" unless probe.is_a?(Hash)
  reject_case_variant_keys!(probe, %w[exec httpGet containerName], label)
  unless probe["containerName"].nil? || probe["containerName"].is_a?(String)
    abort "#{label} の containerName が文字列ではありません"
  end
  unless probe["exec"].nil?
    abort "#{label} の exec がマッピングではありません" unless probe["exec"].is_a?(Hash)
    reject_case_variant_keys!(probe["exec"], %w[command], "#{label}.exec")
    check_argv_shape!("#{label}.exec", "command", probe["exec"]["command"])
  end
  return if probe["httpGet"].nil?

  abort "#{label} の httpGet がマッピングではありません" unless probe["httpGet"].is_a?(Hash)
  reject_case_variant_keys!(probe["httpGet"], %w[httpHeaders path port host scheme], "#{label}.httpGet")
  headers = probe["httpGet"]["httpHeaders"]
  return if headers.nil?

  abort "#{label} の httpGet.httpHeaders が配列ではありません" unless headers.is_a?(Array)
  headers.each do |h|
    abort "#{label} の httpGet.httpHeaders 要素がマッピングではありません" unless h.is_a?(Hash)
    reject_case_variant_keys!(h, %w[name value], "#{label}.httpGet.httpHeaders")
    abort "#{label} の httpGet.httpHeaders[].name が文字列ではありません" unless h["name"].is_a?(String)
    abort "#{label} の httpGet.httpHeaders[].value が文字列ではありません" unless h["value"].nil? || h["value"].is_a?(String)
  end
end

DISALLOWED_COMP_INPUT_PREFIXES = [
  ".", '"', "'", "[", "traits", "value", "namespace", "cluster", "type", "externalrevision", "privileges"
].freeze
# M2 vela-application-guard (VAP:601) の `pk.matches('^[a-z0-9_\\[\\].-]+$')` と 1:1 完全一致（\A...\z 必須）
SAFE_COMP_INPUT_PK_RE = /\A[a-z0-9_\[\].-]+\z/

INPUT_FORBIDDEN_WORKFLOW_STEP_TYPES = %w[
  deploy apply-component apply-application clean-jobs step-group
].freeze

# M2 ValidatingAdmissionPolicy (vela-application-guard:645,678,723,734,759,769,833,852,868,918,937,953)
# と 1:1 完全一致する 12 箇所（8 スキーマ）の厳格正規キー許可リスト
SERVICE_ACCOUNT_ALLOWED_KEYS = %w[name create privileges].freeze
TOPOLOGY_ALLOWED_KEYS = %w[clusters clusterLabelSelector allowEmpty clusterSelector namespace].freeze
OVERRIDE_PROPERTIES_ALLOWED_KEYS = %w[components selector].freeze
OVERRIDE_COMPONENT_ALLOWED_KEYS = %w[name type properties traits externalRevision inputs].freeze
OVERRIDE_TRAIT_ALLOWED_KEYS = %w[type properties disable].freeze
APPLY_COMPONENT_ALLOWED_KEYS = %w[component cluster namespace].freeze
CLEAN_JOBS_ALLOWED_KEYS = %w[labelselector namespace].freeze
DEPLOY_STEP_ALLOWED_KEYS = %w[auto policies parallelism ignoreTerraformComponent inlinePolicies].freeze

def enforce_allowed_keys!(hash, allowed_keys, context_label)
  return unless hash.is_a?(Hash)

  hash.each_key do |k|
    unless k.is_a?(String) && allowed_keys.include?(k)
      abort "#{context_label} に許可されていないキー (#{redact_inspect(k)}; 許可キー: #{allowed_keys.join(', ')}) は指定できません"
    end
  end
end

# Go encoding/json.Unmarshal (strings.EqualFold: ASCII + Unicode U+017F ſ / U+212A K 等) による
# 大文字小文字・Unicode ケースフォールディング回避キーを拒否する（Ruby 3.1/3.4 共通の :fold を使用）。
def reject_case_variant_keys!(hash, canonical_keys, context_label)
  return unless hash.is_a?(Hash)

  lower_map = canonical_keys.each_with_object({}) { |ck, m| m[ck.downcase(:fold)] = ck }
  hash.each_key do |k|
    ks = k.is_a?(String) ? k : (k.is_a?(Symbol) ? k.to_s : nil)
    next unless ks

    folded = (ks.encoding == Encoding::UTF_8 && ks.valid_encoding? ? ks : normalize_utf8(ks)).downcase(:fold)
    canonical = lower_map[folded]
    if canonical && k != canonical
      abort "#{context_label} に大文字小文字回避キー (#{redact_inspect(k)}; 正規キー: #{canonical.inspect}) は指定できません"
    end
  end
end

def check_component_inputs!(app_name, comp_label, inputs, allow_safe_inputs:)
  return if inputs.nil?

  abort "Application/#{app_name} #{comp_label} の inputs が配列ではありません" unless inputs.is_a?(Array)
  unless allow_safe_inputs
    abort "Application/#{app_name} #{comp_label} で inputs は使用できません" unless inputs.empty?
    return
  end

  inputs.each do |inp|
    abort "Application/#{app_name} #{comp_label} の inputs 要素がマッピングではありません" unless inp.is_a?(Hash)
    reject_case_variant_keys!(inp, %w[parameterKey from], "Application/#{app_name} #{comp_label} の inputs")
    raw_pk = inp["parameterKey"]
    abort "Application/#{app_name} #{comp_label} の inputs[].parameterKey が文字列ではありません" unless raw_pk.is_a?(String)

    # IMPORTANT: VAP:599 の .trim().lowerAscii() と 1:1 一致させるため .tr("A-Z", "a-z") を維持する
    # （.downcase(:fold) を使うと \u212A が k に畳まれて SAFE_COMP_INPUT_PK_RE をすり抜けるため不可）
    pk = raw_pk.gsub(/\A[[:space:]]+|(?<![[:space:]])[[:space:]]+\z/, "").tr("A-Z", "a-z")
    if pk.empty? ||
       !pk.match?(SAFE_COMP_INPUT_PK_RE) ||
       DISALLOWED_COMP_INPUT_PREFIXES.any? { |pre| pk.start_with?(pre) } ||
       pk.include?("traits") ||
       pk.include?("privileges")
      abort "Application/#{app_name} #{comp_label} の inputs[].parameterKey に許可されないパスが指定されています: #{redact_inspect(raw_pk)}"
    end
  end
end

def check_trait_security_and_shape!(app_name, comp_label, trait, allow_ingress:, is_override: false)
  abort "Application/#{app_name} #{comp_label} の trait がマッピングではありません" unless trait.is_a?(Hash)
  if is_override
    enforce_allowed_keys!(trait, OVERRIDE_TRAIT_ALLOWED_KEYS, "Application/#{app_name} #{comp_label} の trait")
  else
    reject_case_variant_keys!(trait, %w[type properties], "Application/#{app_name} #{comp_label} の trait")
  end
  ttype = non_empty_str(trait["type"])
  abort "Application/#{app_name} #{comp_label} に type の無い trait があります" unless ttype

  allowed = allow_ingress ? (ALLOWED_TRAIT_TYPES + INGRESS_TRAIT_TYPES) : ALLOWED_TRAIT_TYPES
  unless allowed.include?(ttype)
    abort "Application/#{app_name} #{comp_label} に許可されていない trait type が含まれています: #{redact_secret_label(ttype)}"
  end

  tprops = trait["properties"]
  abort "Application/#{app_name} #{comp_label} の trait #{ttype} の properties がマッピングではありません" if !tprops.nil? && !tprops.is_a?(Hash)
  return unless tprops.is_a?(Hash)

  case ttype
  when "service-account"
    enforce_allowed_keys!(tprops, SERVICE_ACCOUNT_ALLOWED_KEYS, "Application/#{app_name} #{comp_label} の service-account trait")
    privs = tprops["privileges"]
    if !privs.nil? && (!privs.is_a?(Array) || !privs.empty?)
      abort "Application/#{app_name} #{comp_label} の service-account trait に privileges は指定できません（RBAC 自動生成禁止）"
    end
  when "storage"
    reject_case_variant_keys!(tprops, %w[hostPath pvc secret configMap emptyDir], "Application/#{app_name} #{comp_label} の storage trait")
    hp = tprops["hostPath"]
    if !hp.nil? && (!hp.is_a?(Array) || !hp.empty?)
      abort "Application/#{app_name} #{comp_label} の storage trait に hostPath は指定できません"
    end
    abort "Application/#{app_name} #{comp_label} の storage.secret が配列ではありません" if !tprops["secret"].nil? && !tprops["secret"].is_a?(Array)
    abort "Application/#{app_name} #{comp_label} の storage.configMap が配列ではありません" if !tprops["configMap"].nil? && !tprops["configMap"].is_a?(Array)
    abort "Application/#{app_name} #{comp_label} の storage.pvc が配列ではありません" if !tprops["pvc"].nil? && !tprops["pvc"].is_a?(Array)
    safe_array(tprops["secret"]).each do |s|
      abort "Application/#{app_name} #{comp_label} の storage.secret 要素がマッピングではありません" unless s.is_a?(Hash)
      reject_case_variant_keys!(s, %w[data stringData mountOnly name], "Application/#{app_name} #{comp_label} の storage.secret")
    end
    safe_array(tprops["pvc"]).each do |pvc|
      abort "Application/#{app_name} #{comp_label} の storage.pvc 要素がマッピングではありません" unless pvc.is_a?(Hash)
      reject_case_variant_keys!(pvc, %w[volumeName dataSource dataSourceRef selector storageClassName accessModes mountOnly],
                                "Application/#{app_name} #{comp_label} の storage.pvc")
      if !pvc["storageClassName"].nil? && !pvc["storageClassName"].is_a?(String)
        abort "Application/#{app_name} #{comp_label} の storage.pvc の storageClassName が文字列ではありません"
      end
    end
    safe_array(tprops["configMap"]).each do |cm|
      abort "Application/#{app_name} #{comp_label} の storage.configMap 要素がマッピングではありません" unless cm.is_a?(Hash)
      reject_case_variant_keys!(cm, %w[data mountOnly name], "Application/#{app_name} #{comp_label} の storage.configMap")
      next if cm["data"].nil?

      abort "Application/#{app_name} #{comp_label} の storage.configMap の data がマッピングではありません" unless cm["data"].is_a?(Hash)
      unless cm["data"].values.all? { |v| v.is_a?(String) }
        abort "Application/#{app_name} #{comp_label} の storage.configMap の data に文字列ではない値があります"
      end
    end
  when "volumes"
    reject_case_variant_keys!(tprops, %w[volumes hostPath], "Application/#{app_name} #{comp_label} の volumes trait")
    hp = tprops["hostPath"]
    if !hp.nil? && (!hp.is_a?(Array) || !hp.empty?)
      abort "Application/#{app_name} #{comp_label} の volumes trait に hostPath は指定できません"
    end
    unless tprops["volumes"].nil?
      abort "Application/#{app_name} #{comp_label} の volumes trait の volumes が配列ではありません" unless tprops["volumes"].is_a?(Array)
      tprops["volumes"].each do |v|
        abort "Application/#{app_name} #{comp_label} の volumes trait の volumes 要素がマッピングではありません" unless v.is_a?(Hash)
        reject_case_variant_keys!(v, %w[type claimName secretName cmName hostPath], "Application/#{app_name} #{comp_label} の volumes trait")
        if (v["type"].is_a?(String) && normalize_utf8(v["type"]).downcase(:fold) == "hostpath") || !v["hostPath"].nil?
          abort "Application/#{app_name} #{comp_label} の volumes trait で hostPath は禁止されています"
        end
      end
    end
  when "pvc"
    reject_case_variant_keys!(tprops, %w[volumeName dataSource dataSourceRef selector storageClassName accessModes claimName],
                              "Application/#{app_name} #{comp_label} の pvc trait")
    if !tprops["storageClassName"].nil? && !tprops["storageClassName"].is_a?(String)
      abort "Application/#{app_name} #{comp_label} の pvc trait の storageClassName が文字列ではありません"
    end
  when "securitycontext"
    reject_case_variant_keys!(tprops,
                              %w[containers privileged allowPrivilegeEscalation addCapabilities dropCapabilities procMount seccompProfile appArmorProfile seLinuxOptions],
                              "Application/#{app_name} #{comp_label} の securitycontext trait")
    if tprops.key?("containers") && !tprops["containers"].nil?
      abort "Application/#{app_name} #{comp_label} の securitycontext trait の containers が配列ではありません" unless tprops["containers"].is_a?(Array)
      tprops["containers"].each do |c|
        abort "Application/#{app_name} #{comp_label} の securitycontext trait の containers 要素がマッピングではありません" unless c.is_a?(Hash)
        reject_case_variant_keys!(c,
                                  %w[privileged allowPrivilegeEscalation addCapabilities dropCapabilities procMount seccompProfile appArmorProfile seLinuxOptions],
                                  "Application/#{app_name} #{comp_label} の securitycontext trait の containers")
      end
    end
    entries = [tprops] + safe_array(tprops["containers"])
    entries.each do |sc|
      next unless sc.is_a?(Hash)

      if !sc["privileged"].nil? && sc["privileged"] != false
        abort "Application/#{app_name} #{comp_label} の securitycontext trait で privileged は false 以外指定できません"
      end
      if !sc["allowPrivilegeEscalation"].nil? && sc["allowPrivilegeEscalation"] != false
        abort "Application/#{app_name} #{comp_label} の securitycontext trait で allowPrivilegeEscalation は false 以外指定できません"
      end
      next unless sc.key?("addCapabilities") && !sc["addCapabilities"].nil?

      caps = sc["addCapabilities"]
      unless caps.is_a?(Array) && caps.all? { |cap| cap.is_a?(String) }
        abort "Application/#{app_name} #{comp_label} の securitycontext trait の addCapabilities は文字列配列である必要があります"
      end
      bad_caps = caps.reject { |cap| ALLOWED_BASELINE_CAPABILITIES.include?(cap.upcase) }
      unless bad_caps.empty?
        abort "Application/#{app_name} #{comp_label} の securitycontext trait に許可されていない Linux capability が含まれています: #{bad_caps.map { |cap| redact_secret_label(cap) }.join(', ')}"
      end
    end
  when "podsecuritycontext"
    reject_case_variant_keys!(tprops, %w[seccompProfile appArmorProfile seLinuxOptions sysctls],
                              "Application/#{app_name} #{comp_label} の podsecuritycontext trait")
    %w[seccompProfile appArmorProfile].each do |prof_key|
      next unless tprops.key?(prof_key) && !tprops[prof_key].nil?

      prof = tprops[prof_key]
      unless prof.is_a?(Hash)
        abort "Application/#{app_name} #{comp_label} の podsecuritycontext trait の #{prof_key} がマッピングではありません"
      end
      reject_case_variant_keys!(prof, %w[type localhostProfile], "Application/#{app_name} #{comp_label} の podsecuritycontext trait の #{prof_key}")
      ptype = prof["type"]
      next if ptype.nil?
      unless ptype.is_a?(String) && %w[RuntimeDefault Localhost].include?(ptype)
        abort "Application/#{app_name} #{comp_label} の podsecuritycontext trait で #{prof_key}.type=#{redact_inspect(ptype)} は禁止されています（RuntimeDefault / Localhost のみ許可）"
      end
    end
  when "sidecar"
    reject_case_variant_keys!(tprops, %w[env cmd args ports livenessProbe readinessProbe securityContext],
                              "Application/#{app_name} #{comp_label} の sidecar trait")
    check_env_array_shape!("Application/#{app_name} #{comp_label} sidecar", tprops["env"])
    check_argv_shape!("Application/#{app_name} #{comp_label} sidecar", "cmd", tprops["cmd"])
    check_argv_shape!("Application/#{app_name} #{comp_label} sidecar", "args", tprops["args"])
    check_probe_shape!("Application/#{app_name} #{comp_label} sidecar livenessProbe", tprops["livenessProbe"])
    check_probe_shape!("Application/#{app_name} #{comp_label} sidecar readinessProbe", tprops["readinessProbe"])
    if tprops.key?("ports") && !tprops["ports"].nil?
      abort "Application/#{app_name} #{comp_label} の sidecar trait の ports が配列ではありません" unless tprops["ports"].is_a?(Array)
      tprops["ports"].each do |p|
        abort "Application/#{app_name} #{comp_label} の sidecar trait の ports 要素がマッピングではありません" unless p.is_a?(Hash)
        reject_case_variant_keys!(p, %w[hostPort containerPort protocol name], "Application/#{app_name} #{comp_label} の sidecar trait の ports")
        if !p["hostPort"].nil?
          abort "Application/#{app_name} #{comp_label} の sidecar trait で hostPort は禁止されています"
        end
      end
    end
  when "init-container"
    reject_case_variant_keys!(tprops, %w[env cmd args livenessProbe readinessProbe securityContext], "Application/#{app_name} #{comp_label} の init-container trait")
    check_env_array_shape!("Application/#{app_name} #{comp_label} init-container", tprops["env"])
    check_argv_shape!("Application/#{app_name} #{comp_label} init-container", "cmd", tprops["cmd"])
    check_argv_shape!("Application/#{app_name} #{comp_label} init-container", "args", tprops["args"])
    check_probe_shape!("Application/#{app_name} #{comp_label} init-container livenessProbe", tprops["livenessProbe"])
    check_probe_shape!("Application/#{app_name} #{comp_label} init-container readinessProbe", tprops["readinessProbe"])
  when "expose"
    reject_case_variant_keys!(tprops, %w[type ports port externalIPs], "Application/#{app_name} #{comp_label} の expose trait")
    ext_ips = tprops["externalIPs"]
    if !ext_ips.nil? && (!ext_ips.is_a?(Array) || !ext_ips.empty?)
      abort "Application/#{app_name} #{comp_label} の expose trait で externalIPs は禁止されています"
    end
    safe_array(tprops["ports"]).each do |p|
      reject_case_variant_keys!(p, %w[port nodePort protocol name], "Application/#{app_name} #{comp_label} の expose trait の ports") if p.is_a?(Hash)
    end
  when "env"
    reject_case_variant_keys!(tprops, %w[env containers containerName], "Application/#{app_name} #{comp_label} の env trait")
    unless tprops["containerName"].nil? || tprops["containerName"].is_a?(String)
      abort "Application/#{app_name} #{comp_label} の env trait の containerName が文字列ではありません"
    end
    unless tprops["env"].nil?
      abort "Application/#{app_name} #{comp_label} の env trait の env がマッピングではありません" unless tprops["env"].is_a?(Hash)
      unless tprops["env"].values.all? { |v| v.is_a?(String) }
        abort "Application/#{app_name} #{comp_label} の env trait の env に文字列ではない値があります"
      end
    end
    abort "Application/#{app_name} #{comp_label} の env trait の containers が配列ではありません" if !tprops["containers"].nil? && !tprops["containers"].is_a?(Array)
    safe_array(tprops["containers"]).each do |c|
      abort "Application/#{app_name} #{comp_label} の env trait の containers 要素が不正です" unless c.is_a?(Hash) && (c["env"].nil? || c["env"].is_a?(Hash))
      reject_case_variant_keys!(c, %w[env containerName], "Application/#{app_name} #{comp_label} の env trait の containers")
      unless c["containerName"].nil? || c["containerName"].is_a?(String)
        abort "Application/#{app_name} #{comp_label} の env trait の containers[].containerName が文字列ではありません"
      end
      if c["env"].is_a?(Hash) && !c["env"].values.all? { |v| v.is_a?(String) }
        abort "Application/#{app_name} #{comp_label} の env trait の containers[].env に文字列ではない値があります"
      end
    end
  when "command"
    reject_case_variant_keys!(tprops, %w[command args addArgs delArgs containers containerName], "Application/#{app_name} #{comp_label} の command trait")
    unless tprops["containerName"].nil? || tprops["containerName"].is_a?(String)
      abort "Application/#{app_name} #{comp_label} の command trait の containerName が文字列ではありません"
    end
    %w[command args addArgs delArgs].each { |f| check_argv_shape!("Application/#{app_name} #{comp_label} command", f, tprops[f]) }
    abort "Application/#{app_name} #{comp_label} の command trait の containers が配列ではありません" if !tprops["containers"].nil? && !tprops["containers"].is_a?(Array)
    safe_array(tprops["containers"]).each do |c|
      abort "Application/#{app_name} #{comp_label} の command trait の containers 要素が不正です" unless c.is_a?(Hash)
      reject_case_variant_keys!(c, %w[command args addArgs delArgs containerName], "Application/#{app_name} #{comp_label} の command trait の containers")
      unless c["containerName"].nil? || c["containerName"].is_a?(String)
        abort "Application/#{app_name} #{comp_label} の command trait の containers[].containerName が文字列ではありません"
      end
      %w[command args addArgs delArgs].each { |f| check_argv_shape!("Application/#{app_name} #{comp_label} command", f, c[f]) }
    end
  when "startup-probe"
    reject_case_variant_keys!(tprops, %w[probes], "Application/#{app_name} #{comp_label} の startup-probe trait")
    check_probe_shape!("Application/#{app_name} #{comp_label} startup-probe", tprops)
    unless tprops["probes"].nil?
      abort "Application/#{app_name} #{comp_label} の startup-probe trait の probes が配列ではありません" unless tprops["probes"].is_a?(Array)
      tprops["probes"].each_with_index do |pr, idx|
        check_probe_shape!("Application/#{app_name} #{comp_label} startup-probe[#{idx}]", pr)
      end
    end
  when "lifecycle"
    reject_case_variant_keys!(tprops, %w[postStart preStop], "Application/#{app_name} #{comp_label} の lifecycle trait")
    check_probe_shape!("Application/#{app_name} #{comp_label} lifecycle.postStart", tprops["postStart"])
    check_probe_shape!("Application/#{app_name} #{comp_label} lifecycle.preStop", tprops["preStop"])
  when *INGRESS_TRAIT_TYPES
    reject_case_variant_keys!(tprops, %w[domain http secretName existingServiceName], "Application/#{app_name} #{comp_label} の #{ttype} trait")
  end
end

def check_component_security_and_shape!(app_name, comp, require_name:, require_type:, allow_ingress:, allow_safe_inputs: require_name, is_override: !require_name)
  abort "Application/#{app_name} の component がマッピングではありません" unless comp.is_a?(Hash)
  cname = non_empty_str(comp["name"])
  comp_label = cname ? "component/#{redact_secret_label(cname)}" : "component"
  if is_override
    enforce_allowed_keys!(comp, OVERRIDE_COMPONENT_ALLOWED_KEYS, "Application/#{app_name} #{comp_label}")
  else
    reject_case_variant_keys!(comp, %w[name type externalRevision properties traits inputs outputs dependsOn scopes], "Application/#{app_name} #{comp_label}")
  end
  ctype = non_empty_str(comp["type"])
  if require_name
    abort "Application/#{app_name} の component.name が DNS-1123 ラベル形式ではありません: #{redact_inspect(comp['name'])}" unless cname && cname.match?(DNS_LABEL_RE)
  elsif !comp["name"].nil? && !comp["name"].is_a?(String)
    abort "Application/#{app_name} の override component.name が文字列ではありません"
  end
  if require_type || (!comp["type"].nil? && comp["type"] != "")
    unless ctype && ALLOWED_COMPONENT_TYPES.include?(ctype)
      abort "Application/#{app_name} に許可されていない component type が含まれています: #{redact_inspect(comp['type'])}"
    end
  end

  check_component_inputs!(app_name, comp_label, comp["inputs"], allow_safe_inputs: allow_safe_inputs)

  props = comp["properties"]
  abort "Application/#{app_name} #{comp_label} の properties がマッピングではありません" if !props.nil? && !props.is_a?(Hash)
  if props.is_a?(Hash)
    reject_case_variant_keys!(props,
                              %w[volumeMounts volumes exposeType ports port env cmd args livenessProbe readinessProbe imagePullSecrets],
                              "Application/#{app_name} #{comp_label} の properties")
    check_env_array_shape!("Application/#{app_name} #{comp_label}", props["env"])
    check_argv_shape!("Application/#{app_name} #{comp_label}", "cmd", props["cmd"])
    check_argv_shape!("Application/#{app_name} #{comp_label}", "args", props["args"])
    check_probe_shape!("Application/#{app_name} #{comp_label} livenessProbe", props["livenessProbe"])
    check_probe_shape!("Application/#{app_name} #{comp_label} readinessProbe", props["readinessProbe"])
    if props["exposeType"].is_a?(String) && normalize_utf8(props["exposeType"]).downcase(:fold) == "externalname"
      abort "Application/#{app_name} #{comp_label} の exposeType に ExternalName は指定できません"
    end
    safe_array(props["ports"]).each do |p|
      reject_case_variant_keys!(p, %w[port containerPort name protocol expose nodePort], "Application/#{app_name} #{comp_label} の properties.ports") if p.is_a?(Hash)
    end
    vm = props["volumeMounts"]
    abort "Application/#{app_name} #{comp_label} の volumeMounts がマッピングではありません" if !vm.nil? && !vm.is_a?(Hash)
    if vm.is_a?(Hash)
      reject_case_variant_keys!(vm, %w[hostPath pvc secret configMap emptyDir], "Application/#{app_name} #{comp_label} の volumeMounts")
      hp = vm["hostPath"]
      if !hp.nil? && (!hp.is_a?(Array) || !hp.empty?)
        abort "Application/#{app_name} #{comp_label} の volumeMounts.hostPath は禁止されています"
      end
    end
    unless props["volumes"].nil?
      abort "Application/#{app_name} #{comp_label} の properties.volumes が配列ではありません" unless props["volumes"].is_a?(Array)
      props["volumes"].each do |v|
        abort "Application/#{app_name} #{comp_label} の properties.volumes 要素がマッピングではありません" unless v.is_a?(Hash)
        reject_case_variant_keys!(v, %w[type claimName secretName cmName hostPath], "Application/#{app_name} #{comp_label} の properties.volumes")
        if (v["type"].is_a?(String) && normalize_utf8(v["type"]).downcase(:fold) == "hostpath") || !v["hostPath"].nil?
          abort "Application/#{app_name} #{comp_label} の properties.volumes で hostPath は禁止されています"
        end
      end
    end
  end

  traits = comp["traits"]
  abort "Application/#{app_name} #{comp_label} の traits が配列ではありません" if !traits.nil? && !traits.is_a?(Array)
  safe_array(traits).each do |t|
    check_trait_security_and_shape!(app_name, comp_label, t, allow_ingress: allow_ingress, is_override: is_override)
  end
end

def expected_source_namespace
  SOURCE_NAMESPACE.empty? ? "dev-#{APP}" : SOURCE_NAMESPACE
end

def check_topology_properties!(app_name, pprops)
  enforce_allowed_keys!(pprops, TOPOLOGY_ALLOWED_KEYS, "Application/#{app_name} の topology policy")

  clusters = pprops["clusters"]
  unless clusters.nil?
    abort "Application/#{app_name} の topology policy の clusters が配列ではありません" unless clusters.is_a?(Array)
    bad_clusters = clusters.reject { |cl| cl == "local" }
    unless bad_clusters.empty?
      abort "Application/#{app_name} の topology policy に local 以外のクラスタが含まれています: #{bad_clusters.map { |cl| redact_inspect(cl) }.join(', ')}"
    end
  end

  %w[clusterLabelSelector clusterSelector].each do |sel_key|
    val = pprops[sel_key]
    next if val.nil?
    unless val.is_a?(Hash) && val.empty?
      abort "Application/#{app_name} の topology policy で #{sel_key} は使用できません"
    end
  end

  return unless pprops.key?("namespace") && !pprops["namespace"].nil?

  unless pprops["namespace"].is_a?(String)
    abort "Application/#{app_name} の topology policy の namespace が文字列ではありません"
  end
  target_ns = pprops["namespace"]
  if !target_ns.empty? && target_ns != expected_source_namespace
    abort "Application/#{app_name} の topology policy が別 Namespace (#{redact_secret_label(target_ns)}) を指定しているため昇格できません"
  end
end

def check_workflow_steps_shape!(app_name, steps, depth = 0)
  abort "Application/#{app_name} の workflow.steps が配列ではありません" unless steps.is_a?(Array)

  steps.each do |st|
    abort "Application/#{app_name} の workflow step がマッピングではありません" unless st.is_a?(Hash)
    reject_case_variant_keys!(st, %w[name type properties inputs outputs subSteps], "Application/#{app_name} の workflow step")
    stype = non_empty_str(st["type"])
    unless stype && ALLOWED_WORKFLOW_STEP_TYPES.include?(stype)
      abort "Application/#{app_name} に許可されていない workflow step type が含まれています: #{redact_inspect(st['type'])}"
    end
    if depth >= 1 && stype == "step-group"
      abort "Application/#{app_name} の workflow subSteps 内で step-group は使用できません"
    end
    unless st["inputs"].nil?
      abort "Application/#{app_name} の workflow step #{stype} の inputs が配列ではありません" unless st["inputs"].is_a?(Array)
      if INPUT_FORBIDDEN_WORKFLOW_STEP_TYPES.include?(stype) && !st["inputs"].empty?
        abort "Application/#{app_name} の workflow step #{stype} で inputs は使用できません"
      end
    end

    sprops = st["properties"]
    abort "Application/#{app_name} の workflow step #{stype} の properties がマッピングではありません" if !sprops.nil? && !sprops.is_a?(Hash)
    if sprops.is_a?(Hash)
      case stype
      when "apply-component"
        enforce_allowed_keys!(sprops, APPLY_COMPONENT_ALLOWED_KEYS, "Application/#{app_name} の workflow step apply-component")
        if sprops.key?("namespace") && !sprops["namespace"].nil?
          unless sprops["namespace"].is_a?(String)
            abort "Application/#{app_name} の workflow step apply-component の namespace が文字列ではありません"
          end
          target_ns = sprops["namespace"]
          if !target_ns.empty? && target_ns != expected_source_namespace
            abort "Application/#{app_name} の workflow step apply-component が別 Namespace (#{redact_secret_label(target_ns)}) を指定しているため昇格できません"
          end
        end
        if sprops.key?("cluster") && !sprops["cluster"].nil?
          unless sprops["cluster"].is_a?(String)
            abort "Application/#{app_name} の workflow step apply-component の cluster が文字列ではありません"
          end
          unless sprops["cluster"].empty? || sprops["cluster"] == "local"
            abort "Application/#{app_name} の workflow step apply-component に local 以外の cluster (#{redact_secret_label(sprops['cluster'])}) は指定できません"
          end
        end
      when "clean-jobs"
        enforce_allowed_keys!(sprops, CLEAN_JOBS_ALLOWED_KEYS, "Application/#{app_name} の workflow step clean-jobs")
        if sprops.key?("namespace") && !sprops["namespace"].nil?
          unless sprops["namespace"].is_a?(String)
            abort "Application/#{app_name} の workflow step clean-jobs の namespace が文字列ではありません"
          end
          target_ns = sprops["namespace"]
          if !target_ns.empty? && target_ns != expected_source_namespace
            abort "Application/#{app_name} の workflow step clean-jobs が別 Namespace (#{redact_secret_label(target_ns)}) を指定しているため昇格できません"
          end
        end
      when "deploy"
        enforce_allowed_keys!(sprops, DEPLOY_STEP_ALLOWED_KEYS, "Application/#{app_name} の workflow step deploy")
        if sprops.key?("inlinePolicies") && !sprops["inlinePolicies"].nil?
          ip = sprops["inlinePolicies"]
          unless ip.is_a?(Array) && ip.empty?
            abort "Application/#{app_name} の workflow step deploy で inlinePolicies は使用できません"
          end
        end
        if sprops.key?("policies") && !sprops["policies"].nil?
          pols = sprops["policies"]
          unless pols.is_a?(Array) && pols.all? { |pn| pn.is_a?(String) }
            abort "Application/#{app_name} の workflow step deploy の policies は文字列配列である必要があります"
          end
        end
      end
    end

    next if st["subSteps"].nil?

    abort "Application/#{app_name} の workflow step #{stype} の subSteps が配列ではありません" unless st["subSteps"].is_a?(Array)
    if depth >= 1
      unless st["subSteps"].empty?
        abort "Application/#{app_name} の workflow subSteps をさらにネストすることはできません"
      end
    else
      check_workflow_steps_shape!(app_name, st["subSteps"], depth + 1)
    end
  end
end

def check_application_shape!(name, app)
  safe_app = redact_secret_label(name)
  unless app["apiVersion"] == "core.oam.dev/v1beta1"
    abort "Application/#{safe_app} の apiVersion が非対応です: #{redact_inspect(app['apiVersion'])}"
  end

  spec = app["spec"]
  abort "Application/#{safe_app} の spec がマッピングではありません" unless spec.is_a?(Hash)
  reject_case_variant_keys!(spec, %w[components policies workflow], "Application/#{safe_app} の spec")
  comps = spec["components"]
  abort "Application/#{safe_app} の spec.components が配列ではありません" unless comps.is_a?(Array)

  seen_comp_names = Set.new
  comps.each do |c|
    check_component_security_and_shape!(safe_app, c, require_name: true, require_type: true, allow_ingress: true, allow_safe_inputs: true)
    cname = c["name"]
    abort "Application/#{safe_app} 内でコンポーネント名が重複しています: #{redact_secret_label(cname)}" if seen_comp_names.include?(cname)
    seen_comp_names << cname
  end

  unless spec["policies"].nil?
    abort "Application/#{safe_app} の spec.policies が配列ではありません" unless spec["policies"].is_a?(Array)
    spec["policies"].each do |pol|
      abort "Application/#{safe_app} の policy がマッピングではありません" unless pol.is_a?(Hash)
      reject_case_variant_keys!(pol, %w[name type properties], "Application/#{safe_app} の policy")
      ptype = non_empty_str(pol["type"])
      unless ptype && ALLOWED_POLICY_TYPES.include?(ptype)
        abort "Application/#{safe_app} に許可されていない policy type が含まれています: #{redact_inspect(pol['type'])}"
      end
      pprops = pol["properties"]
      abort "Application/#{safe_app} の policy #{ptype} の properties がマッピングではありません" if !pprops.nil? && !pprops.is_a?(Hash)

      if ptype == "topology" && pprops.is_a?(Hash)
        check_topology_properties!(safe_app, pprops)
      elsif ptype == "override" && pprops.is_a?(Hash)
        enforce_allowed_keys!(pprops, OVERRIDE_PROPERTIES_ALLOWED_KEYS, "Application/#{safe_app} の override policy")
        if !pprops["selector"].nil? && !(pprops["selector"].is_a?(Array) && pprops["selector"].all? { |s| s.is_a?(String) })
          abort "Application/#{safe_app} の override policy の selector は文字列配列である必要があります"
        end
        abort "Application/#{safe_app} の override policy の components が配列ではありません" if !pprops["components"].nil? && !pprops["components"].is_a?(Array)
        safe_array(pprops["components"]).each do |oc|
          check_component_security_and_shape!(safe_app, oc, require_name: false, require_type: false, allow_ingress: false, allow_safe_inputs: false, is_override: true)
        end
      end
    end
  end

  return if spec["workflow"].nil?

  wf = spec["workflow"]
  abort "Application/#{safe_app} の spec.workflow がマッピングではありません" unless wf.is_a?(Hash)
  reject_case_variant_keys!(wf, %w[ref steps mode], "Application/#{safe_app} の spec.workflow")
  unless wf["ref"].nil? || (wf["ref"].is_a?(String) && wf["ref"].empty?)
    abort "Application/#{safe_app} の spec.workflow.ref は昇格できません: #{redact_inspect(wf['ref'])}"
  end
  check_workflow_steps_shape!(safe_app, wf["steps"]) unless wf["steps"].nil?
end

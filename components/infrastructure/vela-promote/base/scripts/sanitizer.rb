# frozen_string_literal: true

# KubeVela Application / 補助リソースのサニタイズ、Secret 参照収集、
# Ingress 候補選定、ホスト名書き換え、Trait / Policy 操作ヘルパー。
require "digest"
require "set"
require_relative "yaml_codec"
require_relative "secret_scanner"
require_relative "validator"

# ---------------------------------------------------------------------------
# サニタイズ処理（Application + 補助リソース）
# ---------------------------------------------------------------------------

def clean_annotations_hash!(container)
  return unless container.is_a?(Hash)

  if (anno = container["annotations"]).is_a?(Hash)
    anno.delete_if { |k, _| VELA_VOLATILE_ANNO.include?(k.to_s) || k.to_s.match?(VOLATILE_ANNO_PREFIX) }
    container.delete("annotations") if anno.empty?
  end
end

def clean_labels_hash!(container)
  return unless container.is_a?(Hash)

  if (labels = container["labels"]).is_a?(Hash)
    labels.delete_if { |k, _| VELA_VOLATILE_LABELS.include?(k.to_s) || k.to_s.match?(VELA_VOLATILE_LABEL_PREFIX) }
    container.delete("labels") if labels.empty?
  end
end

def sanitize_pvc_spec_hash!(pvc_hash, label_name)
  return unless pvc_hash.is_a?(Hash)

  if !pvc_hash["storageClassName"].nil? && !pvc_hash["storageClassName"].is_a?(String)
    abort "PVC #{redact_secret_label(label_name)} の storageClassName が文字列ではありません"
  end
  VOLATILE_PVC_FIELDS.each { |k| pvc_hash.delete(k) }
  return unless pvc_hash["storageClassName"] == "manual"

  pvc_hash.delete("storageClassName")
  $manual_pvcs << label_name
end

def sanitize_component_expose_and_traits!(comp, app_name, is_override: false)
  cname = non_empty_str(comp["name"]) || "(override)"
  props = comp["properties"]

  if props.is_a?(Hash)
    if %w[LoadBalancer NodePort].include?(props["exposeType"])
      $downgraded_services << [cname, props["exposeType"]]
      props["exposeType"] = "ClusterIP"
    end
    safe_array(props["ports"]).each { |p| p.delete("nodePort") if p.is_a?(Hash) }
  end

  return unless comp["traits"].is_a?(Array)

  gateway_ports = []
  needs_expose_synthesis = false
  kept_traits = []

  comp["traits"].each do |t|
    ttype = t["type"]
    tprops = t["properties"].is_a?(Hash) ? t["properties"] : {}

    if INGRESS_TRAIT_TYPES.include?(ttype)
      $dev_has_ingress = true
      domain = non_empty_str(tprops["domain"])
      $dev_ingress_hosts << domain if domain
      sec_name = non_empty_str(tprops["secretName"])
      $gateway_secret_refs << sec_name if sec_name

      http_ports = tprops["http"].is_a?(Hash) ? tprops["http"].values.filter_map { |v| valid_port_int(v) }.uniq.sort : []
      if ttype != "pure-ingress"
        existing_svc = non_empty_str(tprops["existingServiceName"])
        if existing_svc
          $gateway_existing_services << [existing_svc, http_ports]
          $gateway_preferred_ports[existing_svc].merge(http_ports)
        else
          needs_expose_synthesis = true
          gateway_ports.concat(http_ports)
          $gateway_preferred_ports[cname].merge(http_ports) unless is_override
        end
      elsif !is_override
        $gateway_preferred_ports[cname].merge(http_ports)
      end
      next
    end

    case ttype
    when "expose"
      if tprops["type"] == "ExternalName"
        $dropped_externalname_services << cname
        next
      elsif %w[LoadBalancer NodePort].include?(tprops["type"])
        $downgraded_services << [cname, tprops["type"]]
        tprops["type"] = "ClusterIP"
      end
      safe_array(tprops["ports"]).each { |p| p.delete("nodePort") if p.is_a?(Hash) }
    when "storage"
      safe_array(tprops["pvc"]).each_with_index do |pvc, idx|
        next unless pvc.is_a?(Hash)

        pname = non_empty_str(pvc["name"]) || "pvc[#{idx}]"
        sanitize_pvc_spec_hash!(pvc, "#{cname}/#{pname}")
      end
    when "pvc"
      pname = non_empty_str(tprops["claimName"]) || cname
      sanitize_pvc_spec_hash!(tprops, "#{cname}/#{pname}")
    when "labels"
      tprops.delete_if { |k, _| VELA_VOLATILE_LABELS.include?(k.to_s) || k.to_s.match?(VELA_VOLATILE_LABEL_PREFIX) }
      next if tprops.empty? && !(is_override && t["disable"] == true)
    when "annotations"
      tprops.delete_if { |k, _| VELA_VOLATILE_ANNO.include?(k.to_s) || k.to_s.match?(VOLATILE_ANNO_PREFIX) }
      next if tprops.empty? && !(is_override && t["disable"] == true)
    end

    kept_traits << t
  end

  if !is_override && needs_expose_synthesis
    target_ports = gateway_ports.uniq.sort
    if target_ports.empty? && props.is_a?(Hash)
      target_ports = safe_array(props["ports"]).filter_map do |p|
        next nil unless p.is_a?(Hash)

        proto = p["protocol"].to_s.upcase
        valid_port_int(p["port"]) if proto.empty? || proto == "TCP"
      end.uniq.sort
      if target_ports.empty? && (single_p = valid_port_int(props["port"]))
        target_ports = [single_p]
      end
    end

    exposed_tcp_ports = Set.new
    uses_webservice_expose = %w[webservice statefulset].include?(comp["type"]) &&
                             props.is_a?(Hash) &&
                             safe_array(props["ports"]).any? { |p| p.is_a?(Hash) && p["expose"] == true }
    if uses_webservice_expose
      safe_array(props["ports"]).each do |p|
        next unless p.is_a?(Hash) && p["expose"] == true

        proto = p["protocol"].to_s.upcase
        pnum = valid_port_int(p["port"])
        exposed_tcp_ports << pnum if pnum && (proto.empty? || proto == "TCP")
      end
    end

    expose_trait = kept_traits.find { |t| t["type"] == "expose" }
    if expose_trait && expose_trait["properties"].is_a?(Hash)
      etp = expose_trait["properties"]
      if etp["ports"].is_a?(Array) && !etp["ports"].empty?
        etp["ports"].each do |p|
          next unless p.is_a?(Hash)

          proto = p["protocol"].to_s.upcase
          pnum = valid_port_int(p["port"])
          exposed_tcp_ports << pnum if pnum && (proto.empty? || proto == "TCP")
        end
      elsif etp["port"].is_a?(Array)
        etp["port"].each do |p|
          pnum = valid_port_int(p)
          exposed_tcp_ports << pnum if pnum
        end
      end
    end

    missing_ports = target_ports.reject { |p| exposed_tcp_ports.include?(p) }
    unless missing_ports.empty?
      if uses_webservice_expose
        # webservice / statefulset が既に expose: true で Service/<comp> を描画しているため、
        # expose trait との Service 衝突を避け props["ports"] 側で gateway ポートを公開する。
        missing_ports.each do |pnum|
          existing_entry = props["ports"].find do |pe|
            next false unless pe.is_a?(Hash) && valid_port_int(pe["port"]) == pnum

            proto = pe["protocol"].to_s.upcase
            proto.empty? || proto == "TCP"
          end
          if existing_entry
            existing_entry["expose"] = true
          else
            props["ports"] << { "port" => pnum, "expose" => true, "protocol" => "TCP" }
          end
        end
        $updated_component_expose_ports << "#{app_name}/#{cname}"
      elsif expose_trait
        expose_trait["properties"] ||= {}
        etp = expose_trait["properties"]
        etp["type"] ||= "ClusterIP"
        if etp["ports"].is_a?(Array) && !etp["ports"].empty?
          missing_ports.each { |pnum| etp["ports"] << { "port" => pnum, "protocol" => "TCP" } }
        elsif etp["port"].is_a?(Array)
          etp["port"] = (etp["port"] + missing_ports).uniq
        else
          etp["ports"] = missing_ports.map { |pnum| { "port" => pnum, "protocol" => "TCP" } }
        end
        $synthesized_expose_services << "#{app_name}/#{cname}"
      else
        kept_traits << {
          "type" => "expose",
          "properties" => {
            "type" => "ClusterIP",
            "ports" => missing_ports.map { |pnum| { "port" => pnum, "protocol" => "TCP" } }
          }
        }
        $synthesized_expose_services << "#{app_name}/#{cname}"
      end
    end
  end

  if kept_traits.empty?
    comp.delete("traits")
  else
    comp["traits"] = kept_traits
  end
end

def dev_only_component?(comp)
  return false unless comp.is_a?(Hash)

  safe_array(comp["traits"]).any? do |t|
    next false unless t.is_a?(Hash) && %w[annotations labels].include?(t["type"]) && t["properties"].is_a?(Hash)

    val = t["properties"][DEV_ONLY_MARKER_KEY]
    val == true || (val.is_a?(String) && val.strip.casecmp?("true"))
  end
end

def clean_workflow_steps!(app_name, steps, stripped_policy_names, retained_policy_names, dev_only_names = Set.new)
  return unless steps.is_a?(Array)

  unless dev_only_names.empty?
    steps.reject! do |st|
      next false unless st.is_a?(Hash) && st["type"] == "apply-component" && st["properties"].is_a?(Hash)

      comp_ref = non_empty_str(st["properties"]["component"])
      comp_ref && dev_only_names.include?(comp_ref)
    end
  end

  steps.each do |st|
    next unless st.is_a?(Hash)

    sprops = st["properties"]
    if sprops.is_a?(Hash)
      if %w[apply-component clean-jobs].include?(st["type"])
        sprops.delete("namespace")
      elsif st["type"] == "deploy"
        if sprops["inlinePolicies"].is_a?(Array) && sprops["inlinePolicies"].empty?
          sprops.delete("inlinePolicies")
        end
        if sprops["policies"].is_a?(Array)
          sprops["policies"] -= stripped_policy_names.to_a
          undeclared = sprops["policies"].reject { |pn| retained_policy_names.include?(pn) }
          unless undeclared.empty?
            abort "Application/#{redact_secret_label(app_name)} の workflow step deploy が spec.policies に存在しない外部ポリシーを参照しています: #{undeclared.map { |pn| redact_secret_label(pn) }.join(', ')}"
          end
          sprops.delete("policies") if sprops["policies"].empty?
        end
      end
      st.delete("properties") if sprops.empty?
    end
    if st["subSteps"].is_a?(Array)
      clean_workflow_steps!(app_name, st["subSteps"], stripped_policy_names, retained_policy_names, dev_only_names)
    end
  end
end

def trivial_default_deploy_workflow?(wf)
  return true unless wf.is_a?(Hash)
  return false if wf["mode"].is_a?(Hash) && !wf["mode"].empty?

  steps = safe_array(wf["steps"])
  return true if steps.empty?

  steps.all? do |st|
    next false unless st.is_a?(Hash) && st["type"] == "deploy"
    next false unless (st.keys - %w[name type properties]).empty?

    props = st["properties"]
    props.nil? || props.empty? || props == { "auto" => true }
  end
end

def assert_workflow_step_names!(app_name, steps)
  safe_app = redact_secret_label(app_name)
  safe_array(steps).each do |st|
    abort "Application/#{safe_app} のカスタム workflow step に name がありません" unless non_empty_str(st["name"])
    assert_workflow_step_names!(app_name, st["subSteps"]) if st["subSteps"].is_a?(Array)
  end
end

def clean_application!(app)
  meta = app["metadata"]
  app_name = meta["name"]
  spec = app["spec"]
  return nil if safe_array(spec["components"]).empty?

  app.delete("status")
  VOLATILE_META.each { |k| meta.delete(k) }
  clean_annotations_hash!(meta)
  clean_labels_hash!(meta)

  kept_components = []
  dev_only_names = Set.new
  dev_only_outputs = Set.new
  spec["components"].each do |comp|
    if dev_only_component?(comp)
      cname = non_empty_str(comp["name"])
      dev_only_names << cname if cname
      $skipped_dev_only_components << "#{app_name}/#{cname || '(unnamed)'}"
      safe_array(comp["outputs"]).each do |out|
        oname = out.is_a?(Hash) ? non_empty_str(out["name"]) : nil
        dev_only_outputs << oname if oname
      end
      next
    end
    kept_components << comp
  end
  return nil if kept_components.empty?

  unless dev_only_outputs.empty?
    kept_components.each do |comp|
      safe_array(comp["inputs"]).each do |inp|
        from_key = inp.is_a?(Hash) ? non_empty_str(inp["from"]) : nil
        next unless from_key && dev_only_outputs.include?(from_key)

        abort "Application/#{redact_secret_label(app_name)} の component/#{redact_secret_label(comp['name'])} が " \
              "#{DEV_ONLY_MARKER_KEY} コンポーネントの output (#{redact_secret_label(from_key)}) を inputs で参照しています"
      end
    end
  end

  spec["components"] = kept_components
  spec["components"].each do |comp|
    if !dev_only_names.empty? && comp["dependsOn"].is_a?(Array)
      comp["dependsOn"] = comp["dependsOn"].reject { |dep| dep.is_a?(String) && dev_only_names.include?(dep) }
      comp.delete("dependsOn") if comp["dependsOn"].empty?
    end
    if comp.key?("externalRevision")
      $stripped_external_revisions << "#{app_name}/#{comp['name']}"
      comp.delete("externalRevision")
    end
    sanitize_component_expose_and_traits!(comp, app_name, is_override: false)
  end

  stripped_policy_names = Set.new
  retained_policy_names = Set.new
  if spec["policies"].is_a?(Array)
    kept_policies = []
    spec["policies"].each do |pol|
      pname = non_empty_str(pol["name"])
      if pol["type"] == "topology"
        stripped_policy_names << pname if pname
        next
      elsif pol["type"] == "override" && pol["properties"].is_a?(Hash)
        pprops = pol["properties"]
        if !dev_only_names.empty? && pprops["selector"].is_a?(Array) && !pprops["selector"].empty?
          pprops["selector"] = pprops["selector"].reject { |s| s.is_a?(String) && dev_only_names.include?(s) }
          if pprops["selector"].empty?
            stripped_policy_names << pname if pname
            next
          end
        end
        if pprops["components"].is_a?(Array)
          had_comps = !pprops["components"].empty?
          unless dev_only_names.empty?
            pprops["components"] = pprops["components"].reject do |oc|
              oc.is_a?(Hash) && non_empty_str(oc["name"]) && dev_only_names.include?(oc["name"])
            end
            if had_comps && pprops["components"].empty?
              stripped_policy_names << pname if pname
              next
            end
          end
          pprops["components"].each do |oc|
            if oc.is_a?(Hash) && oc.key?("externalRevision")
              oc_name = non_empty_str(oc["name"]) || "(override)"
              $stripped_external_revisions << "#{app_name}/override/#{oc_name}"
              oc.delete("externalRevision")
            end
            sanitize_component_expose_and_traits!(oc, app_name, is_override: true)
          end
        end
        pol.delete("properties") if pprops.empty?
      elsif !dev_only_names.empty? && pol["properties"].is_a?(Hash) && pol["properties"]["rules"].is_a?(Array)
        rules = pol["properties"]["rules"]
        had_rules = !rules.empty?
        filtered_rules = []
        rules.each do |r|
          if r.is_a?(Hash) && r["selector"].is_a?(Hash) && r["selector"]["componentNames"].is_a?(Array)
            had_cn = !r["selector"]["componentNames"].empty?
            r["selector"]["componentNames"] = r["selector"]["componentNames"].reject { |cn| cn.is_a?(String) && dev_only_names.include?(cn) }
            next if had_cn && r["selector"]["componentNames"].empty?
          end
          filtered_rules << r
        end
        if had_rules && filtered_rules.empty?
          stripped_policy_names << pname if pname
          next
        end
        pol["properties"]["rules"] = filtered_rules
      end
      retained_policy_names << pname if pname
      kept_policies << pol
    end
    if kept_policies.empty?
      spec.delete("policies")
    else
      spec["policies"] = kept_policies
    end
  end

  if (wf = spec["workflow"]).is_a?(Hash)
    clean_workflow_steps!(app_name, wf["steps"], stripped_policy_names, retained_policy_names, dev_only_names)
    if trivial_default_deploy_workflow?(wf)
      spec.delete("workflow")
    else
      assert_workflow_step_names!(app_name, wf["steps"])
    end
  end

  meta["annotations"] ||= {}
  meta["annotations"]["config.kubernetes.io/depends-on"] = APP_DEPENDS_ON
  app
end

def clean(obj)
  return nil unless obj.is_a?(Hash)

  kind = non_empty_str(obj["kind"])
  meta = obj["metadata"].is_a?(Hash) ? obj["metadata"] : nil
  name = meta ? non_empty_str(meta["name"]) : nil

  if kind != "Application"
    return nil if meta && (safe_array(meta["ownerReferences"]).any? || vela_managed?(meta))
  end

  unless kind && ALLOWED_KINDS.include?(kind)
    kyverno_policy = kind == "NetworkPolicy" && (kyverno_managed?(meta) || KYVERNO_NETWORK_POLICIES.include?(name))
    $dropped[kind.to_s] << name unless kyverno_policy
    return nil
  end

  abort "リソース #{kind} の metadata.name が不正です" unless meta && name
  safe_name = redact_secret_label(name)
  abort "リソース #{kind}/#{safe_name} の metadata.annotations がマッピングではありません" if !meta["annotations"].nil? && !meta["annotations"].is_a?(Hash)
  abort "リソース #{kind}/#{safe_name} の metadata.labels がマッピングではありません" if !meta["labels"].nil? && !meta["labels"].is_a?(Hash)
  abort "リソース #{kind}/#{safe_name} の spec がマッピングではありません" if !obj["spec"].nil? && !obj["spec"].is_a?(Hash)

  if kind == "Application"
    check_application_shape!(name, obj)
    return clean_application!(obj)
  end

  check_configmap_shape!(name, obj["data"], obj["binaryData"]) if kind == "ConfigMap"
  return nil if kind == "ServiceAccount" && name == "default"
  return nil if kind == "ConfigMap" && name == "kube-root-ca.crt"
  return nil if kyverno_managed?(meta)

  obj.delete("status")
  VOLATILE_META.each { |k| meta.delete(k) }
  clean_annotations_hash!(meta)
  clean_labels_hash!(meta)

  if kind == "PersistentVolumeClaim" && obj["spec"].is_a?(Hash)
    reject_case_variant_keys!(obj["spec"], %w[volumeName dataSource dataSourceRef selector storageClassName accessModes], "PersistentVolumeClaim/#{safe_name} の spec")
    sanitize_pvc_spec_hash!(obj["spec"], name)
  end

  obj
end

# 機密検査通過後: storage.secret[].mountOnly = true を強制し、空の data/stringData キーを除去する
def enforce_storage_secret_mount_only!(apps)
  enforce_traits = lambda do |traits, scope|
    safe_array(traits).each do |t|
      next unless t.is_a?(Hash) && t["type"] == "storage" && t["properties"].is_a?(Hash)

      safe_array(t["properties"]["secret"]).each do |s|
        next unless s.is_a?(Hash)

        s.delete("data") if s["data"].is_a?(Hash) && s["data"].empty?
        s.delete("stringData") if s["stringData"].is_a?(Hash) && s["stringData"].empty?
        unless s["mountOnly"] == true
          s["mountOnly"] = true
          sname = non_empty_str(s["name"]) || "(無名)"
          $forced_secret_mount_only << "#{scope}/#{sname}"
        end
      end
    end
  end

  apps.each do |app|
    app_name = app["metadata"]["name"]
    safe_array(safe_dig(app, "spec", "components")).each do |comp|
      enforce_traits.call(comp["traits"], "#{app_name}/#{comp['name']}")
    end
    safe_array(safe_dig(app, "spec", "policies")).each do |pol|
      next unless pol.is_a?(Hash) && pol["type"] == "override" && pol["properties"].is_a?(Hash)

      safe_array(pol["properties"]["components"]).each do |oc|
        enforce_traits.call(oc["traits"], "#{app_name}/override")
      end
    end
  end
end

# ---------------------------------------------------------------------------
# 参照している Secret を集める（KubeVela Application + 補助 ServiceAccount）
# ---------------------------------------------------------------------------

def collect_component_secret_refs(comp, refs, optional_seen)
  return unless comp.is_a?(Hash)

  props = comp["properties"]
  if props.is_a?(Hash)
    safe_array(props["imagePullSecrets"]).each do |s|
      sname = s.is_a?(String) ? non_empty_str(s) : (s.is_a?(Hash) ? non_empty_str(s["name"]) : nil)
      refs[sname][:pull] = true if sname && !sname.start_with?("default-token-")
    end

    safe_array(props["env"]).each do |e|
      next unless e.is_a?(Hash)

      ref = safe_dig(e, "valueFrom", "secretKeyRef")
      next unless ref.is_a?(Hash)

      sname = non_empty_str(ref["name"])
      skey = non_empty_str(ref["key"])
      next unless sname && skey && !sname.start_with?("default-token-")

      if ref["optional"] == true
        optional_seen << sname
      else
        refs[sname][:keys] << skey
      end
    end

    safe_array(safe_dig(props, "volumeMounts", "secret")).each do |s|
      next unless s.is_a?(Hash)

      sname = non_empty_str(s["secretName"])
      next unless sname && !sname.start_with?("default-token-")

      if s["items"].is_a?(Array) && !s["items"].empty?
        valid_keys = s["items"].filter_map { |i| non_empty_str(i["key"]) if i.is_a?(Hash) }
        refs[sname][:keys].concat(valid_keys) unless valid_keys.empty?
      else
        refs[sname][:whole] = true
      end
    end

    safe_array(props["volumes"]).each do |v|
      next unless v.is_a?(Hash) && v["type"] == "secret"

      sname = non_empty_str(v["secretName"])
      next unless sname && !sname.start_with?("default-token-")

      if v["items"].is_a?(Array) && !v["items"].empty?
        valid_keys = v["items"].filter_map { |i| non_empty_str(i["key"]) if i.is_a?(Hash) }
        refs[sname][:keys].concat(valid_keys) unless valid_keys.empty?
      else
        refs[sname][:whole] = true
      end
    end
  end

  safe_array(comp["traits"]).each do |t|
    next unless t.is_a?(Hash) && t["properties"].is_a?(Hash)

    tprops = t["properties"]
    case t["type"]
    when "storage"
      safe_array(tprops["secret"]).each do |s|
        next unless s.is_a?(Hash)

        sname = non_empty_str(s["name"])
        next unless sname && !sname.start_with?("default-token-")

        keys = []
        if (mte = s["mountToEnv"]).is_a?(Hash)
          k = non_empty_str(mte["secretKey"])
          keys << k if k
        end
        safe_array(s["mountToEnvs"]).each do |m|
          next unless m.is_a?(Hash)

          k = non_empty_str(m["secretKey"])
          keys << k if k
        end
        if s["items"].is_a?(Array) && !s["items"].empty?
          keys.concat(s["items"].filter_map { |i| non_empty_str(i["key"]) if i.is_a?(Hash) })
          refs[sname][:keys].concat(keys) unless keys.empty?
        elsif non_empty_str(s["mountPath"])
          refs[sname][:whole] = true
        elsif !keys.empty?
          refs[sname][:keys].concat(keys)
        else
          refs[sname][:whole] = true
        end
      end
    when "volumes"
      safe_array(tprops["volumes"]).each do |v|
        next unless v.is_a?(Hash) && v["type"] == "secret"

        sname = non_empty_str(v["secretName"])
        next unless sname && !sname.start_with?("default-token-")

        if v["items"].is_a?(Array) && !v["items"].empty?
          valid_keys = v["items"].filter_map { |i| non_empty_str(i["key"]) if i.is_a?(Hash) }
          refs[sname][:keys].concat(valid_keys) unless valid_keys.empty?
        else
          refs[sname][:whole] = true
        end
      end
    when "init-container", "sidecar"
      safe_array(tprops["env"]).each do |e|
        next unless e.is_a?(Hash)

        ref = safe_dig(e, "valueFrom", "secretKeyRef")
        next unless ref.is_a?(Hash)

        sname = non_empty_str(ref["name"])
        skey = non_empty_str(ref["key"])
        next unless sname && skey && !sname.start_with?("default-token-")

        if ref["optional"] == true
          optional_seen << sname
        else
          refs[sname][:keys] << skey
        end
      end
    end
  end
end

def collect_secret_refs(apps, companions)
  refs = Hash.new { |h, k| h[k] = { keys: [], whole: false, pull: false } }
  optional_seen = Set.new

  apps.each do |app|
    safe_array(safe_dig(app, "spec", "components")).each do |comp|
      collect_component_secret_refs(comp, refs, optional_seen)
    end
    safe_array(safe_dig(app, "spec", "policies")).each do |pol|
      next unless pol.is_a?(Hash) && pol["type"] == "override" && pol["properties"].is_a?(Hash)

      safe_array(pol["properties"]["components"]).each do |oc|
        collect_component_secret_refs(oc, refs, optional_seen)
      end
    end
  end

  $gateway_secret_refs.each do |sname|
    refs[sname][:whole] = true unless sname.start_with?("default-token-")
  end

  companions.select { |r| r["kind"] == "ServiceAccount" }.each do |sa|
    safe_array(sa["imagePullSecrets"]).each do |s|
      next unless s.is_a?(Hash)

      sname = non_empty_str(s["name"])
      refs[sname][:pull] = true if sname && !sname.start_with?("default-token-")
    end
  end

  refs.each_value { |v| v[:keys].uniq! }
  [refs, (optional_seen - refs.keys).sort]
end

SECRET_ID_MAX = 255

def secret_tuple_digest(parts, attempt = 0)
  payload = attempt.zero? ? ["prod", APP, parts] : ["prod", APP, parts, attempt]
  serialized =
    begin
      JSON.dump(payload)
    rescue EncodingError, JSON::GeneratorError
      items = Array(parts)
      [
        "\x00BIN\x00".b,
        APP.bytesize,
        APP.b,
        items.size,
        *items.flat_map { |s| b = s.to_s.b; [b.bytesize, b] },
        attempt
      ].map { |x| x.is_a?(Integer) ? [x].pack("Q>") : x }.join
    end
  Digest::SHA256.hexdigest(serialized)
end

def secret_id_for(parts, taken)
  clean_parts = Array(parts).map do |p|
    s = p.to_s
    ascii_src = if s.encoding.ascii_compatible?
                  s.valid_encoding? ? s : s.b
                else
                  s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
                end
    ascii_src.gsub(/[^A-Za-z0-9_-]/, "-").encode(Encoding::UTF_8)
  end
  body = clean_parts.join("-")
  prefix = "prod-#{APP}_"
  base_id = "#{prefix}#{body}"

  id = base_id
  if body.empty? || taken.include?(id) || id.length > SECRET_ID_MAX
    stem = body.empty? ? "#{prefix}secret" : base_id
    attempt = 0
    loop do
      suffix = "-#{secret_tuple_digest(parts, attempt)[0, 8]}"
      id = "#{stem[0, SECRET_ID_MAX - suffix.length]}#{suffix}"
      break unless taken.include?(id)

      attempt += 1
    end
  end

  taken << id
  id
end

# ---------------------------------------------------------------------------
# Ingress を当てる Service を選ぶ
# ---------------------------------------------------------------------------

def collect_web_candidates(apps, dev_service_ports)
  candidates = []

  apps.each do |app|
    safe_array(safe_dig(app, "spec", "components")).each do |comp|
      next unless comp.is_a?(Hash)

      cname = non_empty_str(comp["name"])
      next unless cname

      props = comp["properties"].is_a?(Hash) ? comp["properties"] : {}
      ports = []

      if %w[webservice statefulset].include?(comp["type"])
        safe_array(props["ports"]).each do |p|
          next unless p.is_a?(Hash) && p["expose"] == true

          pnum = valid_port_int(p["port"])
          proto = p["protocol"].to_s.upcase
          if pnum && (proto.empty? || proto == "TCP")
            ports << { "port" => pnum, "name" => non_empty_str(p["name"]), "protocol" => "TCP" }
          end
        end
      end

      safe_array(comp["traits"]).each do |t|
        next unless t.is_a?(Hash) && t["type"] == "expose" && t["properties"].is_a?(Hash)

        tprops = t["properties"]
        next if tprops["type"] == "ExternalName"

        if tprops["ports"].is_a?(Array) && !tprops["ports"].empty?
          tprops["ports"].each do |p|
            next unless p.is_a?(Hash)

            pnum = valid_port_int(p["port"])
            proto = p["protocol"].to_s.upcase
            if pnum && (proto.empty? || proto == "TCP")
              ports << { "port" => pnum, "name" => non_empty_str(p["name"]), "protocol" => "TCP" }
            end
          end
        elsif tprops["port"].is_a?(Array)
          tprops["port"].each do |p|
            pnum = valid_port_int(p)
            ports << { "port" => pnum, "name" => nil, "protocol" => "TCP" } if pnum
          end
        end
      end

      candidates << { "name" => cname, "ports" => ports } unless ports.empty?
    end
  end

  $gateway_existing_services.each do |svc_name, gw_ports|
    if dev_service_ports.key?(svc_name)
      candidates << { "name" => svc_name, "ports" => dev_service_ports[svc_name] }
    elsif !gw_ports.empty?
      candidates << { "name" => svc_name, "ports" => gw_ports.map { |p| { "port" => p, "name" => nil, "protocol" => "TCP" } } }
    end
  end

  candidates
end

def pick_web_service(candidates)
  scored = candidates.filter_map do |cand|
    svc_name = non_empty_str(cand["name"])
    next nil unless svc_name

    ports = safe_array(cand["ports"]).select do |p|
      p.is_a?(Hash) && valid_port_int(p["port"]) && (p["protocol"].nil? || p["protocol"].to_s.empty? || p["protocol"].to_s.upcase == "TCP")
    end
    gw_pref = $gateway_preferred_ports[svc_name]
    port = ports.find { |p| gw_pref.include?(valid_port_int(p["port"])) } ||
           ports.find { |p| p["name"] == "http" } ||
           ports.find { |p| valid_port_int(p["port"]) == 80 } ||
           ports.find { |p| valid_port_int(p["port"]) == 3000 } ||
           ports.first
    next nil unless port

    port_num = valid_port_int(port["port"])
    score = if gw_pref.include?(port_num) then -1
            elsif port["name"] == "http" then 0
            elsif port_num == 80 then 1
            elsif port_num == 3000 then 2
            else 3
            end
    [score, svc_name, port_num]
  end

  scored.min_by { |s| [s[0], s[1]] }
end

def external_secret_for(name, info, taken, notes)
  base = {
    "apiVersion" => "external-secrets.io/v1",
    "kind" => "ExternalSecret",
    "metadata" => {
      "name" => name,
      "annotations" => {
        "config.kubernetes.io/depends-on" => ESO_DEPENDS_ON
      }
    },
    "spec" => {
      "refreshInterval" => "1h",
      "secretStoreRef" => { "name" => "gcp-secret-store", "kind" => "ClusterSecretStore" },
      "target" => { "name" => name, "creationPolicy" => "Owner" }
    }
  }
  spec = base["spec"]

  if info[:pull]
    id = secret_id_for([name], taken)
    spec["target"]["template"] = {
      "type" => "kubernetes.io/dockerconfigjson",
      "data" => { ".dockerconfigjson" => "{{ .dockerconfig | toString }}" }
    }
    spec["data"] = [{ "secretKey" => "dockerconfig", "remoteRef" => { "key" => id } }]
    notes << "  - `#{id}`（Secret `#{name}`: レジストリ認証。docker の config.json の中身をそのまま）"
    if info[:whole] || info[:keys].any?
      notes << "    - NOTE: `#{name}` はイメージ取得以外にも参照されています。dockerconfigjson 型として作ります。"
    end
  elsif info[:whole] || info[:keys].empty?
    id = secret_id_for([name], taken)
    spec["dataFrom"] = [{ "extract" => { "key" => id } }]
    notes << "  - `#{id}`（Secret `#{name}` を丸ごと。キーと値の JSON オブジェクトで登録）"
  else
    spec["data"] = info[:keys].map do |key|
      id = secret_id_for([name, key], taken)
      notes << "  - `#{id}`（Secret `#{name}` のキー `#{key}`）"
      { "secretKey" => key, "remoteRef" => { "key" => id } }
    end
  end

  yaml_doc(base)
end

# ---------------------------------------------------------------------------
# 同一 Namespace の dev FQDN を本番向け短縮名に書き換える
# ---------------------------------------------------------------------------

DNS_LABEL_PART = "[a-z0-9](?:[-a-z0-9]{0,61}[a-z0-9])?"
SVC_PREFIX_RE = "(#{DNS_LABEL_PART}(?:\\.#{DNS_LABEL_PART})?)"
SVC_SUFFIX_RE = "\\.svc(?:\\.cluster\\.local)?\\.?"

def build_host_rewrite_regex(source_ns)
  clean_source = source_ns.to_s
  return nil if clean_source.empty?

  /(?:\A|(?<=:\/\/)|(?<![A-Za-z0-9._\/\\-]))#{SVC_PREFIX_RE}\.#{Regexp.escape(clean_source)}#{SVC_SUFFIX_RE}(?![A-Za-z0-9._-])/
end

def rewrite_host_string(str, pattern, rewritten)
  return str unless pattern && str.is_a?(String)

  str.gsub(pattern) do
    full = Regexp.last_match(0)
    svc = Regexp.last_match(1)
    rewritten << [full, svc]
    svc
  end
end

def rewrite_argv!(arr, pattern, rewritten)
  return unless arr.is_a?(Array)

  arr.map! { |item| item.is_a?(String) ? rewrite_host_string(item, pattern, rewritten) : item }
end

def rewrite_env_array!(arr, pattern, rewritten)
  return unless arr.is_a?(Array)

  arr.each do |e|
    next unless e.is_a?(Hash) && e["value"].is_a?(String)

    e["value"] = rewrite_host_string(e["value"], pattern, rewritten)
  end
end

def rewrite_component_hosts!(comp, pattern, rewritten)
  return unless comp.is_a?(Hash)

  if (props = comp["properties"]).is_a?(Hash)
    rewrite_env_array!(props["env"], pattern, rewritten)
    rewrite_argv!(props["cmd"], pattern, rewritten)
    rewrite_argv!(props["args"], pattern, rewritten)
  end

  safe_array(comp["traits"]).each do |t|
    next unless t.is_a?(Hash) && t["properties"].is_a?(Hash)

    tp = t["properties"]
    case t["type"]
    when "env"
      tp["env"] = tp["env"].transform_values { |v| v.is_a?(String) ? rewrite_host_string(v, pattern, rewritten) : v } if tp["env"].is_a?(Hash)
      safe_array(tp["containers"]).each do |c|
        c["env"] = c["env"].transform_values { |v| v.is_a?(String) ? rewrite_host_string(v, pattern, rewritten) : v } if c.is_a?(Hash) && c["env"].is_a?(Hash)
      end
    when "command"
      %w[command args addArgs delArgs].each { |f| rewrite_argv!(tp[f], pattern, rewritten) }
      safe_array(tp["containers"]).each do |c|
        next unless c.is_a?(Hash)

        %w[command args addArgs delArgs].each { |f| rewrite_argv!(c[f], pattern, rewritten) }
      end
    when "init-container", "sidecar"
      rewrite_env_array!(tp["env"], pattern, rewritten)
      rewrite_argv!(tp["cmd"], pattern, rewritten)
      rewrite_argv!(tp["args"], pattern, rewritten)
    when "storage"
      safe_array(tp["configMap"]).each do |cm|
        next unless cm.is_a?(Hash) && cm["data"].is_a?(Hash)

        cm["data"] = cm["data"].transform_values { |v| v.is_a?(String) ? rewrite_host_string(v, pattern, rewritten) : v }
      end
    end
  end
end

def rewrite_hosts(resources, source_ns, rewritten)
  pattern = build_host_rewrite_regex(source_ns)
  return resources unless pattern

  resources.each do |r|
    next unless r.is_a?(Hash)

    if r["kind"] == "ConfigMap" && r["data"].is_a?(Hash)
      r["data"] = r["data"].transform_values { |v| v.is_a?(String) ? rewrite_host_string(v, pattern, rewritten) : v }
    elsif r["kind"] == "Application"
      safe_array(safe_dig(r, "spec", "components")).each { |c| rewrite_component_hosts!(c, pattern, rewritten) }
      safe_array(safe_dig(r, "spec", "policies")).each do |pol|
        next unless pol.is_a?(Hash) && pol["type"] == "override" && pol["properties"].is_a?(Hash)

        safe_array(pol["properties"]["components"]).each { |oc| rewrite_component_hosts!(oc, pattern, rewritten) }
      end
    end
  end
  resources
end

def statefulset_pvc_names(items)
  items.select { |i| i.is_a?(Hash) && i["kind"] == "StatefulSet" }.flat_map do |sts|
    sts_name = non_empty_str(safe_dig(sts, "metadata", "name"))
    next [] unless sts_name

    safe_array(safe_dig(sts, "spec", "volumeClaimTemplates")).filter_map do |t|
      tpl_name = non_empty_str(safe_dig(t, "metadata", "name"))
      /\A#{Regexp.escape("#{tpl_name}-#{sts_name}")}-\d+\z/ if tpl_name
    end
  end
end

# ---------------------------------------------------------------------------
# Trait / Policy 操作ヘルパー（RWO 判定・scaler・Recreate・Spread・apply-once）
# ---------------------------------------------------------------------------

def component_has_rwo_pvc?(comp, dev_pvc_rwo, companion_rwo_pvcs)
  props = comp["properties"].is_a?(Hash) ? comp["properties"] : {}
  safe_array(safe_dig(props, "volumeMounts", "pvc")).each do |p|
    cname = p.is_a?(Hash) ? non_empty_str(p["claimName"]) : nil
    return true if cname && (dev_pvc_rwo[cname] || companion_rwo_pvcs.include?(cname))
  end
  safe_array(props["volumes"]).each do |v|
    next unless v.is_a?(Hash) && v["type"] == "pvc"

    cname = non_empty_str(v["claimName"])
    return true if cname && (dev_pvc_rwo[cname] || companion_rwo_pvcs.include?(cname))
  end

  safe_array(comp["traits"]).each do |t|
    next unless t.is_a?(Hash) && t["properties"].is_a?(Hash)

    tp = t["properties"]
    case t["type"]
    when "storage"
      safe_array(tp["pvc"]).each do |pvc|
        next unless pvc.is_a?(Hash)

        pname = non_empty_str(pvc["name"])
        if pvc["mountOnly"] == true
          return true if pname && (dev_pvc_rwo[pname] || companion_rwo_pvcs.include?(pname))
          return true if pvc["accessModes"].is_a?(Array) && (pvc["accessModes"] & RWO_ACCESS_MODES).any?
        else
          # addons/kubevela/base/definitions/storage.yaml:275 の既定 accessModes は ["ReadWriteOnce"]
          modes = pvc["accessModes"].is_a?(Array) && !pvc["accessModes"].empty? ? pvc["accessModes"] : ["ReadWriteOnce"]
          return true if (modes & RWO_ACCESS_MODES).any?
        end
      end
    when "pvc"
      modes = tp["accessModes"].is_a?(Array) && !tp["accessModes"].empty? ? tp["accessModes"] : ["ReadWriteOnce"]
      return true if (modes & RWO_ACCESS_MODES).any?
    when "volumes"
      safe_array(tp["volumes"]).each do |v|
        next unless v.is_a?(Hash) && v["type"] == "pvc"

        cname = non_empty_str(v["claimName"])
        return true if cname && (dev_pvc_rwo[cname] || companion_rwo_pvcs.include?(cname))
      end
    end
  end

  false
end

def upsert_trait!(comp, type, properties)
  comp["traits"] ||= []
  existing = comp["traits"].find { |t| t.is_a?(Hash) && t["type"] == type }
  if existing
    existing["properties"] = properties
  else
    comp["traits"] << { "type" => type, "properties" => properties }
  end
end

def remove_traits!(comp, types)
  return [] unless comp["traits"].is_a?(Array)

  removed = []
  comp["traits"].reject! do |t|
    if t.is_a?(Hash) && types.include?(t["type"])
      removed << t
      true
    else
      false
    end
  end
  comp.delete("traits") if comp["traits"].empty?
  removed
end

def ensure_hostname_spread_trait!(comp, app_name, comp_name)
  comp["traits"] ||= []
  existing = comp["traits"].find { |t| t.is_a?(Hash) && t["type"] == "topologyspreadconstraints" }
  new_constraint = {
    "maxSkew" => 1,
    "topologyKey" => "kubernetes.io/hostname",
    "whenUnsatisfiable" => "ScheduleAnyway",
    "labelSelector" => {
      "matchLabels" => {
        "app.oam.dev/name" => app_name,
        "app.oam.dev/component" => comp_name
      }
    }
  }
  if existing
    existing["properties"] ||= {}
    constraints = existing["properties"]["constraints"].is_a?(Array) ? existing["properties"]["constraints"] : []
    return if constraints.any? { |c| c.is_a?(Hash) && c["topologyKey"] == "kubernetes.io/hostname" }

    existing["properties"]["constraints"] = constraints + [new_constraint]
  else
    comp["traits"] << {
      "type" => "topologyspreadconstraints",
      "properties" => {
        "constraints" => [new_constraint]
      }
    }
  end
end

def apply_once_covers_replicas?(app, comp_names)
  safe_array(safe_dig(app, "spec", "policies")).any? do |pol|
    next false unless pol.is_a?(Hash) && pol["type"] == "apply-once" && pol["name"] != "hpa-replicas-apply-once"
    next false unless safe_dig(pol, "properties", "enable") == true

    rules = safe_array(safe_dig(pol, "properties", "rules"))
    comp_names.all? do |cn|
      rules.any? do |r|
        next false unless r.is_a?(Hash)

        strat = r["strategy"].is_a?(Hash) ? r["strategy"] : {}
        affect = strat["affect"]
        next false unless affect.nil? || affect == "" || affect == "always"

        paths = safe_array(strat["path"])
        next false unless paths.include?("spec.replicas") || paths.include?("*")

        sel = r["selector"].is_a?(Hash) ? r["selector"] : {}
        next false unless %w[oamTypes traitTypes resourceNames componentTypes].all? do |k|
          sel[k].nil? || (sel[k].is_a?(Array) && sel[k].empty?)
        end
        next false unless sel["componentNames"].nil? || sel["componentNames"].is_a?(Array)
        next false unless sel["resourceTypes"].nil? || sel["resourceTypes"].is_a?(Array)

        cnames = safe_array(sel["componentNames"])
        rtypes = safe_array(sel["resourceTypes"])
        (cnames.empty? || cnames.include?(cn)) && (rtypes.empty? || rtypes.include?("Deployment"))
      end
    end
  end
end

def upsert_hpa_apply_once_policy!(app, scaled_comp_names)
  return if scaled_comp_names.empty?
  return if apply_once_covers_replicas?(app, scaled_comp_names)

  spec = app["spec"]
  spec["policies"] ||= []
  policy_obj = {
    "name" => "hpa-replicas-apply-once",
    "type" => "apply-once",
    "properties" => {
      "enable" => true,
      "rules" => [
        {
          "selector" => {
            "componentNames" => scaled_comp_names.sort,
            "resourceTypes" => ["Deployment"]
          },
          "strategy" => {
            "affect" => "always",
            "path" => ["spec.replicas"]
          }
        }
      ]
    }
  }
  idx = spec["policies"].index { |p| p.is_a?(Hash) && p["name"] == "hpa-replicas-apply-once" }
  if idx
    spec["policies"][idx] = policy_obj
  else
    spec["policies"] << policy_obj
  end
end

def component_scaler_replicas(comp)
  t = safe_array(comp["traits"]).find { |x| x.is_a?(Hash) && x["type"] == "scaler" }
  rep = safe_dig(t, "properties", "replicas") if t
  rep.is_a?(Integer) ? rep : 1
end

def component_missing_cpu_request?(comp)
  props = comp["properties"].is_a?(Hash) ? comp["properties"] : {}
  res_trait = safe_array(comp["traits"]).find { |t| t.is_a?(Hash) && t["type"] == "resource" }
  res_props = res_trait.is_a?(Hash) && res_trait["properties"].is_a?(Hash) ? res_trait["properties"] : {}

  has_mem = !props["memory"].nil? ||
            !safe_dig(props, "limit", "memory").nil? ||
            !res_props["memory"].nil? ||
            !safe_dig(res_props, "requests", "memory").nil? ||
            !safe_dig(res_props, "limits", "memory").nil?
  has_cpu = !props["cpu"].nil? ||
            !safe_dig(props, "limit", "cpu").nil? ||
            !res_props["cpu"].nil? ||
            !safe_dig(res_props, "requests", "cpu").nil? ||
            !safe_dig(res_props, "limits", "cpu").nil?
  has_mem && !has_cpu
end

def velaux_sync_yaml
  target_payload = JSON.generate({
    "createTime" => VELAUX_SYNC_TIMESTAMP,
    "updateTime" => VELAUX_SYNC_TIMESTAMP,
    "name" => "local-prod-#{APP}",
    "alias" => "prod-#{APP}",
    "project" => "production",
    "description" => "GitOps prod target (Config Sync managed)",
    "cluster" => {
      "clusterName" => "local",
      "namespace" => "prod-#{APP}"
    }
  })
  env_payload = JSON.generate({
    "createTime" => VELAUX_SYNC_TIMESTAMP,
    "updateTime" => VELAUX_SYNC_TIMESTAMP,
    "name" => "prod-#{APP}",
    "alias" => "prod-#{APP}",
    "description" => "GitOps prod environment (Config Sync managed)",
    "project" => "production",
    "namespace" => "prod-#{APP}",
    "targets" => ["local-prod-#{APP}"]
  })

  target_cm = {
    "apiVersion" => "v1",
    "kind" => "ConfigMap",
    "metadata" => {
      "name" => "tg-local-prod-#{APP}",
      "namespace" => "velaux-store",
      "annotations" => {
        "config.kubernetes.io/depends-on" => "/Namespace/velaux-store"
      },
      "labels" => {
        "name" => "local-prod-#{APP}",
        "primaryKey" => "local-prod-#{APP}",
        "project" => "production",
        "table" => "vela_target"
      }
    },
    "binaryData" => {
      "data" => [target_payload].pack("m0")
    }
  }

  env_cm = {
    "apiVersion" => "v1",
    "kind" => "ConfigMap",
    "metadata" => {
      "name" => "ev-prod-#{APP}",
      "namespace" => "velaux-store",
      "annotations" => {
        "config.kubernetes.io/depends-on" => "/Namespace/velaux-store"
      },
      "labels" => {
        "name" => "prod-#{APP}",
        "namespace" => "prod-#{APP}",
        "primaryKey" => "prod-#{APP}",
        "project" => "production",
        "table" => "vela_env"
      }
    },
    "binaryData" => {
      "data" => [env_payload].pack("m0")
    }
  }

  header = <<~YAML
    # VelaUX の Production (GitOps Read-Only) プロジェクトへ prod-#{APP} を事前登録する ConfigMap。
    # CR2UX が Config Sync 管理下の Application を検出した際、prod-#{APP} への書込みを一切行わず
    # 状態・トポロジ・Pod・ログ・イベントを VelaUX UI 上で読取専用可視化する。
    # 再昇格のたびに上書きされる（固定タイムスタンプのため差分は出ない）。
  YAML
  header + [yaml_doc(target_cm), yaml_doc(env_cm)].join("---\n")
end

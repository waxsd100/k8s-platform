# =============================================================================
# Cloudflare Access (Zero Trust) — VelaUX・Headlamp・Backrest の保護
#
# VelaUX は最小権限 RBAC と Admission 制御で Dev 環境に制限しているが、管理 UI（VelaUX・Headlamp・Backrest）の
# 不正アクセスは開発ワークロードの改ざんや状態・バックアップ閲覧に繋がるため、Access による認証は必須。
# ダッシュボードでの手作業に頼らず、ここで宣言的に定義する。
#
# 有効化の条件:
#   - var.cloudflare_account_id が設定されている
#   - var.platform_admin_emails が1件以上
#   - var.cloudflare_access_team_name が設定されている
#   - Secret Manager の cloudflare-api-token に版が登録済み
#     （必要な権限: Access: Apps and Policies Read/Write、Zero Trust Edit または Access: Service Tokens Write）
# いずれかが欠けている場合、このファイルのリソースは作られない。
# =============================================================================

locals {
  cloudflare_access_enabled = (
    local.cloudflare_enabled &&
    length(var.platform_admin_emails) > 0 &&
    var.cloudflare_access_team_name != ""
  )

  # IdP が 1 つに決まっているときだけ、選択画面を挟まずに直接認証へ飛ばす
  access_allowed_idps     = length(var.cloudflare_access_allowed_idps) > 0 ? var.cloudflare_access_allowed_idps : null
  access_auto_redirect    = length(var.cloudflare_access_allowed_idps) == 1
  access_session_duration = "24h"

  # プラットフォーム管理 UI 3 種（Access App・Tunnel Ingress・DNS レコードの正規定義）
  platform_admin_ui_order = ["velaux", "dashboard", "backup"]
  platform_admin_uis = {
    velaux = {
      display_name = "VelaUX"
      hostname     = var.velaux_hostname
      service      = "http://velaux-server.vela-system.svc.cluster.local:8000"
      dns_comment  = "Managed by Terraform: VelaUX control plane UI"
    }
    dashboard = {
      display_name = "Headlamp"
      hostname     = var.dashboard_hostname
      service      = "http://headlamp.headlamp.svc.cluster.local:80"
      dns_comment  = "Managed by Terraform: Headlamp dashboard"
    }
    backup = {
      display_name = "Backrest"
      hostname     = var.backup_hostname
      service      = "http://backrest.infra.svc.cluster.local:9898"
      dns_comment  = "Managed by Terraform: Backrest backup UI"
    }
  }

  # Dev 自動デプロイ（VelaUX Webhook 通知）を有効にするアプリの一覧（target_app 単位で集約）
  velaux_webhook_apps = toset([
    for k, v in var.app_build_triggers : coalesce(v.target_app, k)
    if length(v.auto_deploy_components) > 0
  ])

  velaux_webhook_access_enabled = (
    local.cloudflare_access_enabled &&
    length(local.velaux_webhook_apps) > 0
  )

  # Cloudflare Access で保護するアプリ（管理 UI 等の認証を Cloudflare Access に委譲するアプリ）
  protected_apps = local.cloudflare_access_enabled ? var.access_protected_apps : {}

  protected_app_custom_policies = {
    for k, v in local.protected_apps : k => v
    if length(v.allowed_emails) > 0
  }

  # 1 アプリ定義から本番（hostname 省略時は <key>.<apps_domain>）と、
  # protect_dev = true 時は Dev（dev-<key>.<apps_domain>）を独立した Access Application として展開する。
  protected_app_targets = merge(
    {},
    [
      for k, v in local.protected_apps : merge(
        {
          (k) = {
            app_key        = k
            display_name   = coalesce(v.name, k)
            hostname       = coalesce(v.hostname, "${k}.${var.apps_domain}")
            bypass_paths   = v.bypass_paths
            allowed_emails = v.allowed_emails
          }
        },
        v.protect_dev ? {
          ("${k}-dev") = {
            app_key        = k
            display_name   = "${coalesce(v.name, k)} (Dev)"
            hostname       = "dev-${k}.${var.apps_domain}"
            bypass_paths   = v.bypass_paths
            allowed_emails = v.allowed_emails
          }
        } : {}
      )
    ]...
  )

  protected_app_hostnames_valid = (
    length(values(local.protected_app_targets)) == length(distinct([for t in values(local.protected_app_targets) : t.hostname])) &&
    alltrue([
      for t in values(local.protected_app_targets) :
      !contains([for ui in values(local.platform_admin_uis) : ui.hostname], t.hostname)
    ])
  )

  protected_app_bypass_entries = merge(
    {},
    [
      for target_key, t in local.protected_app_targets : {
        for p in t.bypass_paths : "${target_key}:${p}" => {
          target_key   = target_key
          display_name = t.display_name
          hostname     = t.hostname
          path         = p
        }
      }
    ]...
  )
}

# アクセスを許可する管理者を列挙するポリシー
resource "cloudflare_zero_trust_access_policy" "platform_admins" {
  count = local.cloudflare_access_enabled ? 1 : 0

  account_id = var.cloudflare_account_id
  name       = "platform-admins"
  decision   = "allow"

  include = [
    for email in var.platform_admin_emails : {
      email = {
        email = email
      }
    }
  ]

  # NOTE: 端末条件（WARP 接続必須など）を足す場合は require ルールを追加する。
  #       デバイスポスチャの ID はダッシュボード側で作成したものを参照する必要があるため、
  #       ここでは入口をメールアドレスの許可リストに限定するところまでを定義する。
  session_duration = local.access_session_duration
}

# プラットフォーム管理 UI（VelaUX / Headlamp / Backrest）の Access Application
resource "cloudflare_zero_trust_access_application" "platform_ui" {
  for_each = local.cloudflare_access_enabled ? local.platform_admin_uis : {}

  account_id = var.cloudflare_account_id
  name       = each.value.display_name
  type       = "self_hosted"

  destinations = [{
    type = "public"
    uri  = each.value.hostname
  }]

  allowed_idps               = local.access_allowed_idps
  auto_redirect_to_identity  = local.access_auto_redirect
  session_duration           = local.access_session_duration
  http_only_cookie_attribute = true
  same_site_cookie_attribute = "strict"

  policies = [{
    id         = cloudflare_zero_trust_access_policy.platform_admins[0].id
    precedence = 1
  }]
}

moved {
  from = cloudflare_zero_trust_access_application.velaux[0]
  to   = cloudflare_zero_trust_access_application.platform_ui["velaux"]
}

moved {
  from = cloudflare_zero_trust_access_application.dashboard[0]
  to   = cloudflare_zero_trust_access_application.platform_ui["dashboard"]
}

moved {
  from = cloudflare_zero_trust_access_application.backup[0]
  to   = cloudflare_zero_trust_access_application.platform_ui["backup"]
}

# Cloud Build（アプリ専用ビルダー SA）が VelaUX の Webhook エンドポイント（/api/v1/webhook/*）だけを
# 呼び出すための専用 Service Token。ルートの VelaUX UI（vela.wax100.io）のポリシーには含めないため、
# 仮にこのトークンが漏洩しても VelaUX UI や管理 API へは到達できない。無期限（forever）を避け 1 年（8760h）とする。
resource "cloudflare_zero_trust_access_service_token" "cloudbuild_velaux_webhook" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  account_id = var.cloudflare_account_id
  name       = "cloudbuild-velaux-webhook"
  duration   = "8760h"

  lifecycle {
    create_before_destroy = true
  }
}

resource "cloudflare_zero_trust_access_policy" "cloudbuild_velaux_webhook" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  account_id = var.cloudflare_account_id
  name       = "cloudbuild-velaux-webhook"
  decision   = "non_identity"

  include = [{
    service_token = {
      token_id = cloudflare_zero_trust_access_service_token.cloudbuild_velaux_webhook[0].id
    }
  }]
}

resource "cloudflare_zero_trust_access_application" "velaux_webhook" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  account_id = var.cloudflare_account_id
  name       = "VelaUX Webhook"
  type       = "self_hosted"

  destinations = [{
    type = "public"
    uri  = "${var.velaux_hostname}/api/v1/webhook/*"
  }]

  # 認証失敗時にログイン HTML への 302 ではなく 401 を返し、Cloud Build ログで原因を明確にする
  service_auth_401_redirect = true
  session_duration          = local.access_session_duration

  policies = [{
    id         = cloudflare_zero_trust_access_policy.cloudbuild_velaux_webhook[0].id
    precedence = 1
  }]
}

# -----------------------------------------------------------------------------
# 汎用アプリ向け Cloudflare Access 保護（var.access_protected_apps）
# -----------------------------------------------------------------------------

# アプリ固有の許可メールリストが指定された場合のみ個別ポリシーを作る（未指定は platform_admins を共有）。
resource "cloudflare_zero_trust_access_policy" "protected_app_admins" {
  for_each = local.protected_app_custom_policies

  account_id = var.cloudflare_account_id
  name       = "${each.key}-admins"
  decision   = "allow"

  include = [
    for email in each.value.allowed_emails : {
      email = {
        email = email
      }
    }
  ]

  session_duration = local.access_session_duration
}

# Webhook / PubSubHubbub 等の外部コールバック用パスをエッジで Bypass するための共通ポリシー。
# cloudflared トンネル側では bypass_paths に一致するパス（完全一致 ^/path$ または前方一致 ^/path/[A-Za-z0-9/_-]*$）のみを
# Access 検証対象外とし、それ以外の全パスは各ターゲット固有の AUD で JWT 検証を強制する。
resource "cloudflare_zero_trust_access_policy" "public_bypass" {
  count = local.cloudflare_access_enabled && length(local.protected_app_bypass_entries) > 0 ? 1 : 0

  account_id = var.cloudflare_account_id
  name       = "public-webhook-bypass"
  decision   = "bypass"

  include = [{
    everyone = {}
  }]
}

resource "cloudflare_zero_trust_access_application" "protected_apps" {
  for_each = local.protected_app_targets

  lifecycle {
    precondition {
      condition     = local.protected_app_hostnames_valid
      error_message = "access_protected_apps の展開後ホスト名に重複、またはプラットフォーム予約ホスト名（velaux_hostname / dashboard_hostname / backup_hostname）との衝突があります。"
    }
  }

  account_id = var.cloudflare_account_id
  name       = each.value.display_name
  type       = "self_hosted"

  destinations = [{
    type = "public"
    uri  = each.value.hostname
  }]

  allowed_idps               = local.access_allowed_idps
  auto_redirect_to_identity  = local.access_auto_redirect
  session_duration           = local.access_session_duration
  http_only_cookie_attribute = true
  same_site_cookie_attribute = "strict"

  policies = [{
    id = (
      length(each.value.allowed_emails) > 0
      ? cloudflare_zero_trust_access_policy.protected_app_admins[each.value.app_key].id
      : cloudflare_zero_trust_access_policy.platform_admins[0].id
    )
    precedence = 1
  }]
}

resource "cloudflare_zero_trust_access_application" "protected_app_bypass" {
  for_each = local.protected_app_bypass_entries

  account_id           = var.cloudflare_account_id
  name                 = "${each.value.display_name} Public Bypass (${each.value.path})"
  type                 = "self_hosted"
  app_launcher_visible = false

  destinations = [{
    type = "public"
    uri  = "${each.value.hostname}${each.value.path}"
  }]

  policies = [{
    id         = cloudflare_zero_trust_access_policy.public_bypass[0].id
    precedence = 1
  }]
}

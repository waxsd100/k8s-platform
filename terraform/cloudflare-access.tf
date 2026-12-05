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

  # Dev 自動デプロイ（VelaUX Webhook 通知）を有効にするアプリの一覧
  velaux_webhook_apps = {
    for k, v in var.app_build_triggers : k => v
    if length(v.auto_deploy_components) > 0
  }

  velaux_webhook_access_enabled = (
    local.cloudflare_access_enabled &&
    length(local.velaux_webhook_apps) > 0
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
  session_duration = "24h"
}

resource "cloudflare_zero_trust_access_application" "velaux" {
  count = local.cloudflare_access_enabled ? 1 : 0

  account_id = var.cloudflare_account_id
  name       = "VelaUX"
  type       = "self_hosted"

  destinations = [{
    type = "public"
    uri  = var.velaux_hostname
  }]

  # IdP が 1 つに決まっているときだけ、選択画面を挟まずに直接認証へ飛ばす
  allowed_idps              = length(var.cloudflare_access_allowed_idps) > 0 ? var.cloudflare_access_allowed_idps : null
  auto_redirect_to_identity = length(var.cloudflare_access_allowed_idps) == 1
  session_duration          = "24h"

  policies = [{
    id         = cloudflare_zero_trust_access_policy.platform_admins[0].id
    precedence = 1
  }]
}

# Cloud Build（app-builder-sa）が VelaUX の Webhook エンドポイント（/api/v1/webhook/*）だけを
# 呼び出すための専用 Service Token。ルートの VelaUX UI（vela.wax100.io）のポリシーには含めないため、
# 仮にこのトークンが漏洩しても VelaUX UI や管理 API へは到達できない。
resource "cloudflare_zero_trust_access_service_token" "cloudbuild_velaux_webhook" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  account_id = var.cloudflare_account_id
  name       = "cloudbuild-velaux-webhook"
  duration   = "forever"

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
  session_duration          = "24h"

  policies = [{
    id         = cloudflare_zero_trust_access_policy.cloudbuild_velaux_webhook[0].id
    precedence = 1
  }]
}

resource "cloudflare_zero_trust_access_application" "dashboard" {
  count = local.cloudflare_access_enabled ? 1 : 0

  account_id = var.cloudflare_account_id
  name       = "Headlamp"
  type       = "self_hosted"

  destinations = [{
    type = "public"
    uri  = var.dashboard_hostname
  }]

  allowed_idps              = length(var.cloudflare_access_allowed_idps) > 0 ? var.cloudflare_access_allowed_idps : null
  auto_redirect_to_identity = length(var.cloudflare_access_allowed_idps) == 1
  session_duration          = "24h"

  policies = [{
    id         = cloudflare_zero_trust_access_policy.platform_admins[0].id
    precedence = 1
  }]
}

# Backrest（backup.wax100.io）。スナップショットの中身（DB のダンプ）を読めるので、
# VelaUX・Headlamp と同じ管理者だけに絞る。Backrest 自身のログインも別にある。
resource "cloudflare_zero_trust_access_application" "backup" {
  count = local.cloudflare_access_enabled ? 1 : 0

  account_id = var.cloudflare_account_id
  name       = "Backrest"
  type       = "self_hosted"

  destinations = [{
    type = "public"
    uri  = var.backup_hostname
  }]

  allowed_idps              = length(var.cloudflare_access_allowed_idps) > 0 ? var.cloudflare_access_allowed_idps : null
  auto_redirect_to_identity = length(var.cloudflare_access_allowed_idps) == 1
  session_duration          = "24h"

  policies = [{
    id         = cloudflare_zero_trust_access_policy.platform_admins[0].id
    precedence = 1
  }]
}

# =============================================================================
# Cloudflare Tunnel 本体・ルーティング・DNS
#
# ここを宣言的にしておくことで、アプリの公開が完全に自動になる:
#   *.<domain> はすべて ingress-nginx に流れるため、
#   アプリは Ingress リソースを 1 つ持つだけで公開される。
#   Cloudflare ダッシュボードでの hostname 追加も DNS レコードの作成も不要。
#
# トンネル自体も Terraform で作る（cloudflare_manage_tunnel = true、既定）。
# トークンは Secret Manager に自動で書き込まれ、ESO 経由で cloudflared に渡る。
# ダッシュボードで作った既存のトンネルを使う場合は
# cloudflare_manage_tunnel = false にして cloudflare_tunnel_id を指定する。
#
# 有効化の条件: cloudflare_account_id と cloudflare_zone_id が設定されており、
#               かつ cloudflare_manage_tunnel = true または cloudflare_tunnel_id が設定されていること。
#               条件を満たさない場合、このファイルのリソースは作られない。
# =============================================================================

locals {
  cloudflare_tunnel_enabled = (
    local.cloudflare_enabled &&
    var.cloudflare_zone_id != "" &&
    (var.cloudflare_manage_tunnel || var.cloudflare_tunnel_id != "")
  )

  manage_tunnel = local.cloudflare_tunnel_enabled && var.cloudflare_manage_tunnel

  cloudflare_tunnel_id = (
    local.manage_tunnel
    ? try(cloudflare_zero_trust_tunnel_cloudflared.main[0].id, "")
    : var.cloudflare_tunnel_id
  )

  tunnel_cname_target = "${local.cloudflare_tunnel_id}.cfargotunnel.com"

  nginx_service = "http://ingress-nginx-controller.infra.svc.cluster.local:80"

  # Access を通っていないリクエストは cloudflared で落とす（エッジの設定ミスへの保険）
  velaux_webhook_origin_request = local.velaux_webhook_access_enabled ? {
    access = {
      required  = true
      team_name = var.cloudflare_access_team_name
      aud_tag   = [cloudflare_zero_trust_access_application.velaux_webhook[0].aud]
    }
  } : null

  # プラットフォーム管理 UI 3 種のトンネルルール（ワイルドカードより前に固定順で配置）
  platform_ui_ingress_rules = [
    for key in local.platform_admin_ui_order : {
      hostname = local.platform_admin_uis[key].hostname
      service  = local.platform_admin_uis[key].service
      origin_request = local.cloudflare_access_enabled ? {
        access = {
          required  = true
          team_name = var.cloudflare_access_team_name
          aud_tag   = [cloudflare_zero_trust_access_application.platform_ui[key].aud]
        }
      } : null
    }
  ]

  # Cloudflare Access 保護対象アプリのトンネルルール（*.apps_domain より前に配置）。
  # bypass_paths は完全一致（^/path$）または明示的前方一致（/path/* -> ^/path/[A-Za-z0-9/_-]*$）のみ Access 検証なしで
  # ingress-nginx へ流し（`.` や `%` を拒否して ../・%2e%2e 等のパストラバーサルによる Access JWT 検証回避を防ぐ）、
  # 同一ホストのその他すべてのパスは cloudflared 側でも Access JWT（aud_tag）を強制検証する。
  protected_app_ingress_rules = flatten([
    for k in sort(keys(local.protected_app_targets)) : concat(
      [
        for p in local.protected_app_targets[k].bypass_paths : {
          hostname = local.protected_app_targets[k].hostname
          path     = endswith(p, "/*") ? "^${trimsuffix(p, "*")}[A-Za-z0-9/_-]*$" : "^${p}$"
          service  = local.nginx_service
        }
      ],
      [
        {
          hostname = local.protected_app_targets[k].hostname
          service  = local.nginx_service
          origin_request = {
            access = {
              required  = true
              team_name = var.cloudflare_access_team_name
              aud_tag   = [cloudflare_zero_trust_access_application.protected_apps[k].aud]
            }
          }
        }
      ]
    )
  ])
}

# cloudflare_manage_tunnel = false のまま cloudflare_tunnel_id を指定し忘れると、
# トンネルと DNS が無言で無効化されるため警告する。
check "cloudflare_tunnel_config" {
  assert {
    condition     = !(local.cloudflare_enabled && var.cloudflare_zone_id != "" && !var.cloudflare_manage_tunnel && var.cloudflare_tunnel_id == "")
    error_message = "cloudflare_manage_tunnel = false かつ cloudflare_tunnel_id が空のため、Cloudflare Tunnel のルーティングと DNS レコードは構成されません。既存トンネルを使う場合は cloudflare_tunnel_id を指定してください。"
  }
}

# -----------------------------------------------------------------------------
# トンネル本体
# -----------------------------------------------------------------------------
resource "random_bytes" "tunnel_secret" {
  count  = local.manage_tunnel ? 1 : 0
  length = 32
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "main" {
  count = local.manage_tunnel ? 1 : 0

  account_id    = var.cloudflare_account_id
  name          = var.cluster_name
  tunnel_secret = random_bytes.tunnel_secret[0].base64
  # 設定を API（= この Terraform）側で持つリモート管理トンネル
  config_src = "cloudflare"
}

data "cloudflare_zero_trust_tunnel_cloudflared_token" "main" {
  count = local.manage_tunnel ? 1 : 0

  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.main[0].id
}

# cloudflared が読むトークン。ESO がこのシークレットをクラスタに同期する。
# 手でダッシュボードからコピーしてくる必要はない。secret_data_wo（write-only）で SecretVersion 側の state 平文保持を避ける。
resource "google_secret_manager_secret_version" "cloudflared_tunnel_token" {
  count = local.manage_tunnel ? 1 : 0

  secret                 = google_secret_manager_secret.static["cloudflared-tunnel-token"].id
  secret_data_wo         = data.cloudflare_zero_trust_tunnel_cloudflared_token.main[0].token
  secret_data_wo_version = 1

  lifecycle {
    replace_triggered_by = [cloudflare_zero_trust_tunnel_cloudflared.main[0].id]
  }
}

# -----------------------------------------------------------------------------
# ルーティング
# -----------------------------------------------------------------------------
resource "cloudflare_zero_trust_tunnel_cloudflared_config" "main" {
  count = local.cloudflare_tunnel_enabled ? 1 : 0

  # ワイルドカード DNS (*.wax100.io) だけでもトンネルに到達できるため、DNS レコード側だけでなく
  # トンネルのルーティング自体にも Access 有効化の前提条件を課し、origin_request = null のまま
  # 管理画面（VelaUX / Headlamp / Backrest）への経路が作られるのを防ぐ。
  lifecycle {
    precondition {
      condition     = local.cloudflare_access_enabled
      error_message = "platform_admin_emails または cloudflare_access_team_name が未設定です。Cloudflare Access 無しで管理画面（VelaUX / Headlamp / Backrest）のトンネル経路を構成することはできません。両方を設定してから apply してください。"
    }
    precondition {
      condition     = local.protected_app_hostnames_valid
      error_message = "access_protected_apps の展開後ホスト名に重複、またはプラットフォーム予約ホスト名（velaux_hostname / dashboard_hostname / backup_hostname）との衝突があります。"
    }
  }

  account_id = var.cloudflare_account_id
  tunnel_id  = local.cloudflare_tunnel_id

  config = {
    ingress = concat(
      # VelaUX Webhook（Cloud Build 用 Service Token のみ許可。ドットや追加スラッシュを拒否し、
      # ルートの VelaUX UI 用 Access AUD と明確に分離する）
      local.velaux_webhook_access_enabled ? [
        {
          hostname       = var.velaux_hostname
          path           = "^/api/v1/webhook/[A-Za-z0-9_-]+$"
          service        = local.platform_admin_uis["velaux"].service
          origin_request = local.velaux_webhook_origin_request
        }
      ] : [],
      # 管理 UI 3 種（VelaUX / Headlamp / Backrest。Cloudflare Access で保護される）
      local.platform_ui_ingress_rules,
      # Cloudflare Access 保護対象アプリ（例: robopolice.wax100.io）。ワイルドカードより前に置く
      local.protected_app_ingress_rules,
      [
        # アプリはすべて ingress-nginx へ。振り分けは Ingress リソースが行う。
        # http_host_header は Host ヘッダを上書きする項目なので、省略すればクライアントの
        # 元の Host ヘッダがそのまま渡る（空文字 "" を明示すると Cloudflare Provider v5 で
        # apply 失敗やドリフトの原因になる）。
        {
          hostname = "*.${var.apps_domain}"
          service  = local.nginx_service
        },
        # catch-all（Cloudflare Tunnel の設定上、末尾に service だけのルールが必須）
        {
          service = "http_status:404"
        }
      ]
    )
  }
}

# -----------------------------------------------------------------------------
# DNS
# -----------------------------------------------------------------------------

# ワイルドカード DNS。これ 1 件でアプリのサブドメインがすべて解決する。
resource "cloudflare_dns_record" "apps_wildcard" {
  count = local.cloudflare_tunnel_enabled ? 1 : 0

  zone_id = var.cloudflare_zone_id
  name    = "*.${var.apps_domain}"
  type    = "CNAME"
  content = local.tunnel_cname_target
  proxied = true
  ttl     = 1 # proxied のときは 1 (automatic) を指定する
  comment = "Managed by Terraform: all apps route through the tunnel to ingress-nginx"
}

# 管理 UI 3 種（VelaUX / Headlamp / Backrest）の DNS レコード。
# Access を付けずに公開ホスト名だけ生やすのは事故なので、apply の時点で止める。
resource "cloudflare_dns_record" "platform_ui" {
  for_each = local.cloudflare_tunnel_enabled ? local.platform_admin_uis : {}

  lifecycle {
    precondition {
      condition     = local.cloudflare_access_enabled
      error_message = "platform_admin_emails または cloudflare_access_team_name が未設定です。Cloudflare Access 無しで ${each.value.display_name} を公開することはできません。両方を設定してから apply してください。"
    }
  }

  zone_id = var.cloudflare_zone_id
  name    = each.value.hostname
  type    = "CNAME"
  content = local.tunnel_cname_target
  proxied = true
  ttl     = 1
  comment = each.value.dns_comment
}

moved {
  from = cloudflare_dns_record.velaux[0]
  to   = cloudflare_dns_record.platform_ui["velaux"]
}

moved {
  from = cloudflare_dns_record.dashboard[0]
  to   = cloudflare_dns_record.platform_ui["dashboard"]
}

moved {
  from = cloudflare_dns_record.backup[0]
  to   = cloudflare_dns_record.platform_ui["backup"]
}

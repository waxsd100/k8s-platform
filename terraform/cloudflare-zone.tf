# =============================================================================
# Cloudflare ゾーンの SSL/TLS / HSTS 設定
#
# オリジンは Cloudflare Tunnel の内側で HTTP をさすが、エッジ〜cloudflared 間は認証付きトンネルで
# 保護されるため SSL モードは strict（Full Strict）を既定とし、HTTPS への転送や HSTS も
# Terraform で宣言的に管理する。
#
# 既定は有効（cloudflare_manage_zone_security = true）。cloudflare-api-token には
# 「Zone / Zone Settings: Edit」が必須で、無いと下の 4 つの cloudflare_zone_setting の apply が失敗する。
# 権限を足せないなら cloudflare_manage_zone_security = false にして、この 4 つを作らない。
#
# 注意: これらはゾーン全体の設定。Always Use HTTPS と HSTS は、このプラットフォームが配っていない
# ホスト名を含め、ゾーン内のすべてのホスト名に効く。同じゾーンで HTTP しか話せない別サブドメインが
# あるなら、cloudflare_hsts_include_subdomains = false または cloudflare_manage_zone_security = false にする。
#
# 設定する値:
#   - ssl: var.cloudflare_ssl_mode（既定 strict = Full Strict。off / flexible は禁止）
#   - always_use_https: on（HTTP を HTTPS に転送）
#   - min_tls_version: 1.2（TLS 1.0 / 1.1 を拒否）
#   - security_header（HSTS）: max-age 180 日、nosniff 有効、include_subdomains は
#     var.cloudflare_hsts_include_subdomains（既定 true で *.apps_domain と管理 UI サブドメインを初回訪問前から保護）。
#     preload は一度載ると取り下げに数か月かかるため既定で無効にしている。
# =============================================================================

locals {
  cloudflare_zone_security_enabled = local.cloudflare_enabled && var.cloudflare_zone_id != "" && var.cloudflare_manage_zone_security
}

resource "cloudflare_zone_setting" "ssl" {
  count = local.cloudflare_zone_security_enabled ? 1 : 0

  zone_id    = var.cloudflare_zone_id
  setting_id = "ssl"
  value      = var.cloudflare_ssl_mode
}

resource "cloudflare_zone_setting" "always_use_https" {
  count = local.cloudflare_zone_security_enabled ? 1 : 0

  zone_id    = var.cloudflare_zone_id
  setting_id = "always_use_https"
  value      = "on"
}

resource "cloudflare_zone_setting" "min_tls_version" {
  count = local.cloudflare_zone_security_enabled ? 1 : 0

  zone_id    = var.cloudflare_zone_id
  setting_id = "min_tls_version"
  value      = "1.2"
}

# HSTS（180 日・nosniff 有効・include_subdomains は変数制御〔既定 true〕・preload 無効）
resource "cloudflare_zone_setting" "security_header" {
  count = local.cloudflare_zone_security_enabled ? 1 : 0

  zone_id    = var.cloudflare_zone_id
  setting_id = "security_header"
  value = {
    strict_transport_security = {
      enabled            = true
      max_age            = 15552000 # 180 日
      include_subdomains = var.cloudflare_hsts_include_subdomains
      preload            = false
      nosniff            = true
    }
  }
}

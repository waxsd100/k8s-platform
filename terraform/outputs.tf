output "cluster_name" {
  description = "The name of the GKE cluster"
  value       = google_container_cluster.primary.name
}

output "velaux_url" {
  description = "Public URL of the VelaUX control plane UI (null while Cloudflare Tunnel is disabled)"
  value       = local.cloudflare_tunnel_enabled ? "https://${var.velaux_hostname}" : null
}

output "bucket" {
  description = "The single GCS bucket used by workloads in the cluster (dedicated restic repository at bucket root)"
  value       = google_storage_bucket.main.name
}

output "readonly_viewer_email" {
  description = "閲覧専用 SA（Claude Code のクラウド環境から使う。鍵の作り方は docs/GKE_SETUP_GUIDE.md の 8.11）"
  value       = var.readonly_viewer_enabled ? google_service_account.readonly_viewer[0].email : null
}

output "apps_registry_url" {
  description = "アプリ用プライベート Artifact Registry のベース URL（VelaUX のコンテナイメージ指定に使用）"
  value       = local.apps_registry_prefix
}

output "app_build_images" {
  description = "Cloud Build トリガーでビルドされるアプリ別のイメージ URL（:sha-<commit>@sha256:<digest> を付けて指定。レイヤーキャッシュは :cache）"
  value       = { for k, _ in var.app_build_triggers : k => "${local.apps_registry_prefix}/${k}" }
}

output "app_builder_service_accounts" {
  description = "アプリ（target_app）ごとの Cloud Build 専用ビルダー ServiceAccount メールアドレス一覧"
  value       = { for k, sa in google_service_account.app_builder : k => sa.email }
}

output "app_velaux_webhook_secrets" {
  description = "Dev 自動デプロイ有効アプリごとの VelaUX Webhook トークン登録先 Secret Manager 名"
  value       = { for k, s in google_secret_manager_secret.app_velaux_webhook : k => s.secret_id }
}

output "access_protected_app_urls" {
  description = "Cloudflare Access + cloudflared JWT 検証で保護されているアプリの公開 URL 一覧（protect_dev = true の場合は Dev URL も含む）"
  value       = local.cloudflare_tunnel_enabled ? { for k, t in local.protected_app_targets : k => "https://${t.hostname}" } : {}
}

# プロジェクト番号（Workload Identity のプリンシパルや IAM 条件で使う）
data "google_project" "project" {
  depends_on = [google_project_service.enabled_apis]
}

# NOTE: 以前は Compute Engine の既定 SA に container.defaultNodeServiceAccount と
#       artifactregistry.reader を付けていた。クラスタ作成時に一瞬だけ作られる
#       default pool がその SA で動いていたため。今は gke.tf でその default pool も
#       gke-node SA で作るので、既定 SA に権限を足す必要は無くなった。

# =============================================================================
# GKE ノード専用のサービスアカウント
#
# 既定の Compute Engine SA はプロジェクト作成時に roles/editor を持つことが多く、
# apps-pool には利用者が VelaUX（KubeVela）経由で投入した任意のコンテナが載る。
# hostNetwork などでメタデータサーバに届いた場合の被害を最小化するため、
# ノードには必要最小限のロールだけを持つ SA を使う。
# =============================================================================
resource "google_service_account" "gke_node" {
  account_id   = "gke-node"
  display_name = "GKE node pools (least privilege)"

  depends_on = [google_project_service.enabled_apis]
}

# GKE はカスタムのノード SA に最低限 roles/container.defaultNodeServiceAccount を
# 付けるよう求めている ("At a minimum, these node service accounts must have ...")。
# ログ・メトリクス書き込みなど、ノードの動作に必要な権限はこのロールにまとまっている。
# 個別ロールを並べると、GKE 側で必要な権限が増えたときに追従できない。
resource "google_project_iam_member" "gke_node_roles" {
  for_each = toset([
    "roles/container.defaultNodeServiceAccount",
    # アプリのイメージと Artifact Registry のリモートキャッシュ (registry-cache.tf) を pull する
    "roles/artifactregistry.reader",
  ])
  project = var.project_id
  role    = each.key
  member  = "serviceAccount:${google_service_account.gke_node.email}"
}

# =============================================================================
# コントロールプレーンに kubectl で到達できる人 / SA
#
# DNS ベースエンドポイントの認可は IAM で行う (container.clusters.connect)。
# roles/container.developer にこの権限が含まれる。ここを空のままにすると、
# プロジェクトのオーナー権限を持っている人しか触れない状態になる。
# =============================================================================
resource "google_project_iam_member" "cluster_operators" {
  for_each = toset(var.cluster_operator_members)
  project  = var.project_id
  role     = "roles/container.developer"
  member   = each.key

  depends_on = [google_project_service.enabled_apis]
}

# =============================================================================
# 閲覧専用のサービスアカウント（Claude Code のクラウド環境から状態を見るため）
#
# Kubernetes のリソース・ログ・Cloud Build の履歴を読むだけ。Secret も velaux-store の
# ConfigMap（JWT 署名鍵 signedKey・パスワードハッシュ・Webhook トークン）も読めず、変更もできない
# （本番の変更は Git の PR、運用は Cloud Shell の管理者で行う）。
#   roles/container.clusterViewer   GKE クラスタ情報取得と DNS エンドポイント接続（container.clusters.connect）のみ。
#                                   ※ roles/container.viewer は GCP IAM 経由で Kubernetes RBAC をバイパスし
#                                      velaux-store の ConfigMap まで読めてしまうため使用しない。
#                                      Kubernetes リソースの閲覧権限はクラスタ内 RBAC（ClusterRole/wax100-cluster-view、
#                                      Secret および velaux-store ConfigMap 除外）で付与する。
#   roles/cloudbuild.builds.viewer  Config Sync に流すビルドの成否
#
# 鍵は Terraform では作らない（作ると秘密鍵が state に残る）。手順は docs/GKE_SETUP_GUIDE.md の 8.11。
# 既定は false（オプトイン）。必要なときだけ readonly_viewer_enabled = true で作り、不要になったら false に戻す（鍵も一緒に消える）。
# =============================================================================
resource "google_service_account" "readonly_viewer" {
  count = var.readonly_viewer_enabled ? 1 : 0

  account_id   = "claude-readonly"
  display_name = "Read-only viewer (Claude Code cloud environment)"

  depends_on = [google_project_service.enabled_apis]
}

resource "google_project_iam_member" "readonly_viewer_roles" {
  for_each = var.readonly_viewer_enabled ? toset([
    "roles/container.clusterViewer",
    "roles/cloudbuild.builds.viewer",
  ]) : toset([])

  project = var.project_id
  role    = each.key
  member  = "serviceAccount:${google_service_account.readonly_viewer[0].email}"
}

locals {
  wi_pool             = "${var.project_id}.svc.id.goog"
  wi_principal_prefix = "principal://iam.googleapis.com/projects/${data.google_project.project.number}/locations/global/workloadIdentityPools/${local.wi_pool}/subject"

  # GCS FUSE でバックアップバケット（storage.tf）をマウントする infra Namespace の ServiceAccount
  restic_gcs_service_accounts = [
    "restic-rest-server",
    "restic-maintenance",
  ]

  # Cloud Build 第 2 世代トリガー実行 SA（cloudbuild-sa / アプリ別ビルダー SA）に共通する最小プロジェクトロール
  cloudbuild_base_roles = toset([
    "roles/logging.logWriter",
    # Cloud Build 第 2 世代リポジトリ（projects/.../connections/.../repositories/...）のトークン読み取り権限
    "roles/cloudbuild.readTokenAccessor",
  ])
}

# =============================================================================
# 本番アプリから既存 Cloud SQL への接続権限（Workload Identity Federation 直接プリンシパル）
#
# 本番 Namespace (prod-<app>) の ServiceAccount "cloud-sql-proxy" に roles/cloudsql.client のみを
# 付与する。静的 SA JSON キーも GSA の作成・借用アノテーションも不要。
# var.cloud_sql_app_instances にインスタンス一覧が指定されているアプリは、該当 Cloud SQL インスタンスへの
# IAM Condition でスコープをさらに絞り込む（未指定時は既存設定と互換のプロジェクト単位付与）。
# =============================================================================
resource "google_project_iam_member" "app_cloud_sql_client" {
  for_each = toset(var.cloud_sql_client_apps)

  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "${local.wi_principal_prefix}/ns/prod-${each.key}/sa/cloud-sql-proxy"

  dynamic "condition" {
    for_each = length(lookup(var.cloud_sql_app_instances, each.key, [])) > 0 ? [var.cloud_sql_app_instances[each.key]] : []
    content {
      title       = "cloudsql-instances-${each.key}"
      description = "Restrict prod-${each.key}/cloud-sql-proxy to designated Cloud SQL instances"
      expression  = "resource.type == \"sqladmin.googleapis.com/Instance\" && (${join(" || ", [for inst in condition.value : "resource.name == \"projects/${var.project_id}/instances/${inst}\""])})"
    }
  }

  depends_on = [
    google_project_service.enabled_apis,
    google_container_cluster.primary,
  ]
}

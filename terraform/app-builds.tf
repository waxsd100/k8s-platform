# =============================================================================
# アプリ用 Artifact Registry と Cloud Build トリガー（GCP 完結ビルド）
#
# GitHub Actions を使わずに、Cloud Build 第 2 世代 GitHub 接続経由でアプリの
# コンテナイメージをビルドし、プライベートな Artifact Registry（apps）へ push する。
#
# セキュリティ分離:
#   - プラットフォーム用 config-sync-repo（gitops.tf）とは別リポジトリ・別 SA にする。
#   - app-builder-sa に付与するのは apps リポジトリ限定の artifactregistry.writer、
#     logging.logWriter、cloudbuild.readTokenAccessor のみ（roles/cloudbuild.builds.builder は付けない）。
#   - GKE ノード SA（gke-node）は iam.tf で roles/artifactregistry.reader を持つため、
#     Private リポジトリからビルドしたイメージも imagePullSecrets 不要で pull できる。
#   - Kyverno の artifact-registry-mirror（clusterpolicy-registry-mirror.yaml）は
#     *.pkg.dev を書き換えないため、asia-northeast1-docker.pkg.dev/<project>/apps/<app> を
#     そのまま VelaUX のコンテナイメージ欄へ指定できる。
# =============================================================================

locals {
  apps_registry_prefix = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.apps.repository_id}"
}

resource "google_artifact_registry_repository" "apps" {
  location      = var.region
  repository_id = "apps"
  description   = "Private container images built by Cloud Build for cluster applications"
  format        = "DOCKER"

  # イメージの無制限蓄積を防ぎストレージ課金を抑える。
  # :latest タグと直近 5 世代は常に残し、それ以外で 30 日経過した古いタグ・未タグを削除する。
  cleanup_policy_dry_run = false

  cleanup_policies {
    id     = "keep-latest-tag"
    action = "KEEP"
    condition {
      tag_state    = "TAGGED"
      tag_prefixes = ["latest"]
    }
  }

  cleanup_policies {
    id     = "keep-recent-versions"
    action = "KEEP"
    most_recent_versions {
      keep_count = 5
    }
  }

  cleanup_policies {
    id     = "delete-old-images"
    action = "DELETE"
    condition {
      tag_state  = "ANY"
      older_than = "2592000s"
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

# =============================================================================
# アプリビルド専用の最小権限サービスアカウント（app-builder-sa）
# =============================================================================
resource "google_service_account" "app_builder_sa" {
  account_id   = "app-builder-sa"
  display_name = "Cloud Build Application Image Builder"

  depends_on = [google_project_service.enabled_apis]
}

# apps リポジトリだけに書き込みを限定する（config-sync-repo への書換を構造的に防ぐ）
resource "google_artifact_registry_repository_iam_member" "app_builder_ar_writer" {
  project    = var.project_id
  location   = google_artifact_registry_repository.apps.location
  repository = google_artifact_registry_repository.apps.name
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

resource "google_project_iam_member" "app_builder_log_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

# Cloud Build 第 2 世代リポジトリのアクセス用トークン読み取り（gitops.tf と同様）
resource "google_project_iam_member" "app_builder_repo_token_reader" {
  project = var.project_id
  role    = "roles/cloudbuild.readTokenAccessor"
  member  = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

# =============================================================================
# アプリ用 Cloud Build 第 2 世代リポジトリリンクとトリガー
#
# 前提: 既存の Cloud Build 第 2 世代 GitHub 接続（var.github_account_name）に紐付く
#       Google Cloud Build GitHub App へ対象リポジトリのアクセス権が付与されていること。
# =============================================================================
resource "google_cloudbuildv2_repository" "app" {
  for_each = var.app_build_triggers

  location          = var.region
  name              = "app-${each.key}"
  parent_connection = var.github_account_name
  remote_uri        = "https://github.com/${coalesce(each.value.github_owner, var.github_account_name)}/${each.value.github_repo}.git"

  depends_on = [google_project_service.enabled_apis]
}

resource "google_cloudbuild_trigger" "app_build" {
  for_each = var.app_build_triggers

  name            = "app-build-${each.key}"
  location        = var.region
  description     = "Build ${coalesce(each.value.github_owner, var.github_account_name)}/${each.value.github_repo} and push to Artifact Registry (apps/${each.key})"
  disabled        = each.value.disabled
  service_account = google_service_account.app_builder_sa.id

  repository_event_config {
    repository = google_cloudbuildv2_repository.app[each.key].id
    push {
      branch = "^${replace(each.value.branch, ".", "\\.")}$"
    }
  }

  # cloudbuild_filename を指定した場合はリポジトリ側の cloudbuild.yaml を使い、
  # 既定（null）では下のインラインビルドで Dockerfile から直接 linux/amd64 イメージをビルドする。
  filename = each.value.cloudbuild_filename

  dynamic "build" {
    for_each = each.value.cloudbuild_filename == null ? [1] : []
    content {
      timeout = each.value.build_timeout

      # 前回の :latest をキャッシュ用にベストエフォート取得（初回ビルド時は未存在のため失敗を許容）
      step {
        id            = "pull-cache"
        name          = "gcr.io/cloud-builders/docker"
        args          = ["pull", "${local.apps_registry_prefix}/${each.key}:latest"]
        allow_failure = true
      }

      # BuildKit で linux/amd64 イメージをビルドし、コミット固定タグ (:sha-$COMMIT_SHA) と :latest を付与する
      step {
        id   = "build"
        name = "gcr.io/cloud-builders/docker"
        env  = ["DOCKER_BUILDKIT=1"]
        args = [
          "build",
          "--platform=linux/amd64",
          "--build-arg",
          "BUILDKIT_INLINE_CACHE=1",
          "--cache-from",
          "${local.apps_registry_prefix}/${each.key}:latest",
          "-f",
          each.value.dockerfile,
          "-t",
          "${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA",
          "-t",
          "${local.apps_registry_prefix}/${each.key}:latest",
          each.value.context,
        ]
      }

      # Cloud Build が両タグを Artifact Registry (apps) へ push し、ダイジェストをビルド結果に記録する
      images = [
        "${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA",
        "${local.apps_registry_prefix}/${each.key}:latest",
      ]

      options {
        logging = "CLOUD_LOGGING_ONLY"
      }
    }
  }

  depends_on = [
    google_project_service.enabled_apis,
    google_artifact_registry_repository_iam_member.app_builder_ar_writer,
    google_project_iam_member.app_builder_log_writer,
    google_project_iam_member.app_builder_repo_token_reader,
  ]
}

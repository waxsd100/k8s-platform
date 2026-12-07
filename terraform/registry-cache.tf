# =============================================================================
# Artifact Registry リモートリポジトリ (パブリックレジストリのキャッシュ)
#
# addons/kyverno の ClusterPolicy (clusterpolicy-registry-mirror.yaml) が
# Pod のイメージ参照をここへ書き換える。リポジトリ名を変更する場合は
# ClusterPolicy 側も合わせて修正すること。
#
# 目的: Docker Hub 等のレート制限回避と、ノードでのイメージ取得の高速化。
# =============================================================================

locals {
  # キャッシュ済みイメージの保持期限（60 日経過したものを削除。再 pull 時は上流から再キャッシュされる）
  registry_cache_ttl = "5184000s"

  # カスタム上流を持つリモートリポジトリ
  custom_registry_caches = {
    "ghcr-cache" = "https://ghcr.io"
    "quay-cache" = "https://quay.io"
    "k8s-cache"  = "https://registry.k8s.io"
  }
}

resource "google_artifact_registry_repository" "docker_hub_cache" {
  repository_id = "docker-hub-cache"
  location      = var.region
  format        = "DOCKER"
  mode          = "REMOTE_REPOSITORY"
  description   = "Remote cache for docker.io"

  remote_repository_config {
    description = "docker.io"
    docker_repository {
      public_repository = "DOCKER_HUB"
    }
  }

  # キャッシュ済みイメージの無制限蓄積を防ぐ（60 日経過したものを削除。再 pull 時は上流から再キャッシュされる）
  cleanup_policy_dry_run = false

  cleanup_policies {
    id     = "delete-stale-cache"
    action = "DELETE"
    condition {
      tag_state  = "ANY"
      older_than = local.registry_cache_ttl
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

resource "google_artifact_registry_repository" "custom_caches" {
  for_each = local.custom_registry_caches

  repository_id = each.key
  location      = var.region
  format        = "DOCKER"
  mode          = "REMOTE_REPOSITORY"
  description   = "Remote cache for ${each.value}"

  remote_repository_config {
    description = each.value
    docker_repository {
      custom_repository {
        uri = each.value
      }
    }
  }

  # キャッシュ済みイメージの無制限蓄積を防ぐ（60 日経過したものを削除。再 pull 時は上流から再キャッシュされる）
  cleanup_policy_dry_run = false

  cleanup_policies {
    id     = "delete-stale-cache"
    action = "DELETE"
    condition {
      tag_state  = "ANY"
      older_than = local.registry_cache_ttl
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

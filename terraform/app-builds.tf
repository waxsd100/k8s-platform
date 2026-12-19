# =============================================================================
# アプリ用 Artifact Registry と Cloud Build トリガー（GCP 完結ビルド）
#
# GitHub Actions を使わずに、Cloud Build 第 2 世代 GitHub 接続経由でアプリの
# コンテナイメージをビルドし、プライベートな Artifact Registry（apps）へ push する。
#
# セキュリティ分離:
#   - プラットフォーム用 config-sync-repo（gitops.tf）とは別リポジトリ・別 SA にする。
#   - アプリ（target_app）ごとに専用のビルダー SA（app-bld-<app>）を分離作成し、
#     apps リポジトリ限定の artifactregistry.writer、logging.logWriter、
#     cloudbuild.readTokenAccessor、スクリプト配信用 GCS バケット
#     （<project>-app-build-scripts）限定の storage.objectViewer（利用アプリのみ）、
#     Dev 自動デプロイ有効時の当該アプリ専用 Webhook Secret（velaux-webhook-<app>）限定の
#     secretmanager.secretAccessor（他アプリの Webhook トークンは読めない）、
#     および本番イメージ自動更新有効時（prod_deploy_components 指定アプリのみ）の
#     vela-promote-github-token 限定の secretmanager.secretAccessor のみを付与する
#     （roles/cloudbuild.builds.builder は付けない）。
#   - GKE ノード SA（gke-node）は iam.tf で roles/artifactregistry.reader を持つため、
#     Private リポジトリからビルドしたイメージも imagePullSecrets 不要で pull できる。
#   - Kyverno の artifact-registry-mirror（clusterpolicy-registry-mirror.yaml）は
#     *.pkg.dev を書き換えないため、asia-northeast1-docker.pkg.dev/<project>/apps/<app> を
#     そのまま VelaUX のコンテナイメージ欄へ指定できる。
# =============================================================================

locals {
  apps_registry_prefix = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.apps.repository_id}"

  # 本番イメージ自動更新（Cloud Build -> GitHub k8s-platform）を有効にするアプリの一覧
  prod_deploy_apps = {
    for k, v in var.app_build_triggers : k => v
    if length(v.prod_deploy_components) > 0
  }

  # Cloud Build 後処理スクリプト（notify-velaux / sync-prod-image）を使うアプリが 1 件でもあるか
  app_build_scripts_enabled = local.velaux_webhook_access_enabled || length(local.prod_deploy_apps) > 0

  # Cloudflare Access サービストークン格納用 Secret の非 sensitive 静的マップ（for_each キーは非機密値のみ）
  velaux_webhook_cf_secrets = local.velaux_webhook_access_enabled ? {
    client_id     = "velaux-webhook-cf-client-id"
    client_secret = "velaux-webhook-cf-client-secret"
  } : {}

  # OS による改行コード差を吸収して GCS オブジェクトと SHA-256 を決定的に一致させる
  build_scripts = {
    for name in ["notify_velaux", "sync_prod_image"] : name => {
      content = replace(file("${path.module}/scripts/${name}.py"), "\r\n", "\n")
      sha256  = sha256(replace(file("${path.module}/scripts/${name}.py"), "\r\n", "\n"))
    }
  }

  # アプリごとのビルド設定（イメージタグ・有効フラグ・対象アプリ名の重複計算を集約）
  # BuildKit レイヤーキャッシュ用タグは :latest ではなく :cache に分離し、可変 :latest の誤デプロイを防ぐ。
  app_build_configs = {
    for k, v in var.app_build_triggers : k => {
      owner             = coalesce(v.github_owner, var.github_account_name)
      target_app        = coalesce(v.target_app, k)
      sha_image         = "${local.apps_registry_prefix}/${k}:sha-$COMMIT_SHA"
      cache_image       = "${local.apps_registry_prefix}/${k}:cache"
      enable_dev_hook   = local.velaux_webhook_access_enabled && length(v.auto_deploy_components) > 0
      enable_prod_sync  = length(v.prod_deploy_components) > 0
      enable_eager_push = (local.velaux_webhook_access_enabled && length(v.auto_deploy_components) > 0) || length(v.prod_deploy_components) > 0
    }
  }

  # アプリ（target_app）単位の専用ビルダー SA セットと GCP SA ID（6〜30 文字・[a-z]([-a-z0-9]*[a-z0-9])）
  app_builder_targets = toset([
    for _, cfg in local.app_build_configs : cfg.target_app
  ])

  app_builder_account_ids = {
    for app in local.app_builder_targets : app => (
      length("app-bld-${app}") <= 30
      ? "app-bld-${app}"
      : "${trim(substr("app-bld-${app}", 0, 23), "-")}-${substr(sha256(app), 0, 6)}"
    )
  }

  app_builder_base_role_bindings = {
    for pair in setproduct(local.app_builder_targets, local.cloudbuild_base_roles) :
    "${pair[0]}:${pair[1]}" => {
      app  = pair[0]
      role = pair[1]
    }
  }

  velaux_webhook_cf_secret_bindings = local.velaux_webhook_access_enabled ? {
    for pair in setproduct(local.velaux_webhook_apps, keys(local.velaux_webhook_cf_secrets)) :
    "${pair[0]}:${pair[1]}" => {
      app        = pair[0]
      secret_key = pair[1]
    }
  } : {}

  prod_deploy_target_apps = toset([
    for k, _ in local.prod_deploy_apps : local.app_build_configs[k].target_app
  ])

  script_consumer_target_apps = setunion(
    local.velaux_webhook_access_enabled ? local.velaux_webhook_apps : toset([]),
    local.prod_deploy_target_apps,
  )

  # 同一 GitHub リポジトリ（例: robopolice と robopolice-worker）は 1 つの Gen 2 Repository リソースを共用する。
  # k == target_app となるキーを代表に選び、既存 state の google_cloudbuildv2_repository.app["robopolice"] を維持する。
  app_build_repo_id_by_key = {
    for k, v in var.app_build_triggers :
    k => "${coalesce(v.github_owner, var.github_account_name)}/${v.github_repo}"
  }

  app_build_repo_keys = {
    for k, v in var.app_build_triggers : k => (
      contains([for k2, r2 in local.app_build_repo_id_by_key : k2 if r2 == local.app_build_repo_id_by_key[k]], coalesce(v.target_app, k))
      ? coalesce(v.target_app, k)
      : sort([for k2, r2 in local.app_build_repo_id_by_key : k2 if r2 == local.app_build_repo_id_by_key[k]])[0]
    )
  }

  app_build_repos = {
    for rk in distinct(values(local.app_build_repo_keys)) : rk => {
      owner       = coalesce(var.app_build_triggers[rk].github_owner, var.github_account_name)
      github_repo = var.app_build_triggers[rk].github_repo
    }
  }

  # gcr.io/google.com/cloudsdktool/cloud-sdk:slim はシステム python3 を削除しており、
  # 同梱 Python が /usr/lib/google-cloud-sdk/platform/bundledpythonunix/bin/python3 に配置される
  # （公式 debian_slim/Dockerfile でもこのパスと `! command -v python3` を明示検証している）。
  cloud_sdk_python = "/usr/lib/google-cloud-sdk/platform/bundledpythonunix/bin/python3"

  # 専用 GCS バケットから対象 Python スクリプトを取得し、SHA-256 検証のうえ実行する共通ランナー。
  # NOTE: Cloud Build インライン args の `$VAR` 置換と 10,000 バイト上限を避けるため、
  #       スクリプト本体は terraform/scripts/*.py -> 専用 GCS バケットで配信し、ここには `$` を含めない。
  gcs_python_runner = <<-PY
    import hashlib, os, pathlib, subprocess

    script_path = pathlib.Path("/tmp/step.py")
    subprocess.run(["gcloud", "storage", "cp", os.environ["SCRIPT_URI"], str(script_path)], check=True)
    payload = script_path.read_bytes()
    if hashlib.sha256(payload).hexdigest() != os.environ["SCRIPT_SHA256"]:
        raise SystemExit("ERROR: SCRIPT_SHA256 mismatch")
    exec(compile(payload.decode("utf-8"), str(script_path), "exec"), {"__name__": "__main__"})
  PY
}

resource "google_artifact_registry_repository" "apps" {
  location      = var.region
  repository_id = "apps"
  description   = "Private container images built by Cloud Build for cluster applications"
  format        = "DOCKER"

  # イメージの無制限蓄積を防ぎストレージ課金を抑える。
  # BuildKit キャッシュ用 :cache（および旧 :latest）タグと直近 5 世代は常に残し、
  # それ以外で 30 日経過した古いタグ・未タグを削除する。
  cleanup_policy_dry_run = false

  cleanup_policies {
    id     = "keep-latest-tag"
    action = "KEEP"
    condition {
      tag_state    = "TAGGED"
      tag_prefixes = ["cache", "latest"]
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
# アプリ（target_app）別の最小権限サービスアカウント（app-bld-<app>）
# =============================================================================
resource "google_service_account" "app_builder" {
  for_each = local.app_builder_targets

  account_id   = local.app_builder_account_ids[each.key]
  display_name = "Cloud Build Application Image Builder (${each.key})"

  lifecycle {
    precondition {
      condition = (
        can(regex("^[a-z]([-a-z0-9]{4,28}[a-z0-9])$", local.app_builder_account_ids[each.key])) &&
        length(values(local.app_builder_account_ids)) == length(distinct(values(local.app_builder_account_ids)))
      )
      error_message = "app_builder の account_id が GCP の命名規則（6〜30 文字・[a-z]([-a-z0-9]*[a-z0-9])）を満たしていないか重複しています。"
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

moved {
  from = google_service_account.app_builder_sa
  to   = google_service_account.app_builder["robopolice"]
}

# apps リポジトリだけに書き込みを限定する（config-sync-repo への書換を構造的に防ぐ）
resource "google_artifact_registry_repository_iam_member" "app_builder_ar_writer" {
  for_each = local.app_builder_targets

  project    = var.project_id
  location   = google_artifact_registry_repository.apps.location
  repository = google_artifact_registry_repository.apps.name
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.app_builder[each.key].email}"
}

moved {
  from = google_artifact_registry_repository_iam_member.app_builder_ar_writer
  to   = google_artifact_registry_repository_iam_member.app_builder_ar_writer["robopolice"]
}

resource "google_project_iam_member" "app_builder_base_roles" {
  for_each = local.app_builder_base_role_bindings

  project = var.project_id
  role    = each.value.role
  member  = "serviceAccount:${google_service_account.app_builder[each.value.app].email}"
}

moved {
  from = google_project_iam_member.app_builder_log_writer
  to   = google_project_iam_member.app_builder_base_roles["robopolice:roles/logging.logWriter"]
}

moved {
  from = google_project_iam_member.app_builder_repo_token_reader
  to   = google_project_iam_member.app_builder_base_roles["robopolice:roles/cloudbuild.readTokenAccessor"]
}

moved {
  from = google_project_iam_member.app_builder_base_roles["roles/logging.logWriter"]
  to   = google_project_iam_member.app_builder_base_roles["robopolice:roles/logging.logWriter"]
}

moved {
  from = google_project_iam_member.app_builder_base_roles["roles/cloudbuild.readTokenAccessor"]
  to   = google_project_iam_member.app_builder_base_roles["robopolice:roles/cloudbuild.readTokenAccessor"]
}

# =============================================================================
# Dev 自動デプロイ用 Secret Manager（アプリ別ビルダー SA 限定、ESO からは読めない）
#
# - velaux-webhook-cf-client-id / velaux-webhook-cf-client-secret:
#     cloudflare-access.tf が作成した Service Token を Terraform が自動投入する（secret_data_wo 使用）。
# - velaux-webhook-<app>:
#     各アプリの VelaUX Webhook トリガーのトークンを格納する「器」。
#     該当アプリ専用の app_builder[<app>] だけに secretAccessor を付与し、アプリ間の横移動を防ぐ。
#     VelaUX UI（トリガー一覧）から取得したトークンを 1 度だけ手動登録する。
#     未登録のあいだは notify-velaux ステップが安全にスキップするためビルド自体は失敗しない。
# =============================================================================
resource "google_secret_manager_secret" "velaux_webhook_cf" {
  for_each = local.velaux_webhook_cf_secrets

  secret_id = each.value
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

resource "google_secret_manager_secret_version" "velaux_webhook_cf" {
  for_each = local.velaux_webhook_cf_secrets

  secret = google_secret_manager_secret.velaux_webhook_cf[each.key].id
  secret_data_wo = (
    each.key == "client_id"
    ? cloudflare_zero_trust_access_service_token.cloudbuild_velaux_webhook[0].client_id
    : cloudflare_zero_trust_access_service_token.cloudbuild_velaux_webhook[0].client_secret
  )
  secret_data_wo_version = 1

  lifecycle {
    replace_triggered_by = [cloudflare_zero_trust_access_service_token.cloudbuild_velaux_webhook[0].id]
  }
}

resource "google_secret_manager_secret_iam_member" "app_builder_cf_secret" {
  for_each = local.velaux_webhook_cf_secret_bindings

  project   = var.project_id
  secret_id = google_secret_manager_secret.velaux_webhook_cf[each.value.secret_key].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder[each.value.app].email}"
}

moved {
  from = google_secret_manager_secret.velaux_webhook_cf_client_id[0]
  to   = google_secret_manager_secret.velaux_webhook_cf["client_id"]
}

moved {
  from = google_secret_manager_secret.velaux_webhook_cf_client_secret[0]
  to   = google_secret_manager_secret.velaux_webhook_cf["client_secret"]
}

moved {
  from = google_secret_manager_secret_version.velaux_webhook_cf_client_id[0]
  to   = google_secret_manager_secret_version.velaux_webhook_cf["client_id"]
}

moved {
  from = google_secret_manager_secret_version.velaux_webhook_cf_client_secret[0]
  to   = google_secret_manager_secret_version.velaux_webhook_cf["client_secret"]
}

moved {
  from = google_secret_manager_secret_iam_member.app_builder_cf_client_id[0]
  to   = google_secret_manager_secret_iam_member.app_builder_cf_secret["robopolice:client_id"]
}

moved {
  from = google_secret_manager_secret_iam_member.app_builder_cf_client_secret[0]
  to   = google_secret_manager_secret_iam_member.app_builder_cf_secret["robopolice:client_secret"]
}

moved {
  from = google_secret_manager_secret_iam_member.app_builder_cf_secret["client_id"]
  to   = google_secret_manager_secret_iam_member.app_builder_cf_secret["robopolice:client_id"]
}

moved {
  from = google_secret_manager_secret_iam_member.app_builder_cf_secret["client_secret"]
  to   = google_secret_manager_secret_iam_member.app_builder_cf_secret["robopolice:client_secret"]
}

resource "google_secret_manager_secret" "app_velaux_webhook" {
  for_each = local.velaux_webhook_apps

  secret_id = "velaux-webhook-${each.key}"
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

resource "google_secret_manager_secret_iam_member" "app_builder_velaux_webhook" {
  for_each = local.velaux_webhook_apps

  project   = var.project_id
  secret_id = google_secret_manager_secret.app_velaux_webhook[each.key].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder[each.key].email}"
}

# 本番イメージ自動更新有効アプリ（prod_deploy_components 指定時）の専用ビルダー SA のみに、
# 既存の vela-promote-github-token（k8s-platform の Contents / Pull requests: RW）の
# 読み取り権限だけを単一 Secret 単位で付与する（既定 prod_deploy_mode="pr" で PR 経由に制限）。
resource "google_secret_manager_secret_iam_member" "app_builder_prod_deploy_github_token" {
  for_each = local.prod_deploy_target_apps

  project   = var.project_id
  secret_id = google_secret_manager_secret.static["vela-promote-github-token"].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder[each.key].email}"
}

moved {
  from = google_secret_manager_secret_iam_member.app_builder_prod_deploy_github_token[0]
  to   = google_secret_manager_secret_iam_member.app_builder_prod_deploy_github_token["robopolice"]
}

# =============================================================================
# Cloud Build 後処理スクリプト専用 GCS バケット（<project>-app-build-scripts）
#
# - storage.tf の restic バケットや state-bucket.tf の tfstate バケットとは完全に分離し、
#   後処理スクリプトを使うアプリのビルダー SA へこのバケット限定の roles/storage.objectViewer のみを付与する。
# - オブジェクト名に SHA-256 先頭 12 桁を含め create_before_destroy = true とすることで、
#   terraform apply 中に実行中のビルドと SHA-256 検証が競合するのを防ぐ。
# =============================================================================
resource "google_storage_bucket" "app_build_scripts" {
  count = local.app_build_scripts_enabled ? 1 : 0

  name     = "${var.project_id}-app-build-scripts"
  location = var.region

  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true

  # スクリプト本体は Git 管理の再現可能ファイルのためソフト削除は不要
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  depends_on = [google_project_service.enabled_apis]
}

resource "google_storage_bucket_iam_member" "app_builder_scripts_viewer" {
  for_each = local.app_build_scripts_enabled ? local.script_consumer_target_apps : toset([])

  bucket = google_storage_bucket.app_build_scripts[0].name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.app_builder[each.key].email}"
}

moved {
  from = google_storage_bucket_iam_member.app_builder_scripts_viewer[0]
  to   = google_storage_bucket_iam_member.app_builder_scripts_viewer["robopolice"]
}

resource "google_storage_bucket_object" "notify_velaux_script" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  name         = "scripts/notify_velaux-${substr(local.build_scripts["notify_velaux"].sha256, 0, 12)}.py"
  bucket       = google_storage_bucket.app_build_scripts[0].name
  content      = local.build_scripts["notify_velaux"].content
  content_type = "text/x-python; charset=utf-8"

  lifecycle {
    create_before_destroy = true
  }
}

resource "google_storage_bucket_object" "sync_prod_image_script" {
  count = length(local.prod_deploy_apps) > 0 ? 1 : 0

  name         = "scripts/sync_prod_image-${substr(local.build_scripts["sync_prod_image"].sha256, 0, 12)}.py"
  bucket       = google_storage_bucket.app_build_scripts[0].name
  content      = local.build_scripts["sync_prod_image"].content
  content_type = "text/x-python; charset=utf-8"

  lifecycle {
    create_before_destroy = true
  }
}

# =============================================================================
# アプリ用 Cloud Build 第 2 世代リポジトリリンクとトリガー
#
# 前提: 既存の Cloud Build 第 2 世代 GitHub 接続（var.github_account_name）に紐付く
#       Google Cloud Build GitHub App へ対象リポジトリのアクセス権が付与されていること。
# =============================================================================
resource "google_cloudbuildv2_repository" "app" {
  for_each = local.app_build_repos

  location          = var.region
  name              = "app-${each.key}"
  parent_connection = var.github_account_name
  remote_uri        = "https://github.com/${each.value.owner}/${each.value.github_repo}.git"

  depends_on = [google_project_service.enabled_apis]
}

resource "google_cloudbuild_trigger" "app_build" {
  for_each = var.app_build_triggers

  name            = "app-build-${each.key}"
  location        = var.region
  description     = "Build ${local.app_build_configs[each.key].owner}/${each.value.github_repo} and push to Artifact Registry (apps/${each.key})"
  disabled        = each.value.disabled
  service_account = google_service_account.app_builder[local.app_build_configs[each.key].target_app].id
  included_files  = length(each.value.included_files) > 0 ? each.value.included_files : null
  ignored_files   = length(each.value.ignored_files) > 0 ? each.value.ignored_files : null

  repository_event_config {
    repository = google_cloudbuildv2_repository.app[local.app_build_repo_keys[each.key]].id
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

      # 前回の :cache をレイヤーキャッシュ用にベストエフォート取得（初回ビルド時は未存在のため失敗を許容）
      step {
        id            = "pull-cache"
        name          = "gcr.io/cloud-builders/docker"
        args          = ["pull", local.app_build_configs[each.key].cache_image]
        allow_failure = true
      }

      # BuildKit で linux/amd64 イメージをビルドし、コミット固定タグ (:sha-$COMMIT_SHA) とキャッシュ用 :cache を付与する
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
          local.app_build_configs[each.key].cache_image,
          "-f",
          each.value.dockerfile,
          "-t",
          local.app_build_configs[each.key].sha_image,
          "-t",
          local.app_build_configs[each.key].cache_image,
          each.value.context,
        ]
      }

      # Webhook 通知や本番マニフェスト更新より先に Artifact Registry へ push 完了させておく
      # （build.images の自動 push は全 step 終了後に走るため、反映開始時にイメージ未存在になるのを防ぐ）
      dynamic "step" {
        for_each = local.app_build_configs[each.key].enable_eager_push ? [1] : []
        content {
          id   = "push-sha"
          name = "gcr.io/cloud-builders/docker"
          args = ["push", local.app_build_configs[each.key].sha_image]
        }
      }

      dynamic "step" {
        for_each = local.app_build_configs[each.key].enable_eager_push ? [1] : []
        content {
          id   = "push-cache"
          name = "gcr.io/cloud-builders/docker"
          args = ["push", local.app_build_configs[each.key].cache_image]
        }
      }

      # VelaUX の custom Webhook を叩き、対象コンポーネントのイメージを :sha-$COMMIT_SHA へ更新して Dev を自動再デプロイする
      dynamic "step" {
        for_each = local.app_build_configs[each.key].enable_dev_hook ? [1] : []
        content {
          id         = "notify-velaux"
          name       = "gcr.io/google.com/cloudsdktool/cloud-sdk:slim"
          entrypoint = local.cloud_sdk_python
          wait_for   = ["push-sha", "push-cache"]
          secret_env = [
            "CF_ACCESS_CLIENT_ID",
            "CF_ACCESS_CLIENT_SECRET",
          ]
          env = [
            "SCRIPT_URI=gs://${google_storage_bucket.app_build_scripts[0].name}/${google_storage_bucket_object.notify_velaux_script[0].name}",
            "SCRIPT_SHA256=${local.build_scripts["notify_velaux"].sha256}",
            "VELAUX_HOSTNAME=${var.velaux_hostname}",
            "VELAUX_WEBHOOK_SECRET=velaux-webhook-${local.app_build_configs[each.key].target_app}",
            "AUTO_DEPLOY_COMPONENTS=${join(",", each.value.auto_deploy_components)}",
            "IMAGE_REF=${local.app_build_configs[each.key].sha_image}",
            "COMMIT_SHA=$COMMIT_SHA",
            "BRANCH_NAME=$BRANCH_NAME",
            "PROJECT_ID=$PROJECT_ID",
          ]
          args = ["-c", local.gcs_python_runner]
        }
      }

      # Dev 環境の起動有無に関わらず、k8s-platform 側（components/apps/<target_app>/base/application.yaml と _result.json）の
      # イメージを Artifact Registry から解決した不変ダイジェスト付き :sha-$COMMIT_SHA@sha256:<digest> へ更新する
      # （prod_deploy_mode="pr" で PR 作成・更新、"direct" で main へ直接コミット）
      dynamic "step" {
        for_each = local.app_build_configs[each.key].enable_prod_sync ? [1] : []
        content {
          id         = "sync-prod-image"
          name       = "gcr.io/google.com/cloudsdktool/cloud-sdk:slim"
          entrypoint = local.cloud_sdk_python
          wait_for   = ["push-sha", "push-cache"]
          env = [
            "SCRIPT_URI=gs://${google_storage_bucket.app_build_scripts[0].name}/${google_storage_bucket_object.sync_prod_image_script[0].name}",
            "SCRIPT_SHA256=${local.build_scripts["sync_prod_image"].sha256}",
            "GITHUB_TOKEN_SECRET=${google_secret_manager_secret.static["vela-promote-github-token"].secret_id}",
            "PROJECT_ID=$PROJECT_ID",
            "PLATFORM_REPO=${var.github_platform_repo}",
            "APP_NAME=${local.app_build_configs[each.key].target_app}",
            "BRANCH_NAME=$BRANCH_NAME",
            "COMMIT_SHA=$COMMIT_SHA",
            "IMAGE_REF=${local.app_build_configs[each.key].sha_image}",
            "PROD_DEPLOY_COMPONENTS=${join(",", each.value.prod_deploy_components)}",
            "PROD_DEPLOY_MODE=${each.value.prod_deploy_mode}",
            "BUILD_ID=$BUILD_ID",
            "BUILD_REGION=${var.region}",
          ]
          args = ["-c", local.gcs_python_runner]
        }
      }

      dynamic "available_secrets" {
        for_each = local.app_build_configs[each.key].enable_dev_hook ? [1] : []
        content {
          secret_manager {
            env          = "CF_ACCESS_CLIENT_ID"
            version_name = "${google_secret_manager_secret.velaux_webhook_cf["client_id"].id}/versions/latest"
          }
          secret_manager {
            env          = "CF_ACCESS_CLIENT_SECRET"
            version_name = "${google_secret_manager_secret.velaux_webhook_cf["client_secret"].id}/versions/latest"
          }
        }
      }

      # Cloud Build が両タグを Artifact Registry (apps) へ push し、ダイジェストをビルド結果に記録する
      images = [
        local.app_build_configs[each.key].sha_image,
        local.app_build_configs[each.key].cache_image,
      ]

      options {
        logging = "CLOUD_LOGGING_ONLY"
      }
    }
  }

  lifecycle {
    precondition {
      condition     = length(local.gcs_python_runner) <= 9500 && !strcontains(local.gcs_python_runner, "$")
      error_message = "Cloud Build の GCS ランナー args が上限（10,000 バイト）を超えているか、置換対象になる '$' を含んでいます。"
    }
  }

  depends_on = [
    google_project_service.enabled_apis,
    google_artifact_registry_repository_iam_member.app_builder_ar_writer,
    google_project_iam_member.app_builder_base_roles,
    google_secret_manager_secret_version.velaux_webhook_cf,
    google_secret_manager_secret_iam_member.app_builder_cf_secret,
    google_secret_manager_secret_iam_member.app_builder_velaux_webhook,
    google_secret_manager_secret_iam_member.app_builder_prod_deploy_github_token,
    google_storage_bucket_iam_member.app_builder_scripts_viewer,
    google_storage_bucket_object.notify_velaux_script,
    google_storage_bucket_object.sync_prod_image_script,
  ]
}

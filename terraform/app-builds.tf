# =============================================================================
# アプリ用 Artifact Registry と Cloud Build トリガー（GCP 完結ビルド）
#
# GitHub Actions を使わずに、Cloud Build 第 2 世代 GitHub 接続経由でアプリの
# コンテナイメージをビルドし、プライベートな Artifact Registry（apps）へ push する。
#
# セキュリティ分離:
#   - プラットフォーム用 config-sync-repo（gitops.tf）とは別リポジトリ・別 SA にする。
#   - app-builder-sa に付与するのは apps リポジトリ限定の artifactregistry.writer、
#     logging.logWriter、cloudbuild.readTokenAccessor、Dev 自動デプロイ有効時の
#     Webhook 用 Secret（velaux-webhook-*）限定の secretmanager.secretAccessor、
#     および本番イメージ自動更新有効時（prod_deploy_components 指定時）の
#     vela-promote-github-token 限定の secretmanager.secretAccessor のみ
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

  # Cloud Build の notify-velaux ステップで実行する Python スクリプト。
  # NOTE: Cloud Build のインライン step.args は `$VAR` を置換対象とみなすため、
  #       このスクリプト内には `$` を一切含めないこと（環境変数は os.environ で参照する）。
  velaux_webhook_notify_script = <<-PY
    import json
    import os
    import re
    import subprocess
    import sys
    import urllib.error
    import urllib.request

    secret_name = os.environ["VELAUX_WEBHOOK_SECRET"]
    project_id = os.environ["PROJECT_ID"]
    hostname = os.environ["VELAUX_HOSTNAME"]
    image_ref = os.environ["IMAGE_REF"]
    components = [c.strip() for c in os.environ["AUTO_DEPLOY_COMPONENTS"].split(",") if c.strip()]

    res = subprocess.run(
        ["gcloud", "secrets", "versions", "access", "latest", "--secret", secret_name, "--project", project_id],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        err = (res.stderr or "").strip()
        if any(k in err for k in ("NOT_FOUND", "not found", "no versions", "DESTROYED", "DISABLED")):
            print(f"INFO: Secret '{secret_name}' has no enabled version yet; skipping VelaUX auto-deploy.")
            sys.exit(0)
        print(f"ERROR: Failed to read secret '{secret_name}': {err}", file=sys.stderr)
        sys.exit(1)

    raw_token = res.stdout.strip()
    prefix = f"https://{hostname}/api/v1/webhook/"
    if raw_token.startswith(prefix):
        token = raw_token[len(prefix):]
    else:
        token = raw_token

    if not re.fullmatch(r"[A-Za-z0-9_-]+", token):
        print(
            f"ERROR: Secret '{secret_name}' does not contain a valid VelaUX webhook token (or https://{hostname}/api/v1/webhook/<token>).",
            file=sys.stderr,
        )
        sys.exit(1)

    payload = {
        "action": "execute",
        "upgrade": {comp: {"image": image_ref} for comp in components},
        "codeInfo": {
            "commit": os.environ.get("COMMIT_SHA", ""),
            "branch": os.environ.get("BRANCH_NAME", ""),
            "user": "cloud-build",
        },
    }

    req = urllib.request.Request(
        url=f"{prefix}{token}",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "CF-Access-Client-Id": os.environ["CF_ACCESS_CLIENT_ID"].strip(),
            "CF-Access-Client-Secret": os.environ["CF_ACCESS_CLIENT_SECRET"].strip(),
            "User-Agent": "cloud-build-velaux-webhook/1.0",
        },
        method="POST",
    )

    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            body = resp.read().decode("utf-8", errors="replace")
            print(f"VelaUX webhook accepted (HTTP {resp.status}) for components {components} -> {image_ref}")
            try:
                data = json.loads(body)
                rev = (data.get("applicationRevision") or {}).get("version") or data.get("version")
                wf = (data.get("workflowRecord") or {}).get("name")
                if rev or wf:
                    print(f"Triggered revision={rev} workflowRecord={wf}")
            except Exception:
                pass
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")[:500]
        print(f"ERROR: VelaUX webhook returned HTTP {e.code}: {body}", file=sys.stderr)
        sys.exit(1)
    except urllib.error.URLError as e:
        print(f"ERROR: Failed to reach VelaUX webhook host {hostname}: {e.reason}", file=sys.stderr)
        sys.exit(1)
  PY

  # Cloud Build の sync-prod-image ステップへ渡す引数。
  # Cloud Build API は step.args の 1 要素あたり 10,000 バイト上限があり、さらにインライン args は
  # `$VAR` を置換対象とみなすため、本体は terraform/scripts/sync_prod_image.py に分離し、
  # 改行コード正規化＋base64gzip を 4,000 文字ごとに分割して渡す（$ を含まず、上限にも十分な余裕を保つ）。
  prod_image_sync_b64 = base64gzip(replace(file("${path.module}/scripts/sync_prod_image.py"), "\r\n", "\n"))
  prod_image_sync_args = concat(
    [
      "-c",
      "import base64,gzip,sys;exec(gzip.decompress(base64.b64decode(''.join(sys.argv[1:]))).decode('utf-8'),{'__name__':'__main__'})",
    ],
    [for i in range(0, length(local.prod_image_sync_b64), 4000) : substr(local.prod_image_sync_b64, i, 4000)],
  )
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
# Dev 自動デプロイ用 Secret Manager（app-builder-sa 限定、ESO からは読めない）
#
# - velaux-webhook-cf-client-id / velaux-webhook-cf-client-secret:
#     cloudflare-access.tf が作成した Service Token を Terraform が自動投入する。
# - velaux-webhook-<app>:
#     各アプリの VelaUX Webhook トリガーのトークンを格納する「器」。
#     VelaUX UI（トリガー一覧）から取得したトークンを 1 度だけ手動登録する。
#     未登録のあいだは notify-velaux ステップが安全にスキップするためビルド自体は失敗しない。
# =============================================================================
resource "google_secret_manager_secret" "velaux_webhook_cf_client_id" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  secret_id = "velaux-webhook-cf-client-id"
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

resource "google_secret_manager_secret_version" "velaux_webhook_cf_client_id" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  secret      = google_secret_manager_secret.velaux_webhook_cf_client_id[0].id
  secret_data = cloudflare_zero_trust_access_service_token.cloudbuild_velaux_webhook[0].client_id
}

resource "google_secret_manager_secret_iam_member" "app_builder_cf_client_id" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  project   = var.project_id
  secret_id = google_secret_manager_secret.velaux_webhook_cf_client_id[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

resource "google_secret_manager_secret" "velaux_webhook_cf_client_secret" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  secret_id = "velaux-webhook-cf-client-secret"
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

resource "google_secret_manager_secret_version" "velaux_webhook_cf_client_secret" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  secret      = google_secret_manager_secret.velaux_webhook_cf_client_secret[0].id
  secret_data = cloudflare_zero_trust_access_service_token.cloudbuild_velaux_webhook[0].client_secret
}

resource "google_secret_manager_secret_iam_member" "app_builder_cf_client_secret" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  project   = var.project_id
  secret_id = google_secret_manager_secret.velaux_webhook_cf_client_secret[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder_sa.email}"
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
  member    = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

# 本番イメージ自動更新有効アプリ（prod_deploy_components 指定時）向けに、
# 既存の vela-promote-github-token（k8s-platform の Contents / Pull requests: RW）の
# 読み取り権限だけを app-builder-sa へ単一 Secret 単位で付与する。
resource "google_secret_manager_secret_iam_member" "app_builder_prod_deploy_github_token" {
  count = length(local.prod_deploy_apps) > 0 ? 1 : 0

  project   = var.project_id
  secret_id = google_secret_manager_secret.vela_promote_github_token.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder_sa.email}"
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

      # Webhook 通知や本番マニフェスト更新より先に Artifact Registry へ push 完了させておく
      # （build.images の自動 push は全 step 終了後に走るため、反映開始時にイメージ未存在になるのを防ぐ）
      dynamic "step" {
        for_each = (local.velaux_webhook_access_enabled && length(each.value.auto_deploy_components) > 0) || length(each.value.prod_deploy_components) > 0 ? [1] : []
        content {
          id   = "push-sha"
          name = "gcr.io/cloud-builders/docker"
          args = ["push", "${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA"]
        }
      }

      dynamic "step" {
        for_each = (local.velaux_webhook_access_enabled && length(each.value.auto_deploy_components) > 0) || length(each.value.prod_deploy_components) > 0 ? [1] : []
        content {
          id   = "push-latest"
          name = "gcr.io/cloud-builders/docker"
          args = ["push", "${local.apps_registry_prefix}/${each.key}:latest"]
        }
      }

      # VelaUX の custom Webhook を叩き、対象コンポーネントのイメージを :sha-$COMMIT_SHA へ更新して Dev を自動再デプロイする
      dynamic "step" {
        for_each = local.velaux_webhook_access_enabled && length(each.value.auto_deploy_components) > 0 ? [1] : []
        content {
          id         = "notify-velaux"
          name       = "gcr.io/google.com/cloudsdktool/cloud-sdk:slim"
          entrypoint = "python3"
          wait_for   = ["push-sha", "push-latest"]
          secret_env = [
            "CF_ACCESS_CLIENT_ID",
            "CF_ACCESS_CLIENT_SECRET",
          ]
          env = [
            "VELAUX_HOSTNAME=${var.velaux_hostname}",
            "VELAUX_WEBHOOK_SECRET=velaux-webhook-${each.key}",
            "AUTO_DEPLOY_COMPONENTS=${join(",", each.value.auto_deploy_components)}",
            "IMAGE_REF=${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA",
            "COMMIT_SHA=$COMMIT_SHA",
            "BRANCH_NAME=$BRANCH_NAME",
            "PROJECT_ID=$PROJECT_ID",
          ]
          args = ["-c", local.velaux_webhook_notify_script]
        }
      }

      # Dev 環境の起動有無に関わらず、k8s-platform 側（components/apps/<app>/base/application.yaml と _result.json）の
      # イメージを :sha-$COMMIT_SHA へ更新する（prod_deploy_mode="pr" で PR 作成・更新、"direct" で main へ直接コミット）
      dynamic "step" {
        for_each = length(each.value.prod_deploy_components) > 0 ? [1] : []
        content {
          id         = "sync-prod-image"
          name       = "gcr.io/google.com/cloudsdktool/cloud-sdk:slim"
          entrypoint = "python3"
          wait_for   = ["push-sha", "push-latest"]
          env = [
            "GITHUB_TOKEN_SECRET=${google_secret_manager_secret.vela_promote_github_token.secret_id}",
            "PROJECT_ID=$PROJECT_ID",
            "PLATFORM_REPO=${var.github_platform_repo}",
            "APP_NAME=${each.key}",
            "BRANCH_NAME=$BRANCH_NAME",
            "COMMIT_SHA=$COMMIT_SHA",
            "IMAGE_REF=${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA",
            "PROD_DEPLOY_COMPONENTS=${join(",", each.value.prod_deploy_components)}",
            "PROD_DEPLOY_MODE=${each.value.prod_deploy_mode}",
            "BUILD_ID=$BUILD_ID",
            "BUILD_REGION=${var.region}",
          ]
          args = local.prod_image_sync_args
        }
      }

      dynamic "available_secrets" {
        for_each = local.velaux_webhook_access_enabled && length(each.value.auto_deploy_components) > 0 ? [1] : []
        content {
          secret_manager {
            env          = "CF_ACCESS_CLIENT_ID"
            version_name = "${google_secret_manager_secret.velaux_webhook_cf_client_id[0].id}/versions/latest"
          }
          secret_manager {
            env          = "CF_ACCESS_CLIENT_SECRET"
            version_name = "${google_secret_manager_secret.velaux_webhook_cf_client_secret[0].id}/versions/latest"
          }
        }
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

  lifecycle {
    precondition {
      condition     = length(local.velaux_webhook_notify_script) <= 9500 && !strcontains(local.velaux_webhook_notify_script, "$")
      error_message = "notify-velaux ステップの args が Cloud Build 上限（10,000 バイト）に近いか、置換対象になる '$' を含んでいます。"
    }

    precondition {
      condition     = alltrue([for a in local.prod_image_sync_args : length(a) <= 9500 && !strcontains(a, "$")])
      error_message = "sync-prod-image ステップの args が Cloud Build 上限（10,000 バイト）に近いか、置換対象になる '$' を含んでいます。"
    }
  }

  depends_on = [
    google_project_service.enabled_apis,
    google_artifact_registry_repository_iam_member.app_builder_ar_writer,
    google_project_iam_member.app_builder_log_writer,
    google_project_iam_member.app_builder_repo_token_reader,
    google_secret_manager_secret_version.velaux_webhook_cf_client_id,
    google_secret_manager_secret_version.velaux_webhook_cf_client_secret,
    google_secret_manager_secret_iam_member.app_builder_cf_client_id,
    google_secret_manager_secret_iam_member.app_builder_cf_client_secret,
    google_secret_manager_secret_iam_member.app_builder_velaux_webhook,
    google_secret_manager_secret_iam_member.app_builder_prod_deploy_github_token,
  ]
}

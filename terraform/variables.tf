# =============================================================================
# プロジェクト
# =============================================================================

variable "project_id" {
  type        = string
  description = "The GCP project ID"
  default     = "wax100"
}

variable "region" {
  type        = string
  description = "The GCP region"
  default     = "asia-northeast1"
}

variable "zone" {
  type        = string
  description = "The GCP zone"
  default     = "asia-northeast1-a"
}

variable "cluster_name" {
  type        = string
  description = "Name of the GKE cluster"
  default     = "wax100-platform"
}

# =============================================================================
# ネットワーク
# =============================================================================

variable "vpc_name" {
  type        = string
  description = "Name of the VPC network."
  default     = "wax100-vpc"
}

variable "subnet_main_name" {
  type        = string
  description = "Name of the subnet the GKE nodes live in."
  default     = "wax100-subnet"
}

variable "subnet_main_cidr" {
  type        = string
  description = "Primary range of the node subnet. Must not overlap pods_cidr, services_cidr or master_ipv4_cidr_block."
  default     = "10.0.0.0/22"

  validation {
    condition     = can(cidrhost(var.subnet_main_cidr, 0)) && !strcontains(var.subnet_main_cidr, ":")
    error_message = "subnet_main_cidr は有効な IPv4 CIDR（例: 10.0.0.0/22）で指定してください。"
  }
}

variable "pods_cidr" {
  # NOTE: ingress-nginx の proxy-real-ip-cidr（components/infrastructure/nginx-ingress/base/kustomization.yaml）
  #       にも同じ値を書いている。変えるときは両方直す（hack/check-backup-consistency.sh が照合する）。
  type        = string
  description = "Secondary range for Pods (GKE alias IPs)."
  default     = "10.4.0.0/14"

  validation {
    condition     = can(cidrhost(var.pods_cidr, 0)) && !strcontains(var.pods_cidr, ":")
    error_message = "pods_cidr は有効な IPv4 CIDR（例: 10.4.0.0/14）で指定してください。"
  }
}

variable "services_cidr" {
  type        = string
  description = "Secondary range for Services (GKE alias IPs)."
  default     = "10.8.0.0/20"

  validation {
    condition     = can(cidrhost(var.services_cidr, 0)) && !strcontains(var.services_cidr, ":")
    error_message = "services_cidr は有効な IPv4 CIDR（例: 10.8.0.0/20）で指定してください。"
  }
}

# =============================================================================
# コントロールプレーンへの到達
# =============================================================================

variable "cluster_operator_members" {
  type        = list(string)
  description = "IAM members granted roles/container.developer (includes container.clusters.connect) so they can reach the control plane's DNS endpoint with kubectl. e.g. [\"user:me@example.com\", \"serviceAccount:ci@project.iam.gserviceaccount.com\"]"
  default     = []

  validation {
    condition     = alltrue([for m in var.cluster_operator_members : can(regex("^(user|serviceAccount|group|principal|principalSet):\\S+$", m))])
    error_message = "cluster_operator_members は user: / serviceAccount: / group: / principal: / principalSet: の後ろに空白を含まない識別子を付けた IAM メンバーだけを指定してください（allUsers / allAuthenticatedUsers は不可）。"
  }
}

variable "enable_dns_endpoint_external" {
  type        = bool
  description = "Allow user traffic to the control plane's DNS-based endpoint from outside Google Cloud. This is how admins reach kubectl; authorization is IAM (container.clusters.connect), not network."
  default     = true
}

variable "private_control_plane_only" {
  type        = bool
  description = "Disable the control plane's external IP endpoint. Admin access then goes through the DNS-based endpoint, authorized by IAM."
  default     = true
}

variable "master_ipv4_cidr_block" {
  type        = string
  description = "CIDR for the GKE control plane's private (IP) endpoint, reachable from inside the VPC."
  default     = "172.16.0.0/28"

  validation {
    condition     = can(cidrhost(var.master_ipv4_cidr_block, 0)) && !strcontains(var.master_ipv4_cidr_block, ":")
    error_message = "master_ipv4_cidr_block は有効な IPv4 CIDR（例: 172.16.0.0/28）で指定してください。"
  }
}

variable "master_authorized_cidrs" {
  type = list(object({
    cidr_block   = string
    display_name = string
  }))
  description = "CIDRs allowed to reach the control plane. Empty means no allowlisted source beyond GKE's own ranges (nodes, Pods, Services) and internal VPC addresses."
  default     = []

  validation {
    condition     = alltrue([for c in var.master_authorized_cidrs : can(cidrhost(c.cidr_block, 0)) && !strcontains(c.cidr_block, ":")])
    error_message = "master_authorized_cidrs の各 cidr_block は有効な IPv4 CIDR（例: 203.0.113.0/24）で指定してください。"
  }
}

# =============================================================================
# ノードプール
# =============================================================================

# system-pool は通常 VM を常時 1 台動かす（cloudflared / ingress-nginx も 1 本ずつ同居）。
# e2-small は不可: 構築直後、GKE の部品だけで 3 台（上限）に増え、メモリ使用率は 68〜101%。
# Config Sync の部品が載れず Pending になり、それを platform-pool へ移す Kyverno も入らなかった。
variable "system_pool_machine_type" {
  type        = string
  description = "Machine type for the on-demand system pool (kube-system, cloudflared, ingress-nginx)."
  default     = "e2-medium"
}

variable "platform_pool_machine_type" {
  type        = string
  description = "Machine type for the pool that runs platform components (KubeVela, VelaUX, Kyverno, ESO, Reloader, promotion/backup jobs). cloudflared and ingress-nginx run on the system pool."
  default     = "e2-custom-2-4096"
}

variable "platform_pool_max_nodes" {
  type        = number
  description = "Maximum node count for the platform pool. Kept small on purpose: a single pool lets the autoscaler consolidate, which it cannot do across several pools."
  default     = 3

  validation {
    condition     = var.platform_pool_max_nodes >= 1 && floor(var.platform_pool_max_nodes) == var.platform_pool_max_nodes
    error_message = "platform_pool_max_nodes は 1 以上の整数で指定してください。"
  }
}

variable "apps_pool_machine_type" {
  type        = string
  description = "Machine type for the node pool that runs KubeVela-deployed applications"
  default     = "e2-medium"
}

variable "apps_pool_max_nodes" {
  type        = number
  description = "Maximum node count for the apps pool (scales down to 0 when idle)"
  default     = 3

  validation {
    condition     = var.apps_pool_max_nodes >= 1 && floor(var.apps_pool_max_nodes) == var.apps_pool_max_nodes
    error_message = "apps_pool_max_nodes は 1 以上の整数で指定してください。"
  }
}

variable "readonly_viewer_enabled" {
  type        = bool
  description = "Create the read-only service account (claude-readonly) used to inspect the cluster from Claude Code's cloud environment (opt-in via terraform.tfvars)"
  default     = false
}

# =============================================================================
# ストレージ / バックアップ
# =============================================================================

variable "bucket_soft_delete_days" {
  type        = number
  description = "Days that deleted objects in the workload bucket (storage.tf) stay recoverable (GCS soft delete, integer 7-90)."
  default     = 30

  validation {
    condition     = var.bucket_soft_delete_days >= 7 && var.bucket_soft_delete_days <= 90 && floor(var.bucket_soft_delete_days) == var.bucket_soft_delete_days
    error_message = "GCS のソフト削除の保持期間は 7〜90 の整数日です。"
  }
}

# rest-server は GCS FUSE 経由で一時ファイル作成→リネーム（コピー＋即時削除）を行い、
# restic もバックアップのたびに locks/* を作成・削除するため、既定は 0（Bucket Lock 無効）とし、
# ランサムウェア対策の削除保護は上の soft_delete_policy（30 日、クラスタ側に短縮権限なし）で担保する。
variable "backup_retention_days" {
  type        = number
  description = "Optional GCS object retention policy in days on the backup bucket (0 disables Bucket Lock retention so GCS FUSE atomic renames and restic lock cleanup continue to work; soft delete remains active for bucket_soft_delete_days)."
  default     = 0

  validation {
    condition     = var.backup_retention_days >= 0 && var.backup_retention_days <= 3650 && floor(var.backup_retention_days) == var.backup_retention_days
    error_message = "backup_retention_days は 0〜3650 の整数日で指定してください（GCS FUSE 併用時は 0）。"
  }
}

# =============================================================================
# 通知（アラート）
# =============================================================================

variable "alert_email" {
  type        = string
  description = "Email address notified when a backup Job in the infra namespace fails (monitoring.tf). Empty creates no email channel; the alert policy still opens incidents in the Cloud Console."
  default     = ""

  validation {
    condition     = var.alert_email == "" || can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alert_email))
    error_message = "alert_email は空にするか、メールアドレスの形（example@example.com）で指定してください。"
  }
}

# =============================================================================
# KubeVela / VelaUX・管理 UI
# =============================================================================

variable "velaux_hostname" {
  type        = string
  description = "Public hostname served through Cloudflare Tunnel for the VelaUX UI."
  default     = "vela.wax100.io"

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", var.velaux_hostname))
    error_message = "velaux_hostname は有効な小文字 FQDN（例: vela.wax100.io）で指定してください。"
  }
}

variable "dashboard_hostname" {
  type        = string
  description = "Public hostname served through Cloudflare Tunnel for the Headlamp dashboard."
  default     = "dashboard.wax100.io"

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", var.dashboard_hostname))
    error_message = "dashboard_hostname は有効な小文字 FQDN（例: dashboard.wax100.io）で指定してください。"
  }
}

variable "backup_hostname" {
  type        = string
  description = "Public hostname served through Cloudflare Tunnel for the Backrest UI."
  default     = "backup.wax100.io"

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", var.backup_hostname))
    error_message = "backup_hostname は有効な小文字 FQDN（例: backup.wax100.io）で指定してください。"
  }
}

variable "platform_admin_emails" {
  type        = list(string)
  description = "Email addresses allowed through Cloudflare Access to the VelaUX UI, Headlamp and Backrest. Set in terraform.tfvars (not committed). Empty is accepted, but once Cloudflare tunnel is enabled, apply stops at the precondition in cloudflare-tunnel.tf unless both platform_admin_emails and cloudflare_access_team_name are set."
  default     = []

  validation {
    condition     = alltrue([for e in var.platform_admin_emails : can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", e))])
    error_message = "platform_admin_emails には example@example.com の形のメールアドレスだけを指定してください。"
  }
}

# =============================================================================
# Cloudflare
# =============================================================================

variable "cloudflare_account_id" {
  type        = string
  description = "Cloudflare account ID (32 lowercase hex). Set in terraform.tfvars (not committed). Empty creates no Cloudflare resources at all, which is only for the first apply, before cloudflare-api-token has a version. A check block warns while it is empty."
  default     = ""

  validation {
    condition     = var.cloudflare_account_id == "" || can(regex("^[0-9a-f]{32}$", var.cloudflare_account_id))
    error_message = "cloudflare_account_id は空にするか、32 文字の小文字の 16 進数で指定してください。"
  }
}

variable "cloudflare_zone_id" {
  type        = string
  description = "Cloudflare Zone ID (32 lowercase hex) for the domain. Set in terraform.tfvars (not committed). Empty skips the tunnel, DNS records and zone settings. Access is still created if cloudflare_account_id, platform_admin_emails and cloudflare_access_team_name are set. A check block warns while it is empty."
  default     = ""

  validation {
    condition     = var.cloudflare_zone_id == "" || can(regex("^[0-9a-f]{32}$", var.cloudflare_zone_id))
    error_message = "cloudflare_zone_id は空にするか、32 文字の小文字の 16 進数で指定してください。"
  }
}

# Cloudflare の無料の証明書は 1 階層目 (*.wax100.io) までしか効かないため、
# apps.wax100.io のような 1 段深いドメインにはしない。
variable "apps_domain" {
  type        = string
  description = "Wildcard domain that routes to ingress-nginx. Apps are published at <app>.<apps_domain>."
  default     = "wax100.io"

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", var.apps_domain))
    error_message = "apps_domain は有効な小文字ドメイン名（例: wax100.io）で指定してください。"
  }
}

variable "cloudflare_manage_tunnel" {
  type        = bool
  description = "Create the Cloudflare Tunnel with Terraform and write its token to Secret Manager. Set to false to use an existing tunnel via cloudflare_tunnel_id."
  default     = true
}

variable "cloudflare_tunnel_id" {
  type        = string
  description = "Existing Cloudflare Tunnel ID. Only used when cloudflare_manage_tunnel = false."
  default     = ""

  validation {
    condition     = var.cloudflare_tunnel_id == "" || can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", var.cloudflare_tunnel_id))
    error_message = "cloudflare_tunnel_id は空にするか、UUID 形式（xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx）で指定してください。"
  }
}

# 既定は true。cloudflare-api-token には「Zone / Zone Settings: Edit」が必須で、
# 無いと apply が cloudflare_zone_setting で失敗する（false にすればこの 4 つを作らずに済む）。
# ゾーン全体に効くので、同じゾーンで HTTP だけの別サイトを動かしているなら false にする（cloudflare-zone.tf）。
variable "cloudflare_manage_zone_security" {
  type        = bool
  description = "Manage the zone's SSL/TLS mode, Always Use HTTPS, minimum TLS version (1.2) and HSTS with Terraform (cloudflare-zone.tf). On by default. The cloudflare-api-token must include 'Zone / Zone Settings: Edit', otherwise apply fails on these resources. These settings are zone-wide, so they also apply to hostnames this platform does not serve: set to false if the zone serves a plain-HTTP site."
  default     = true
}

variable "cloudflare_ssl_mode" {
  type        = string
  description = "Zone-wide SSL/TLS encryption mode applied when cloudflare_manage_zone_security = true. Defaults to \"strict\" (Full Strict; Cloudflare Tunnel authenticates origin connections). \"off\" and \"flexible\" are disallowed."
  default     = "strict"

  validation {
    condition     = contains(["strict", "full"], var.cloudflare_ssl_mode)
    error_message = "cloudflare_ssl_mode には \"strict\"（Full Strict、推奨）または \"full\" を指定してください。"
  }
}

variable "cloudflare_hsts_include_subdomains" {
  type        = bool
  description = "Enable HSTS includeSubDomains when cloudflare_manage_zone_security = true. Defaults to true so all *.apps_domain and admin UI subdomains are protected on first visit; set to false only if the zone also hosts a plain-HTTP subdomain outside this platform."
  default     = true
}

variable "cloudflare_access_team_name" {
  type        = string
  description = "Cloudflare Zero Trust team name (<team>.cloudflareaccess.com). Set in terraform.tfvars (not committed). cloudflared validates the Access JWT against it."
  default     = ""

  validation {
    condition     = var.cloudflare_access_team_name == "" || can(regex("^[a-z0-9-]+$", var.cloudflare_access_team_name))
    error_message = "cloudflare_access_team_name は空にするか、小文字英数字とハイフンのみで指定してください。"
  }
}

variable "cloudflare_access_allowed_idps" {
  type = list(string)
  # Cloudflare Access の ID プロバイダ (IdP) の ID。空なら Zero Trust に登録済みの全 IdP を許可し、
  # ログイン画面で選ばせる。1 件だけ指定したときに限り、選択画面を飛ばしてその IdP へ直接送る
  # (Instant Auth / auto_redirect_to_identity)。Cloudflare はこれを IdP が 1 つの場合の設定としている。
  description = "Cloudflare Access identity provider IDs allowed for the platform admin apps (VelaUX, Headlamp, Backrest). Exactly one enables instant auth."
  default     = []

  validation {
    condition = (
      length(var.cloudflare_access_allowed_idps) == length(distinct(var.cloudflare_access_allowed_idps)) &&
      alltrue([for idp in var.cloudflare_access_allowed_idps : can(regex("^\\S+$", idp))])
    )
    error_message = "cloudflare_access_allowed_idps には空白を含まない重複のない IdP ID を指定してください。"
  }
}

# =============================================================================
# GitOps (Cloud Build / Config Sync)
# =============================================================================

variable "github_account_name" {
  type        = string
  description = "Name of the Cloud Build 2nd-gen GitHub connection (created in the console before apply)."
  default     = "waxsd100"
}

variable "github_repo_platform" {
  type        = string
  description = "Name of the repository linked under that connection (the k8s platform manifests)."
  default     = "waxsd100-k8s-platform"
}

variable "github_platform_repo" {
  type        = string
  description = "GitHub repository (owner/repo) for the k8s platform manifests where Cloud Build opens production image update PRs."
  default     = "waxsd100/k8s-platform"

  validation {
    condition = (
      can(regex("^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?/[A-Za-z0-9._-]+$", var.github_platform_repo)) &&
      !endswith(var.github_platform_repo, "/.") &&
      !endswith(var.github_platform_repo, "/..")
    )
    error_message = "github_platform_repo は owner/repo 形式（例: waxsd100/k8s-platform）で指定してください。"
  }
}

# =============================================================================
# アプリコンテナイメージビルド (Cloud Build -> Artifact Registry apps)
# =============================================================================

variable "app_build_triggers" {
  type = map(object({
    github_owner           = optional(string)
    github_repo            = string
    branch                 = optional(string, "main")
    dockerfile             = optional(string, "Dockerfile")
    context                = optional(string, ".")
    cloudbuild_filename    = optional(string)
    build_timeout          = optional(string, "1200s")
    disabled               = optional(bool, false)
    target_app             = optional(string)
    included_files         = optional(list(string), [])
    ignored_files          = optional(list(string), [])
    auto_deploy_components = optional(list(string), [])
    prod_deploy_components = optional(list(string), [])
    prod_deploy_mode       = optional(string, "pr")
  }))
  description = "Map of application image builds managed by Cloud Build Gen 2 triggers and pushed to Artifact Registry (apps/<key>). When cloudbuild_filename is null (default), setting auto_deploy_components calls the VelaUX custom webhook after image push to update Dev, and setting prod_deploy_components updates production manifests (components/apps/<target_app or key>/base/application.yaml and _result.json) on github_platform_repo even when Dev is not running. target_app groups multi-image triggers (e.g. robopolice-worker -> robopolice) onto the shared GitHub Gen 2 repository, VelaUX webhook secret, and k8s-platform application directory. included_files / ignored_files filter push triggers by path globs. prod_deploy_mode controls whether updates open/update a PR (\"pr\", default) or fast-forward commit directly to main (\"direct\") for automatic rollout. Private repositories can be configured in gitignored terraform.tfvars."
  default = {
    robopolice = {
      github_repo            = "RoboPolice"
      branch                 = "master"
      ignored_files          = ["worker/**"]
      auto_deploy_components = ["robopolice-app"]
      prod_deploy_components = ["robopolice-app"]
      prod_deploy_mode       = "pr"
    }
    robopolice-worker = {
      github_repo            = "RoboPolice"
      branch                 = "master"
      dockerfile             = "worker/Dockerfile"
      context                = "worker"
      target_app             = "robopolice"
      included_files         = ["worker/**"]
      auto_deploy_components = ["robopolice-worker"]
      prod_deploy_components = ["robopolice-worker"]
      prod_deploy_mode       = "pr"
    }
  }

  validation {
    condition = alltrue([
      for k, v in var.app_build_triggers :
      can(regex("^[a-z0-9]([a-z0-9-]{0,47}[a-z0-9])?$", k)) &&
      (v.target_app == null || can(regex("^[a-z0-9]([a-z0-9-]{0,47}[a-z0-9])?$", v.target_app)))
    ])
    error_message = "app_build_triggers のキーおよび target_app は英小文字・数字・ハイフンのみ 1〜49 文字で指定してください。"
  }

  validation {
    condition = alltrue([
      for _, v in var.app_build_triggers :
      (v.github_owner == null || can(regex("^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$", v.github_owner))) &&
      can(regex("^[A-Za-z0-9._-]+$", v.github_repo)) &&
      !contains([".", ".."], v.github_repo) &&
      can(regex("^[A-Za-z0-9._/-]+$", v.branch)) &&
      !can(regex("(^/|/$|\\.\\.)", v.branch))
    ])
    error_message = "app_build_triggers の github_owner / github_repo / branch の形式が不正です。"
  }

  validation {
    condition = alltrue([
      for _, v in var.app_build_triggers :
      can(regex("^[^/\\s]\\S*$", v.dockerfile)) &&
      !can(regex("(^|/)\\.\\.($|/)", v.dockerfile)) &&
      can(regex("^[^/\\s]\\S*$", v.context)) &&
      !can(regex("(^|/)\\.\\.($|/)", v.context)) &&
      (v.cloudbuild_filename == null || (can(regex("^[^/\\s]\\S*$", v.cloudbuild_filename)) && !can(regex("(^|/)\\.\\.($|/)", v.cloudbuild_filename)))) &&
      alltrue([for p in v.included_files : can(regex("^[^/\\s]\\S*$", p)) && !can(regex("(^|/)\\.\\.($|/)", p))]) &&
      alltrue([for p in v.ignored_files : can(regex("^[^/\\s]\\S*$", p)) && !can(regex("(^|/)\\.\\.($|/)", p))]) &&
      can(regex("^[1-9][0-9]*s$", v.build_timeout))
    ])
    error_message = "app_build_triggers の dockerfile / context / cloudbuild_filename / included_files / ignored_files は先頭スラッシュ・空白・親ディレクトリ参照を含まない相対パス、build_timeout は 1200s のような秒指定にしてください。"
  }

  validation {
    condition = alltrue([
      for _, v in var.app_build_triggers :
      length(v.auto_deploy_components) == length(distinct(v.auto_deploy_components)) &&
      alltrue([
        for c in v.auto_deploy_components :
        can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", c))
      ])
    ])
    error_message = "app_build_triggers の auto_deploy_components には重複のない英小文字・数字・ハイフン（1〜63 文字）の VelaUX コンポーネント名を指定してください。"
  }

  validation {
    condition = alltrue([
      for _, v in var.app_build_triggers :
      length(v.prod_deploy_components) == length(distinct(v.prod_deploy_components)) &&
      alltrue([
        for c in v.prod_deploy_components :
        can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", c))
      ])
    ])
    error_message = "app_build_triggers の prod_deploy_components には重複のない英小文字・数字・ハイフン（1〜63 文字）の KubeVela コンポーネント名を指定してください。"
  }

  validation {
    condition = alltrue([
      for _, v in var.app_build_triggers :
      contains(["pr", "direct"], v.prod_deploy_mode)
    ])
    error_message = "app_build_triggers の prod_deploy_mode には \"pr\"（PR 作成・更新）または \"direct\"（main へ直接コミット）を指定してください。"
  }

  validation {
    condition = alltrue([
      for _, v in var.app_build_triggers :
      v.cloudbuild_filename == null || (length(v.auto_deploy_components) == 0 && length(v.prod_deploy_components) == 0)
    ])
    error_message = "app_build_triggers で cloudbuild_filename を指定する場合、auto_deploy_components および prod_deploy_components は指定できません（カスタム Cloud Build 定義では自動デプロイステップは生成されないため）。"
  }
}

# =============================================================================
# 既存 Cloud SQL への Workload Identity 接続許可（本番アプリ用）
# =============================================================================

variable "cloud_sql_client_apps" {
  type        = list(string)
  description = "Production app names (<app> -> prod-<app>/cloud-sql-proxy ServiceAccount) granted roles/cloudsql.client via Workload Identity Federation so their Cloud SQL Auth Proxy Deployment can connect to existing Cloud SQL instances in this project without static SA keys."
  default     = ["robopolice"]

  validation {
    condition = (
      length(var.cloud_sql_client_apps) == length(distinct(var.cloud_sql_client_apps)) &&
      alltrue([for a in var.cloud_sql_client_apps : can(regex("^[a-z0-9]([a-z0-9-]{0,47}[a-z0-9])?$", a))])
    )
    error_message = "cloud_sql_client_apps には重複のない英小文字・数字・ハイフン（1〜49 文字）のアプリ名を指定してください。"
  }
}

variable "cloud_sql_app_instances" {
  type        = map(list(string))
  description = "Optional per-app allowlist of Cloud SQL instance IDs (e.g. { robopolice = [\"wax100-db\"] }) used as an IAM Condition on google_project_iam_member.app_cloud_sql_client. Apps omitted from this map keep project-wide roles/cloudsql.client compatibility."
  default     = {}

  validation {
    condition = alltrue([
      for app, insts in var.cloud_sql_app_instances :
      can(regex("^[a-z0-9]([a-z0-9-]{0,47}[a-z0-9])?$", app)) &&
      length(insts) >= 1 &&
      length(insts) <= 10 &&
      length(insts) == length(distinct(insts)) &&
      alltrue([for i in insts : can(regex("^[a-z]([a-z0-9-]{0,96}[a-z0-9])?$", i))])
    ])
    error_message = "cloud_sql_app_instances のキーはアプリ名（1〜49 文字）、値は重複のない 1〜10 件の Cloud SQL インスタンス ID（英小文字・数字・ハイフン）で指定してください。"
  }
}

# =============================================================================
# Cloudflare Access 保護対象アプリ（管理 UI 等の認証委譲）
# =============================================================================

variable "access_protected_apps" {
  type = map(object({
    name           = optional(string)
    hostname       = optional(string)
    protect_dev    = optional(bool, false)
    bypass_paths   = optional(list(string), [])
    allowed_emails = optional(list(string), [])
  }))
  description = "Map of application hosts protected by Cloudflare Access (Zero Trust) and cloudflared origin JWT verification before routing to ingress-nginx. Omitting hostname defaults to <key>.<apps_domain>. Setting protect_dev = true also protects dev-<key>.<apps_domain> with the same policy and bypass_paths. Empty allowed_emails reuses platform_admin_emails. bypass_paths supports exact paths (/youtube/websub) and prefix wildcards (/webhooks/*; subpaths are restricted to [A-Za-z0-9/_-]* at cloudflared to block dot/percent path traversal)."
  default = {
    robopolice = {
      name         = "RoboPolice Dashboard"
      bypass_paths = ["/youtube/websub"]
      protect_dev  = true
    }
  }

  validation {
    condition     = alltrue([for k, _ in var.access_protected_apps : can(regex("^[a-z0-9]([a-z0-9-]{0,47}[a-z0-9])?$", k))])
    error_message = "access_protected_apps のキーは英小文字・数字・ハイフンのみ 1〜49 文字で指定してください。"
  }

  validation {
    condition = alltrue([
      for _, v in var.access_protected_apps :
      v.hostname == null || can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", v.hostname))
    ])
    error_message = "access_protected_apps の hostname を明示する場合は有効な FQDN（例: robopolice.wax100.io）で指定してください。"
  }

  validation {
    condition = alltrue([
      for k, v in var.access_protected_apps :
      v.protect_dev ? (!startswith(k, "dev-") && (v.hostname == null ? true : !startswith(v.hostname, "dev-"))) : true
    ])
    error_message = "access_protected_apps で protect_dev = true を指定する場合、キーおよび hostname に dev- 接頭辞は付けられません。"
  }

  validation {
    condition = alltrue([
      for v in values(var.access_protected_apps) :
      length(v.bypass_paths) == length(distinct(v.bypass_paths)) &&
      alltrue([
        for p in v.bypass_paths :
        !strcontains(p, "..") && !strcontains(p, "//") && (
          (can(regex("^/[A-Za-z0-9/_-]+$", p)) && !endswith(p, "/")) ||
          can(regex("^/[A-Za-z0-9/_-]+/\\*$", p))
        )
      ])
    ])
    error_message = "access_protected_apps の bypass_paths は完全一致パス（例: /youtube/websub）または前方一致パス（例: /webhooks/*）で重複なく指定してください。"
  }

  validation {
    condition = alltrue([
      for v in values(var.access_protected_apps) :
      alltrue([
        for e in v.allowed_emails :
        can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", e))
      ])
    ])
    error_message = "access_protected_apps の allowed_emails には example@example.com の形のメールアドレスだけを指定してください。"
  }
}

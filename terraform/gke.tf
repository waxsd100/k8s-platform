# =============================================================================
# GKE クラスタ本体（Standard / ゾーン / STABLE チャンネル）
# =============================================================================
resource "google_container_cluster" "primary" {
  name                = var.cluster_name
  location            = var.zone
  deletion_protection = true

  # VPCとサブネット
  network    = google_compute_network.vpc_network.id
  subnetwork = google_compute_subnetwork.subnet_main.id

  # デフォルトノードプールの削除
  remove_default_node_pool = true
  initial_node_count       = 1

  # 作成直後に消す default pool も専用 SA で作る（Compute Engine の既定 SA に
  # 権限を足さずに済むように）。default pool は消えるので、以降の差分は無視する。
  node_config {
    service_account = google_service_account.gke_node.email
    oauth_scopes    = local.node_oauth_scopes
  }

  # Dataplane V2。NetworkPolicy を実際に効かせるために必要
  # （addons/kubevela/base/networkpolicy.yaml、components/infrastructure/velaux/base/networkpolicy.yaml、
  # addons/kyverno/base/clusterpolicy-environment-isolation.yaml 等）。
  # 作成後は変更できない（変えるとクラスタの作り直し）。
  # NOTE: 各ノードに anetd (Cilium) の DaemonSet が載る。
  datapath_provider = "ADVANCED_DATAPATH"

  # クラスタ内の名前解決は Cloud DNS for GKE に任せ、kube-dns を動かさない。
  # kube-dns は 2 本で CPU 540m を要求し、Spot の taint を許容しないので system-pool
  # （e2-medium の割り当て枠は 1 台 940m）にしか載らない。各ノードの常駐 Pod だけで
  # 約 500m を使うため、kube-dns があると system-pool が 3 台に増えて減らなくなる。
  #
  # この設定の変更は in-place だが、これだけでは軽くならない（GKE の仕様）:
  #   - Pod が Cloud DNS を使うのは、ノードプールが新しい版に上がってから
  #     （同じ版への upgrade では切り替わらない）
  #   - kube-dns は動き続けるので、全プールが切り替わった後に手で 0 本にする
  # 手順は docs/GKE_SETUP_GUIDE.md の 8.10。スコープは後から変えられない（変えるとクラスタの作り直し）。
  dns_config {
    cluster_dns       = "CLOUD_DNS"
    cluster_dns_scope = "CLUSTER_SCOPE"
    # API が既定の cluster.local を返すと、空の設定との差分が plan のたびに出るので明示する
    cluster_dns_domain = "cluster.local"
  }

  # コントロールプレーンへの到達経路
  # 管理者の kubectl は DNS ベースエンドポイントを使い、認可は IAM で行う
  # （container.clusters.connect）。クラスタ内の何にも依存しないため、
  # cloudflared やノードの状態に関係なく到達できる。
  control_plane_endpoints_config {
    dns_endpoint_config {
      allow_external_traffic = var.enable_dns_endpoint_external
    }
  }

  # プライベートクラスタ設定
  # enable_private_endpoint = true でコントロールプレーンの外部 IP エンドポイントを
  # 無効化する。IP 経由で触れるのは VPC 内部からだけになる。
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = var.private_control_plane_only
    master_ipv4_cidr_block  = var.master_ipv4_cidr_block
  }

  # IPエイリアス設定
  ip_allocation_policy {
    cluster_ipv4_cidr_block  = var.pods_cidr
    services_ipv4_cidr_block = var.services_cidr
  }

  # マスター承認ネットワーク
  # 既定では 1 件も許可しない（= 公開エンドポイント経由のアクセスを塞ぐ）。
  # 固定 IP から直接触りたい場合のみ master_authorized_cidrs に追加する。
  # GKE 1.35+ / google provider 8.x では enable_private_endpoint = true と併用すると
  # private_endpoint_enforcement_enabled が既定で true になり、空の cidr_blocks のままだと
  # プライベートエンドポイントへの通信（ノード→コントロールプレーン）まで遮断されて
  # クラスタが STATUS: ERROR になるため、明示的に false とする。
  master_authorized_networks_config {
    private_endpoint_enforcement_enabled = false
    dynamic "cidr_blocks" {
      for_each = var.master_authorized_cidrs
      content {
        cidr_block   = cidr_blocks.value.cidr_block
        display_name = cidr_blocks.value.display_name
      }
    }
  }

  release_channel {
    channel = "STABLE"
  }

  # 自動アップグレードは日本時間の土曜・日曜の 15:00〜23:00 に限る（UTC の土曜・日曜 06:00〜14:00 の 8 時間）。
  # 毎晩のバックアップ群（UTC 18:17〜23:30）や日曜の restic-maintenance（UTC 03:00）と重ならない時間帯を選んでいる。
  # GKE は 32 日間で合計 48 時間以上の枠を要求するので、週 2 回 × 8 時間にしている。
  maintenance_policy {
    recurring_window {
      start_time = "2026-01-03T06:00:00Z"
      end_time   = "2026-01-03T14:00:00Z"
      recurrence = "FREQ=WEEKLY;BYDAY=SA,SU"
    }
  }

  # 垂直 Pod 自動スケーリング (VPA)。プラットフォームの requests を実測から見直すために、
  # 推奨値だけを出させる（updateMode: Off。components/infrastructure/vpa-recommendations）。
  # Pod を書き換えないので、有効にしても挙動は変わらない。
  vertical_pod_autoscaling {
    enabled = true
  }

  # Workload Identity 連携
  workload_identity_config {
    workload_pool = local.wi_pool
  }

  lifecycle {
    ignore_changes = [
      initial_node_count,
      node_config,
    ]
  }

  # GCS FUSE CSI ドライバ: restic のリポジトリ（gs://wax100-platform）を
  # rest-server と restic-maintenance にマウントする（storage.tf / backup.tf）。
  addons_config {
    gcs_fuse_csi_driver_config {
      enabled = true
    }
  }

  # ロギングとモニタリング
  # Spot 回収や履歴整理で Pod が消えた後も、バックアップ・昇格 Job や本番 Pod の標準出力ログを追えるよう
  # WORKLOADS も有効にする。Cloud Logging の無料枠（50 GiB/月）を超えないよう、下の除外フィルタ
  # （google_logging_project_exclusion.exclude_noisy_dev_container_logs）と対で運用する。
  logging_config {
    enable_components = ["SYSTEM_COMPONENTS", "WORKLOADS"]
  }
  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS"]
    # GKE 1.27 以降の Standard クラスタは Managed Service for Prometheus の
    # マネージド収集が既定で有効になり、collector DaemonSet が全ノード
    # （system-pool を含む）に載る。今は使わないので明示的に切る。
    # 必要になったら true にする。
    managed_prometheus {
      enabled = false
    }
  }

  # クラスタオートスケーリングプロファイル
  # OPTIMIZE_UTILIZATION: ノードの bin-packing を積極化し、アイドルノードを素早く削除
  #
  # NOTE: enabled = false で Node Auto-Provisioning (NAP) を無効にしている。
  #       NAP が有効だと、既存プールに収まらない Pod のために GKE が独自の
  #       ノードプール（Spot ではない通常 VM）を勝手に作りうるため。
  #       ノードプールは system / platform / apps の 3 つに限定する。
  #
  # NOTE: resource_limits は置かない。以前は cpu 16 / memory 64 を「保険」として
  #       書いていたが、この上限は **手動で作ったノードプールも含めた合計**に効く
  #       (GKE のドキュメント: "applies to the sum of CPU cores across all of the
  #       node pools in the cluster, including manually created node pools")。
  #       各プールの上限の合計は vCPU 18 (system 6 / platform 6 / apps 6)
  #       なので、16 だと全プールを使い切る前に黙って頭打ちになっていた。
  #       上限は各プールの max_node_count で管理する。
  cluster_autoscaling {
    enabled             = false
    autoscaling_profile = "OPTIMIZE_UTILIZATION"
  }

  # default pool のノードが gke-node SA で動くので、その権限を先に付けておく
  depends_on = [
    google_project_service.enabled_apis,
    google_project_iam_member.gke_node_roles,
  ]
}

# =============================================================================
# ノードプール
#
# 3 プールとも共通:
#   - ノード SA は最小権限の専用 SA (iam.tf の gke-node)。
#     Compute Engine の既定 SA は Editor を持ちうるため使わない。apps-pool には
#     利用者が VelaUX（KubeVela）経由で投入した任意のコンテナが載る。
#   - management を明示する。書かないとプロバイダは設定を送らず GKE API の既定値任せになる。
#     NotReady になったノードを GKE が作り直す (auto_repair) ことを確実にするため。
#   - max_surge = 1 / max_unavailable = 0 で、アップグレード時は 1 台足してから入れ替える。
#   - node_count は autoscaling と併用しない。併用するとオートスケーラが増やした
#     ノードを次の plan が「余分」と判断し、apply で落としてしまう。
#   - Spot プールには cloud.google.com/gke-spot=true:NoSchedule の taint を付け、
#     toleration を持たない Pod を載せない（注入は Kyverno が行う）。
#   - セキュアブートを有効にする（shielded_instance_config）。署名の無いカーネルモジュールや
#     ブートローダを読み込ませず、ノードに入られても起動経路に居座られにくくする。
#     変更はノードプールの作り直しになる。
# =============================================================================

locals {
  node_oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  node_pool_defaults = {
    disk_type       = "pd-standard"
    disk_size_gb    = 30
    max_surge       = 1
    max_unavailable = 0
  }
}

# システム用ノードプール（通常 VM）
# 停止を許容しないもの: kube-system、cloudflared、ingress-nginx。
resource "google_container_node_pool" "system_pool" {
  name     = "system-pool"
  cluster  = google_container_cluster.primary.name
  location = var.zone

  # 作成時の台数。書かないとプロバイダは 0 台で作る（expandNodePool の既定値）。
  # オートスケーラは最小台数まで自分からは増やさない（"Lower than the minimum you
  # specified: Cluster autoscaler scales up to provision pending pods"）ので、
  # 停止を許容しない system は最初から最小の 1 台で立てる。
  initial_node_count = 1

  autoscaling {
    total_min_node_count = 1
    total_max_node_count = 3
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  upgrade_settings {
    max_surge       = local.node_pool_defaults.max_surge
    max_unavailable = local.node_pool_defaults.max_unavailable
  }

  node_config {
    service_account = google_service_account.gke_node.email
    oauth_scopes    = local.node_oauth_scopes

    machine_type = var.system_pool_machine_type
    disk_type    = local.node_pool_defaults.disk_type
    disk_size_gb = local.node_pool_defaults.disk_size_gb
    labels = {
      workload-type = "system"
      node-pool     = "system-pool"
    }
    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }
}

# プラットフォーム用ノードプール（Spot / 単一プール）
# KubeVela (vela-core / VelaUX), Config Sync, Kyverno, External Secrets, Reloader, 昇格・スナップショット用。
# （cloudflared と ingress-nginx は停止を許容しないため system-pool に置いている）
# taint により、toleration を持たない一般のアプリ Pod は載らない。
#
# NOTE: 以前は xs/sm/md/lg の 4 ティアに分けていたが、単一プールに戻した。
#       Cluster Autoscaler は「A プールを空けるために B プールを増やす」ことを
#       しない。縮退の判定は **今あるノード**に載せ替えられるかだけで行う。
#       そのため最小 0 のプールが並んでいると、いったん各プールに散った Pod を
#       寄せ直す経路が無く、Spot の回収でプールが入れ替わるたびにノードが
#       増える一方になり、全プールが上限に張り付いたまま戻らなくなる。
#       プールを 1 つにすれば同一プール内で自由に載せ替えられ、素直に縮退する。
#
#       常駐 Pod の要求合計は概ね cpu 650m / memory 1.5Gi。e2-custom-2-4096
#       (cpu 2 / memory 4Gi) なら通常時 1 台に収まる。
resource "google_container_node_pool" "platform_pool" {
  name     = "platform-pool"
  cluster  = google_container_cluster.primary.name
  location = var.zone

  # 最小の 1 台で立てる（理由は system-pool と同じ）。apps-pool は 0 台から始めてよい。
  initial_node_count = 1

  autoscaling {
    total_min_node_count = 1
    total_max_node_count = var.platform_pool_max_nodes
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  upgrade_settings {
    max_surge       = local.node_pool_defaults.max_surge
    max_unavailable = local.node_pool_defaults.max_unavailable
  }

  node_config {
    service_account = google_service_account.gke_node.email
    oauth_scopes    = local.node_oauth_scopes

    machine_type = var.platform_pool_machine_type
    spot         = true
    disk_type    = local.node_pool_defaults.disk_type
    disk_size_gb = local.node_pool_defaults.disk_size_gb
    labels = {
      workload-type = "platform"
      node-pool     = "platform-pool"
    }
    taint {
      key    = "cloud.google.com/gke-spot"
      value  = "true"
      effect = "NO_SCHEDULE"
    }
    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }
}


# アプリケーション用ノードプール（Spot）
# KubeVela（VelaUX / GitOps）がデプロイするアプリケーションの実行先。
#
# KubeVela（VelaUX / GitOps）が生成する Pod は toleration も nodeSelector も持たないが、
# Kyverno の ClusterPolicy (clusterpolicy-app-scheduling.yaml) が
# アプリ用 Namespace の Pod に対して
#   nodeSelector: workload-type=app
#   toleration : cloud.google.com/gke-spot
# を注入する。これにより
#   - アプリは system-pool / platform-pool に載らない
#   - Spot ノードを使うのでコストを抑えられる
# の両方を満たす。
#
# GKE Sandbox（gVisor）を有効にしている。dev（VelaUX で作成した Namespace）の Pod は Kyverno が
# runtimeClassName: gvisor を付け、ノードのカーネルとの間にもう 1 段のカーネル（gVisor）を挟んで
# 動かす。dev のコンテナが破られても、同じノードの本番の Pod やノードには直接届かない。
# 本番の Pod は通常どおり（gVisor なし）動かし、GKE が付ける sandbox.gke.io/runtime=gvisor の
# taint は Kyverno が付ける toleration で許容する。ノードを分けないので費用は変わらない。
# sandbox_config の変更はノードプールの作り直しになる（数分、アプリが止まる）。
resource "google_container_node_pool" "apps_pool" {
  name     = "apps-pool"
  cluster  = google_container_cluster.primary.name
  location = var.zone

  autoscaling {
    total_min_node_count = 0
    total_max_node_count = var.apps_pool_max_nodes
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  upgrade_settings {
    max_surge       = local.node_pool_defaults.max_surge
    max_unavailable = local.node_pool_defaults.max_unavailable
  }

  node_config {
    service_account = google_service_account.gke_node.email
    oauth_scopes    = local.node_oauth_scopes

    machine_type = var.apps_pool_machine_type
    spot         = true
    disk_type    = local.node_pool_defaults.disk_type
    disk_size_gb = local.node_pool_defaults.disk_size_gb
    # GKE Sandbox は Container-Optimized OS（containerd）でしか動かない
    image_type = "COS_CONTAINERD"
    sandbox_config {
      type = "GVISOR"
    }
    labels = {
      workload-type = "app"
      node-pool     = "apps-pool"
    }
    taint {
      key    = "cloud.google.com/gke-spot"
      value  = "true"
      effect = "NO_SCHEDULE"
    }
    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }
}

# =============================================================================
# Cloud Logging 除外フィルタ（無料枠 50 GiB/月 の維持）
#
# GKE の WORKLOADS ログを有効にしたまま費用を増やさないため、基盤・本番以外の
# コンテナのログを取り込み時点で除外する。除外するのは次のどちらか。
#   - 重大度が WARNING 未満のログ
#   - 正常なヘルスチェック（kube-probe / GoogleHC かつ HTTP 400 未満）のアクセスログ
# 基盤の Namespace（kube-*・gke-*・gmp-*・config-management-*・vela-system・velaux-store・infra・kyverno・
# external-secrets・reloader・headlamp・dev-access・resource-group-system・default）と
# 本番（prod・prod-*）の Namespace のログは、重大度もヘルスチェックも問わず全て残る。
# 失敗したヘルスチェック（4xx/5xx）および dev の WARNING / ERROR 以上のログも残る。
# 基盤の Namespace を増やしたら、下の regex と promote.rb の RESERVED_NS_RE を合わせること。
# =============================================================================
resource "google_logging_project_exclusion" "exclude_noisy_dev_container_logs" {
  name        = "exclude-noisy-dev-container-logs"
  project     = var.project_id
  description = "Cloud Logging の無料枠（50 GiB/月）に収めるため、dev 用コンテナの WARNING 未満のログと正常なヘルスチェックを除外する"

  filter = <<-EOT
    resource.type="k8s_container"
    AND (
      NOT resource.labels.namespace_name=~"^(default|kube-.*|gke-.*|gmp-.*|config-management-.*|vela-system|velaux-store|infra|kyverno|external-secrets|reloader|headlamp|dev-access|resource-group-system|prod|prod-.*)$"
      AND (
        severity < WARNING
        OR (httpRequest.userAgent=~"^(kube-probe/|GoogleHC/)" AND httpRequest.status < 400)
      )
    )
  EOT

  depends_on = [google_project_service.enabled_apis]
}

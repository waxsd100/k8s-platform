# 低コスト GKE 運用 アーキテクチャ設計書

本プラットフォームは「GKE を動かし続けるための固定費をできるだけ削る」ことを前提に設計されています。ここでは、どこに固定費が発生し、本構成がそれをどう回避しているかを整理します。

## 1. ロードバランサの固定費を回避する (Cloudflare Tunnel)

Kubernetes の `Ingress` や `type: LoadBalancer` の Service を作ると、GCP 側に転送ルールが自動生成され、**トラフィックがゼロでも課金**されます。

| 方式                                                                   | 転送ルール料金                | 月額換算      | 備考                                |
| :--------------------------------------------------------------------- | :---------------------------- | :------------ | :---------------------------------- |
| グローバル外部 ALB（GKE Ingress / Gateway）                            | 最初の 5 ルールまで $0.025/時 | 約 $18/ルール | HTTP と HTTPS で 2 ルールになると倍 |
| 外部パススルー NLB（ingress-nginx を `type: LoadBalancer` にした場合） | 同上                          | 約 $18        |                                     |
| **Cloudflare Tunnel + ClusterIP の ingress-nginx（本構成）**           | **なし**                      | **$0**        | 外部 IP もロードバランサも作らない  |

`cloudflared` はクラスタ内から Cloudflare へアウトバウンド接続を張るため、インバウンド用の外部 IP が一切不要です。データ処理料金（$0.008/GiB）も発生しません。

ingress-nginx は置いていますが **`type: ClusterIP`** です。GCP のロードバランサは作られないため固定費はゼロのまま、ホスト名による振り分けだけを担当します。Cloudflare 側は `*.wax100.io` を 1 ルールで nginx に流すだけなので、**アプリを増やしても Cloudflare の設定もコストも増えません**。アプリは `Ingress` を 1 つ持てば公開されます。

出典: [Cloud Load Balancing pricing](https://cloud.google.com/load-balancing/pricing)

## 2. Spot VM とゼロスケール

ノードは `system-pool` を除いてすべて Spot VM です。Spot は通常料金より大幅に安い代わりに、GCP 側の都合で予告付き（30 秒）で停止されます。

- **`apps-pool`（統合 Spot プール）**: 最小 1 台・最大 2 台（`e2-standard-2`、2 vCPU / 8 GiB・割当可能 約 1,930m CPU / 6.1 GiB RAM）。旧 `platform-pool` を統合し、KubeVela（`vela-core` / `velaux-server`）・Config Sync・Kyverno・ESO・Reloader・バックアップ基盤と、dev / 本番アプリ（`prod-*`）・`dev-access` を **Spot 1 台に同居**させます。
  - 以前は `xs`/`sm`/`md`/`lg` の 4 ティア（さらに直近は 3 プール）に分けていましたが、Cluster Autoscaler はプールを跨いで Pod を寄せ直せず、常駐 DaemonSet の固定費もプールごとに重なっていました。2 プール構成にすることで、通常時のノード数を **3 台 → 2 台（通常 1 + Spot 1）** に抑えています。
  - 役割の識別は Namespace ラベル `wax100.io/tier`（`platform` / `app`）で行い、メモリ逼迫時は基盤 Pod に付けた PriorityClass `platform-core`（500000）で一般アプリ Pod（0）より先に守ります。また、dev（無条件）と本番（`prod-*`、`wax100.io/sandbox: "false"` でオプトアウト可）の両方を gVisor（GKE Sandbox）で動かし、アプリ侵害時に同居する基盤 Pod・ホストカーネルへ届く経路を塞いでいます。
- **`system-pool`**: ここだけ通常 VM（最小 1 台・最大 2 台）。kube-system のコンポーネントが Spot の停止で巻き込まれるとクラスタ全体が不安定になり、GKE Sandbox 利用時は Sandbox 無効のプールが最低 1 つ必須のため残します。**外からの入口（cloudflared / ingress-nginx、各 1 本）もここに置きます**。1 レプリカずつにして必須 Anti-Affinity と PDB を外しているため、Cloud DNS 化後の `e2-medium` 1 台に収まります。
- **ノードのブートディスクはすべて `pd-standard`**: GKE の既定である `pd-balanced`（約 $0.12/GB/月）ではなく `pd-standard`（約 $0.05/GB/月）を全プールに明示し、ブートディスクの固定費を半額以下に抑えています。

統合 `apps-pool` に載る基盤部品は、自分で `nodeSelector: workload-type=app`・`cloud.google.com/gke-spot` と `sandbox.gke.io/runtime=gvisor` の toleration・`priorityClassName: platform-core` を持っています（gVisor なし）。system-pool に載る cloudflared と ingress-nginx は toleration を持ちません。アプリの toleration・nodeSelector・gVisor 設定は Kyverno が Admission 時に注入します。

**Node Auto-Provisioning は無効**です。有効のままだと、既存プールに収まらない Pod のために GKE が Spot ではない通常 VM のノードプールを勝手に作り、想定外の課金につながります。

## 3. KubeVela / VelaUX 本体のコスト特性（外部 DB レス）

| 項目                                 | 内容                                                                                             | 目安                                                                |
| :----------------------------------- | :----------------------------------------------------------------------------------------------- | :------------------------------------------------------------------ |
| VelaUX データストア (`velaux-store`) | Kubernetes API（`velaux-store` Namespace の ConfigMap）                                          | **外部 DB コスト $0**（Cloud SQL 不要）                             |
| `vela-core` + `velaux-server`        | `platform-pool`（Spot）上の 2 Deployment                                                         | requests 合計 **150m CPU / 256Mi memory**（limits 各 500m / 512Mi） |
| ビルダー用ノードプール               | なし（イメージビルドは GCP 完結の Cloud Build〔`terraform/app-builds.tf`〕または外部 CI で実施） | **常駐ノード費 $0**                                                 |

VelaUX は `--datastore-type=kubeapi` で動作し、プロジェクト・ターゲット・ユーザー等の管理データを `velaux-store` Namespace の ConfigMap として保持するため、**外部のマネージド PostgreSQL（Cloud SQL）にかかる月額固定費がゼロ**になります。さらにクラスタ内に特権ビルダー用のノードプールも持たないため、プラットフォーム全体が `platform-pool` の `e2-custom-2-4096` Spot 1 台に余裕をもって収まります。

## 4. 監視・ログのコスト

自前の kube-prometheus-stack は運用していません。Prometheus + Grafana を常駐させると、それだけで e2-medium 1 台分のメモリを消費します。

代わりに GKE 標準の `logging_config`（`SYSTEM_COMPONENTS` + `WORKLOADS`）と `monitoring_config`（`SYSTEM_COMPONENTS` のみ）を使い、Spot 回収や履歴整理で Pod が消えた後もバックアップ・昇格 Job や本番（`prod-*`）のログを追えるようにしています。Cloud Logging の無料枠（50 GiB/月）を超えないよう、`google_logging_project_exclusion` で `severity < WARNING` の dev 用コンテナ通常ログと、正常応答（`httpRequest.status < 400`）のヘルスチェックログだけを入口で除外しています（`WARNING` 以上のエラーやプローブ失敗ログは除外しません。dev のリアルタイムログは VelaUX の UI や `kubectl logs` から直接参照できます）。Google Managed Service for Prometheus（GMP）のマネージド収集は、GKE 1.27 以降の Standard クラスタでは**既定で有効**になり、collector の DaemonSet が全ノードに載ります。使っていないので `terraform/gke.tf` で明示的に無効（`managed_prometheus { enabled = false }`）にしています。より細かいメトリクスが必要になった段階で `true` にしてください（自前の Prometheus より安価です）。

## 5. 削減できていない固定費

正直に列挙しておきます。

- **`system-pool` の通常 VM 1 台**: e2-medium × 1（`system_pool_machine_type`）。ここを Spot にするとクラスタの安定性と引き換えになります。e2-small は GKE の部品だけで上限の 3 台に張り付き、メモリが足りなかったため使えません。台数と機種を変えないなら、確約利用割引（1 年）でさらに約 37% 下げられます。
- **Cloud NAT**: プライベートクラスタからの外部通信に必要。
- **Artifact Registry のストレージ**: OCI マニフェスト、アプリイメージ（`apps` リポジトリ）、リモートキャッシュの実体分。
- **dev と本番の二重稼働**: 昇格したアプリは `dev-<app>`（VelaUX 管理）と `prod-<app>`（Config Sync 管理）の両方で動かせます。dev が不要なら未昇格 Namespace は VelaUX UI から直接削除でき、昇格済み（`wax100.io/promote=true`）も管理者コンテキストから `kubectl delete ns <dev の Namespace>` で削除可能です（`app_build_triggers.<app>.prod_deploy_components` を使えば dev を止めたまま本番イメージを自動更新できます）。

## 6. コストを見張る仕組み

想定外の課金を防ぐため、GCP の予算アラートを設定し、閾値超過時に通知（または強制停止）できるようにしておくことを推奨します。ノードプールはすべて最大台数を明示的に上限設定しており（`apps_pool_max_nodes` など）、オートスケールが青天井にならないようにしています。

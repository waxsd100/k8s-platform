---
name: kubevela-app-deploy
description: Guide for naming, deploying, debugging, promoting to production, and cleaning up applications on this GKE KubeVela / VelaUX platform (k8s-platform). Use whenever the user asks how to create or configure a new app, project, target, environment, secret, ingress, database, or prod promotion on VelaUX.
---

# KubeVela / VelaUX アプリ作成・運用ガイド（k8s-platform）

このスキルは、`waxsd100/k8s-platform` 上の KubeVela（`vela-core` 1.12）＋ VelaUX で新しいアプリを設計・作成・本番昇格・片付けする際の標準手順と制約をまとめたものです。

ユーザーが新しいアプリ名（例: `RoboPolis`）を挙げて作り方を聞いてきたら、下の規則に沿って `<app>` を具体的な小文字ケバブケース（例: `robopolis`）へ当てはめて案内してください。

## 1. プロジェクト・環境・ターゲットの役割と使い分け

| 概念                                | 役割                                                 | この基盤での標準ルール                                                                                       |
| :---------------------------------- | :--------------------------------------------------- | :----------------------------------------------------------------------------------------------------------- |
| **プロジェクト（Project）**         | チーム・権限（RBAC）・Configs / Pipelines の管理境界 | 既定の **`Develop`** を使う（新設不要）。本番閲覧は自動連携される **`Production (GitOps Read-Only)`** を使う |
| **ターゲット（Delivery Target）**   | 配置先の実体（`Cluster + Namespace`）                | アプリごとに **`dev-<app>`** を 1 つ作成（クラスター `local`、Namespace `dev-<app>`）                        |
| **環境（Environment）**             | Application のデプロイ先（Target の束）              | アプリごとに **`dev-<app>`** を 1 つ作成し、Target `dev-<app>` と Namespace `dev-<app>` を紐付ける           |
| **アプリケーション（Application）** | ワークロード・DB・トレイトを束ねたアプリ本体         | 名前 **`<app>`** として環境 `dev-<app>` へデプロイ（本体＋同居 DB 等を 1 Application にまとめてよい）        |

> 個人・少人数運用では **`Develop` プロジェクト 1 つ**で全開発アプリを管理して問題ありません。別の権限境界や Configs/Secret スコープを分離したい場合のみ新設します。

## 2. 命名規則（必須制約）

`vela-promote` は **Dev Namespace 名 `dev-<app>` から先頭の `dev-` を除いた文字列** を `<app>` として本番 Namespace・Git パス・URL を自動生成します。

| 項目                       | 命名ルール                                             | 例（RoboPolis）                                 |
| :------------------------- | :----------------------------------------------------- | :---------------------------------------------- |
| `<app>` 名                 | 英小文字・数字・ハイフンのみ、1〜49 文字（予約名不可） | `robopolis`                                     |
| Dev Namespace              | `dev-<app>`                                            | `dev-robopolis`                                 |
| Target 名 / Environment 名 | `dev-<app>`（別名は任意）                              | `dev-robopolis`（別名: `RoboPolis Dev`）        |
| Application 名             | `<app>`（別名は任意）                                  | `robopolis`（別名: `RoboPolis`）                |
| Dev 公開 URL（任意）       | `dev-<app>.wax100.io`（`dev-` 接頭辞＋1 階層下必須）   | `dev-robopolis.wax100.io`                       |
| 本番 Namespace（自動）     | `prod-<app>`                                           | `prod-robopolis`                                |
| 本番公開 URL（自動）       | `<app>.wax100.io`                                      | `robopolis.wax100.io`                           |
| 本番 GitOps パス（自動）   | `components/apps/<app>/{base,overlays/production}`     | `components/apps/robopolis/`                    |
| 本番 Secret Manager 名     | `prod-<app>_<secret名>-<key名>`                        | `prod-robopolis_robopolis-secret-DISCORD_TOKEN` |

### 使用禁止の予約名・制約

- **予約アプリ名（使用不可）**: `vela`, `velaux`, `kubevela`, `dashboard`, `backup`, `infra`, `kyverno`, `headlamp`, `reloader`, `dev-access`, `default`, `prod`, `www`, `dev`
- **禁止 Namespace**: `default`, `develop`, `prod`, `prod-*`, `kube-*`, `gke-*`, `gmp-*`, `config-management-*`, `resource-group-system`, `infra`, `kyverno`, `external-secrets`, `reloader`, `headlamp`, `dev-access`, `vela-system`, `velaux-store`
- **URL 階層**: Cloudflare Universal SSL は `*.wax100.io` の **1 階層下のみ** 有効。`<app>.dev.wax100.io` のような多段サブドメインは Kyverno（`ingress-hosts-by-environment`）が拒否します。

## 3. 新規アプリ作成手順（VelaUX UI）

### Step 1: 配信ターゲットを作成

左メニュー **「配信ターゲット」→「新規作成」**:

- **名前**: `dev-<app>`（別名: 任意）
- **プロジェクト**: `Develop`
- **クラスター**: `local`
- **Namespace**: プルダウン右の **「新規作成」** ボタン → `dev-<app>` を作って選択
  - 作成時に Kyverno（`label-velaux-created-dev-namespace`）が自動で `usage.oam.dev/runtime=target` を付与し、gVisor（GKE Sandbox）・`apps-pool` 配置・ネットワーク隔離・`wax100-dev` 権限が即座に有効化されます。
- **共有変数**: **OFF のまま**（本基盤は Terraform Controller アドオン不使用のため未入力でよい）

### Step 2: 環境を作成

`Develop` プロジェクト → **「環境」→「新規作成」**:

- **名前**: `dev-<app>`（別名: 任意）
- **Namespace**: `dev-<app>`
- **ターゲット**: `dev-<app>` を選択

### Step 3: 機密情報（Secret）を作成（`kubectl` 不要・必要な場合のみ）

API キー・Bot トークン・DB パスワード等を環境変数や ConfigMap に平文直書きすると、本番昇格時に `vela-promote` の機密スキャナが検知して昇格を停止します。先に Dev Namespace へ Kubernetes Secret を作成してください。

**VelaUX UI から作成（標準・`kubectl` 不要）**:

- アプリ作成前: 左メニュー **「環境一覧」** → 対象環境 `dev-<app>` の **南京錠アイコン（シークレット）** → **「シークレット作成」**
- アプリ作成後: 対象アプリ → 環境 `dev-<app>` → **「シークレット」タブ** → **「シークレット作成」**（コンポーネントが参照中の未作成シークレット・不足キーがあれば自動で補完ボタンが出ます）
- 既知のキーは **プリセット（PostgreSQL / MySQL / MariaDB / MongoDB / Redis / Valkey / RabbitMQ / Meilisearch / Qdrant / RustFS (S3)・ランダムパスワード自動生成）**・**「GitHub `.env.example` 取得」**（`owner/repo` 指定で機密キーを自動抽出）・**「`.env` から一括入力」**・各行の **ランダム生成ボタン** で入力できます。

（`kubectl` で作成したい場合は `kubectl --context wax100-dev -n dev-<app> create secret generic <app>-secret --from-literal=API_KEY='...'` も引き続き使えます。）

コンポーネント側からはコンポーネントの `env` プロパティの `valueFrom.secretKeyRef`（または `storage.secret`）で参照します（`env` トレイトは平文専用のため不可）。

### Step 4: アプリケーションを作成

`Develop` プロジェクト → **「アプリケーション」→「新規作成」**:

- **名前**: `<app>` / **環境**: `dev-<app>`
- **DB / ミドルウェアの追加（1 クリック）**: コンポーネント画面の **「サービスをクイック追加」** から **12 種**（PostgreSQL 18 / MySQL 8.0 / MariaDB 11 / MongoDB 8 / Redis 7・8 / Valkey 8 / NATS 2 / RabbitMQ 4 / Meilisearch / Qdrant / RustFS (S3) / Mailpit）を個別に 1 クリック追加できます（パスワード・API キー用 Secret・`standard-rwo` PVC・内部 Service・計 9 サービスの拡張／プラグイン選択まで自動構成、作成後の拡張編集にも対応）。
- **アプリコンポーネントの環境変数自動入力・`${{...}}` 参照**: コンポーネント作成・編集画面の **「環境変数を自動入力」** バーから、同一アプリ内の各サービス接続変数（`PG*` / `MYSQL_*` / `MONGO_*` / `REDIS_*` / `NATS_*` / `RABBITMQ_*` / `MEILI_*` / `QDRANT_*` / `S3_*` / `SMTP_*`）および環境 Secret の全キーを 1 クリックで `env:` へ流し込めます。さらに **「`${{...}}` 参照 / `.env` 入力」** で `REDIS_PASSWORD="${{Redis.REDIS_PASSWORD}}"` や `BOT_TOKEN="${{Secret.<secret名>.BOT_TOKEN}}"` のような参照変数を Kubernetes の `secretKeyRef` / `$(VAR)` へ安全に自動変換できます。
- コンテナイメージは事前に push 済みのものを使用（クラスタ内にビルダーは置かない）。
  - **GCP 完結 / Private リポ（推奨）**: `terraform/app-builds.tf`（`var.app_build_triggers`）にリポジトリを登録すると、Cloud Build が自動で `asia-northeast1-docker.pkg.dev/wax100/apps/<app>:{latest,sha-<commit>}` へ push し、GKE ノードが `imagePullSecrets` なしで pull できます。
  - **Public イメージ**: Docker Hub / GHCR（`ghcr.io` は Public のみ `ghcr-cache` 経由で pull 可）もそのまま指定可能。

#### 利用可能な厳選 48 定義（Application 43 定義・昇格対象 41 定義＋Ingress 変換 2 種）

- **ComponentDefinition（5 種）**:
  - `webservice`: HTTP/Web サーバー・API（外部公開や Service を伴う常駐アプリ）
  - `worker`: Discord Bot・キューワーカー等（外部公開不要の常駐プロセス）
  - `task`: 1 回実行ジョブ（マイグレーション等）
  - `cron-task`: 定期バッチ（CronJob）
  - `statefulset`: DB（PostgreSQL / MySQL / MariaDB 等）や永続ステートを持つワークロード
- **TraitDefinition（全 25 種）**:
  - 公開（2 種・昇格時は本番 Ingress へ変換）: `gateway`, `ingress-1-20`（Dev は `dev-<app>.wax100.io` のみ）
  - 内部公開・設定: `expose`, `env`, `annotations`, `labels`, `command`, `lifecycle`, `startup-probe`
  - ストレージ: `storage`, `volumes`, `pvc`（`standard-rwo` のみ。`hostPath` / `manual` 等は禁止）
  - 拡張・制御: `scaler`, `hpa`, `cpuscaler`, `resource`, `k8s-update-strategy`, `init-container`, `sidecar`, `affinity`, `topologyspreadconstraints`, `hostalias`, `securitycontext`, `podsecuritycontext`, `service-account`（`privileges` 指定不可）
- **PolicyDefinition（6 種）**: `topology`（自 Namespace・`local` のみ）, `override`, `apply-once`, `read-only`, `garbage-collect`, `shared-resource`
- **WorkflowStepDefinition（7 種）**: `deploy`, `apply-component`, `apply-application`, `suspend`, `step-group`, `clean-jobs`, `print-message-in-status`
- **SourceDefinition（5 種、1.12+）**: `configmap-local`, `vela-config`, `vela-env`, `vela-app`, `vela-component`（CEL `$( )` 式を使う場合は Application に `app.oam.dev/cel-expressions: "true"` アノテーションを付与）

#### 補足・禁止事項

- **PostgreSQL 18 の永続化と拡張**: 公式 `postgres:18` を `statefulset`（`ports`: `5432` / `expose: true`）で配置し、`storage` トレイトの PVC マウント先は必ず **`/var/lib/postgresql`** にしてください（PG 18 の `PGDATA=/var/lib/postgresql/18/docker` 仕様のため `/var/lib/postgresql/data` は起動不可）。`pgvector` 等 19 種の拡張を使う場合は `annotations` トレイトで `wax100.io/postgres-extensions: "vector"` を付与してください。
- **使用不可（VAP が拒否）**: `k8s-objects` / `raw` / `ref-objects` / `vela-cli` / `apply-terraform-*` / `daemon` / `helm`、`app.oam.dev/{service-account-name,username,group}` アノテーション、`service-account` の `privileges`、他 Namespace や非 `local` クラスタ向けの `topology`、`hostPath` ボリューム、`type: ExternalName` Service。

## 4. Dev 環境のデバッグ（port-forward）

Dev の Pod はすべて gVisor（GKE Sandbox）で動くため直接の `kubectl port-forward` が使えません。中継スクリプトを使用してください（詳細は `docs/KUBEVELA_SETUP.md` §7）。

```bash
# macOS / Linux / WSL / Cloud Shell
bash hack/dev-port-forward.sh dev-<app> <Service名> <ポート> [ローカルポート]
# 例: bash hack/dev-port-forward.sh dev-robopolis postgres 5432
```

```powershell
# Windows PowerShell
.\hack\dev-port-forward.ps1 dev-<app> <Service名> <ポート> [ローカルポート]
# 例: .\hack\dev-port-forward.ps1 dev-robopolis postgres 5432 -Context wax100-dev
```

## 5. 本番への昇格（`vela-promote`）

Dev で動作確認できたら、管理者コンテキストで Dev Namespace にラベルを付けます（毎時 15 分に自動で本番用 PR が生成されます）。

```bash
# 基本: 本番昇格を有効化
kubectl --context wax100-admin label ns dev-<app> wax100.io/promote=true

# Dev に Ingress/gateway が無く、本番だけ https://<app>.wax100.io で公開したい場合
kubectl --context wax100-admin label ns dev-<app> wax100.io/public=true

# Discord Bot 等、2 台同時起動で壊れる構成を 1 台・Recreate 固定で昇格したい場合
kubectl --context wax100-admin label ns dev-<app> wax100.io/single-replica=true
```

- **Dev 専用コンポーネントの昇格除外＆既存 Cloud SQL 接続（オプトイン）**:
  - Dev ではローカル DB を同じ Application に同居させつつ本番だけ外部 DB（既存 Cloud SQL 等）に繋ぐ場合は、該当コンポーネントの `annotations` または `labels` トレイトに **`wax100.io/dev-only: "true"`** を付与すると本番昇格時に自動除外されます。
  - 本番からプロジェクト内の既存 Cloud SQL インスタンスへ静的鍵なしで接続する場合は、`terraform/variables.tf`（または `terraform/terraform.tfvars`）の **`cloud_sql_client_apps`** へ `<app>` を追加して `terraform apply` します（Workload Identity Federation で `prod-<app>/cloud-sql-proxy` ServiceAccount へ `roles/cloudsql.client` を付与）。本番の `components/apps/<app>/overlays/production/` に Cloud SQL Auth Proxy の Deployment / ServiceAccount を配置します。
- **管理ダッシュボード・社内ツールの Cloudflare Access 保護（汎用）**: アプリ側に認証を持たない Web ダッシュボード等を公開する場合は、`terraform/variables.tf`（または `terraform/terraform.tfvars`）の **`access_protected_apps`** にアプリを追加して **先に `terraform apply`** します（`hostname` 省略で `<app>.wax100.io`、`protect_dev = true` で `dev-<app>.wax100.io` も自動保護、`bypass_paths` で `/youtube/websub` や `/webhooks/*` のみ認証除外、`allowed_emails` でアプリ固有メール許可も可能）。Cloudflare Access 適用後に Ingress（`/`）を公開することで無認証露出ゼロを保てます。
- **Dev 停止中でもアプリ push から本番イメージを自動更新（汎用）**: `terraform/variables.tf`（または `terraform/terraform.tfvars`）の `app_build_triggers.<app>.prod_deploy_components` にコンポーネント名（例: `["robopolice-app"]`）を指定すると、Cloud Build のイメージ push 直後に `components/apps/<app>/base/application.yaml` と `_result.json` を `:sha-<commit>` へ更新します（既存の `vela-promote-github-token` を共用）。`prod_deploy_mode = "pr"`（既定）でローリング PR（`chore/bump-<app>-image`）作成・更新、`prod_deploy_mode = "direct"` で PR を作らず `main` へ fast-forward コミットして即自動反映できます。

毎時 15 分を待たずに即時実行する場合:

```bash
kubectl --context wax100-admin create job --from=cronjob/vela-promote vela-promote-manual -n infra
kubectl --context wax100-admin logs -n infra job/vela-promote-manual -f
```

生成された PR の案内に従って Secret Manager へ `prod-<app>_<secret>-<key>` を登録してマージすると、Config Sync が `prod-<app>` へ同期し、VelaUX の **`Production (GitOps Read-Only)`** プロジェクトから状態・トポロジ・ログを閲覧できるようになります。

## 6. 片付け（削除手順）

1. **未昇格の Dev 環境（`wax100.io/promote=true` なし）**: VelaUX UI の **「環境」** または **「配信ターゲット」** 画面から、Kubernetes Namespace（`dev-<app>`）ごと直接削除できます（環境・ターゲット削除後に残った未使用 Dev Namespace も画面上部のバナーから 1 クリック削除可能）。
2. **昇格済みの Dev Namespace（`wax100.io/promote=true` あり）**: 本番昇格中の誤削除を防ぐため VelaUX UI からの削除は VAP / Kyverno が拒否します。Dev を完全に片付ける場合は Headlamp（`dashboard.wax100.io`）または管理者コンテキストから削除してください（本番の `prod-<app>` は `components/apps/<app>/` を削除する PR で外します）。

```bash
kubectl --context wax100-admin delete ns dev-<app>
```

> 同じアプリ名で作り直すだけであれば Namespace を消さずに Target 削除だけで再利用できます。

# GKE クラスタ構築手順書

ゼロからプラットフォームを立ち上げる手順です。**インフラは Terraform が構築し、クラスタ内のマニフェストは Config Sync が同期します。** 手動の `gcloud` 操作は、Terraform で扱えない箇所（ブラウザ認証が必要な Cloud Build の GitHub 接続、Secret の中身の登録）に限定しています。

`gcloud` / `terraform` / `kubectl` のコマンド例は PowerShell 前提です（行継続はバッククォート`` ` ``）。一方、`cargo make`（`Makefile.toml`）と `hack/*.sh` は `bash` / `ruby` / `jq` 前提のため、macOS・Linux・WSL または Cloud Shell の bash で実行してください。

## 1. 前提条件

| 項目                | 内容                                                                                                                                 |
| :------------------ | :----------------------------------------------------------------------------------------------------------------------------------- |
| GCP プロジェクト    | `wax100`（`terraform/variables.tf` の `project_id`）                                                                                 |
| リージョン / ゾーン | `asia-northeast1` / `asia-northeast1-a`                                                                                              |
| 必要ツール          | `gcloud`, `terraform` (>= 1.5), `kubectl`, `kustomize` (v5), `helm` (4.3.0), `yq`, `kubeconform`, `cargo-make`, `bash`, `ruby`, `jq` |
| 必要権限            | プロジェクトのオーナー、または相当する IAM 権限                                                                                      |
| ドメイン            | Cloudflare で管理しているゾーン（例: `wax100.io`）                                                                                   |

> CI（Cloud Build / GitHub Actions）は kustomize **5.8.1**・helm **4.3.0**・yq **4.53.6**・kubeconform **0.8.0**・terraform **1.11.4** で検証・ハイドレートします。ローカルでも同じ版を
> 推奨します。kustomize 5.8.0 以降は、helm が生成したリソースに `namespace:` が効かなくなる
> 変更が入っています（本リポジトリでは明示的な `metadata.namespace` とパッチで吸収済み）。

```powershell
gcloud auth login
gcloud config set project wax100
gcloud auth application-default login
```

## 2. Terraform で構築する範囲

以下を Terraform が作ります。state は最初から GCS（`wax100-tfstate`）に置き（下の 2.1・2.3）、**apply は 2 段階**で行います — Cloudflare 関連は Secret Manager に API トークンを登録してからの 2 回目で作られます（§3）。

| ファイル               | 内容                                                                                                                                                                                                                      |
| :--------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `providers.tf`         | Terraform 本体とプロバイダの版固定、GCS バックエンド、Cloudflare API トークン取得と `check`                                                                                                                               |
| `variables.tf`         | プロジェクト・CIDR・マシンタイプ・Cloudflare・GitOps 等の入力変数と検証条件                                                                                                                                               |
| `outputs.tf`           | クラスタ名・VelaUX URL・ワークロード用バケット名・閲覧専用 SA・アプリ用レジストリ/イメージ/Webhook/Access 保護 URL の出力                                                                                                 |
| `apis.tf`              | 必要な GCP API の有効化                                                                                                                                                                                                   |
| `network.tf`           | VPC、サブネット、ファイアウォール、Cloud Router / NAT                                                                                                                                                                     |
| `gke.tf`               | GKE クラスタ本体、system / apps の 2 プール、Cloud Logging 除外フィルタ                                                                                                                                                   |
| `storage.tf`           | GKE のワークロードが使う唯一の GCS バケット `wax100-platform`（restic 専用。ソフト削除 30 日・`prevent_destroy`）                                                                                                         |
| `backup.tf`            | restic のリポジトリ（`gs://wax100-platform`）への権限、restic の鍵                                                                                                                                                        |
| `registry-cache.tf`    | Artifact Registry のリモートキャッシュ 4 種（60 日保持クリーンアップポリシー付き）                                                                                                                                        |
| `secrets.tf`           | Cloudflare API トークン・GitHub トークン等の静的 Secret の「器」、ESO のシークレット単位 IAM と GCS `DATA_READ` 監査ログ設定                                                                                              |
| `gitops.tf`            | Config Sync 用 Artifact Registry、Cloud Build トリガー、Fleet メンバーシップ                                                                                                                                              |
| `app-builds.tf`        | アプリ用 Private Artifact Registry (`apps`)、`app-builder-sa`、後処理スクリプト用 GCS バケット (`wax100-app-build-scripts`)、アプリ別ビルドトリガー（Dev Webhook 自動デプロイ・本番イメージ自動更新 `"pr"` / `"direct"`） |
| `cloudflare-access.tf` | VelaUX UI・Headlamp・Backrest・VelaUX Webhook Service Token および汎用保護アプリ (`access_protected_apps`) の Cloudflare Access 定義                                                                                      |
| `cloudflare-tunnel.tf` | Cloudflare Tunnel 本体・ルーティング・DNS、トンネルトークンの Secret Manager への書き込み                                                                                                                                 |
| `cloudflare-zone.tf`   | ゾーン全体の HTTPS 強制・TLS 1.2 以上・HSTS の設定                                                                                                                                                                        |
| `monitoring.tf`        | バックアップ Job / CronJob 失敗時の Cloud Monitoring アラートとメール通知先                                                                                                                                               |
| `iam.tf`               | ノード用 SA (`gke-node`)、共通 WIF ローカル、閲覧専用 SA（オプトイン）、`cluster_operator_members`、本番アプリ向け Cloud SQL 接続権限 (`cloud_sql_client_apps`)                                                           |
| `state-bucket.tf`      | Terraform state を置く GCS バケット（`wax100-tfstate`）                                                                                                                                                                   |

### 2.1 apply

state は最初から GCS（`wax100-tfstate`）に置きます（`terraform/providers.tf` の `backend "gcs"`）。
**新規構築のときだけ**、state を置くバケットを先に gcloud で作り、Terraform に取り込みます。

```powershell
# 新規構築のときだけ（バケットが既にあれば飛ばす）
gcloud storage buckets create gs://wax100-tfstate --project=wax100 --location=asia-northeast1 `
  --uniform-bucket-level-access --public-access-prevention
cd terraform
Copy-Item terraform.tfvars.example terraform.tfvars   # Account/Zone ID・Zero Trust チーム名・メール等を埋める（下の「apply は 2 段階」を参照）
terraform init
terraform import google_storage_bucket.tf_state wax100-tfstate   # 新規構築のときだけ

terraform plan -var=cloudflare_account_id=
terraform apply -var=cloudflare_account_id=   # 1 回目は Cloudflare を外す
```

クラスタとノードプールの作成には 10〜15 分かかります。

> **Cloud Build の GitHub 接続だけは事前にブラウザで作成が必要です。** `gitops.tf` の Cloud Build トリガーは、Cloud Build の**第 2 世代リポジトリ**（`projects/<project>/locations/asia-northeast1/connections/<接続名>/repositories/<リポジトリ名>`）が既に存在していることを前提にしています。GCP コンソールの Cloud Build → リポジトリ →「第 2 世代」で、リージョン `asia-northeast1`・接続名 `var.github_account_name` で GitHub 接続を作り（GitHub App のインストールと認可はブラウザで行う）、続けて `var.github_repo_platform` のリポジトリを**リンク**してから apply してください。
>
> アプリ用イメージビルド（`app-builds.tf`）は同じ第 2 世代接続配下に Terraform でリポジトリリンク（`google_cloudbuildv2_repository`）とトリガー（`app-build-<app>`）を作成します。Google Cloud Build GitHub App のアクセス許可にビルド対象のアプリリポジトリ（Private 含む）を含めてから `terraform apply` してください。ビルド結果は `asia-northeast1-docker.pkg.dev/wax100/apps/<app>:{latest,sha-<commit>}` へ push され、GKE ノード（`gke-node` SA）が `imagePullSecrets` なしで pull できます。
>
> トリガーの SA（プラットフォーム用 `cloudbuild-sa` / アプリ用 `app-builder-sa`）に付けるのは、それぞれの Artifact Registry リポジトリ限定の書き込み・ログ書き込み・リポジトリのトークン読み取り（`roles/cloudbuild.readTokenAccessor`）だけです（`app-builder-sa` は後処理有効時のみ専用 GCS バケット `wax100-app-build-scripts` の読み取り権限と対象 Secret の `secretAccessor` を追加）。`roles/cloudbuild.builds.builder` は全リポジトリへの書き込みを含むため付けていません。

### 2.2 作られるノードプールと配置確認

作られる 3 つのノードプール（`system-pool`・`platform-pool`・`apps-pool`）の仕様と Kyverno スケジューリング規則は [ARCHITECTURE.md](ARCHITECTURE.md) の §4 に集約しています。

外からの入口（cloudflared / ingress-nginx）は **system-pool** に載ります。構築後、system の空き容量を確認してください。GKE 自身の kube-system がどれだけ使っているかは実機でしか分かりません。

```powershell
kubectl describe nodes -l workload-type=system | Select-String -Context 0,8 "Allocated resources"
```

実使用量は `kubectl top nodes -l workload-type=system` で見ます。常時 3 台（上限）になるなら余裕がありません。e2-small は、構築直後に GKE の部品だけで 3 台・メモリ 68〜101% になったため使えません。

```powershell
terraform apply -var="system_pool_machine_type=e2-medium"   # 恒久化するなら terraform.tfvars に書く
```

Config Sync は Kyverno が入った後に platform-pool へ移ります（`addons/kyverno/base/clusterpolicy-config-sync-placement.yaml`）。Kyverno が入る前に起動して system-pool に残った Pod も、`DeletingPolicy`（`evict-misplaced-config-sync-pods`、`addons/kyverno/base/deletingpolicy-config-sync-placement.yaml`）が 10 分おきに自動削除して platform-pool 上で作り直させます。待たずにすぐ移したい場合は次を実行してください。

```powershell
kubectl get pods -n config-management-system -o wide    # NODE が platform-pool か確認
kubectl delete pods -n config-management-system --all   # 10 分待たずにすぐ移す場合
kubectl delete pods -n config-management-monitoring --all
kubectl delete pods -n resource-group-system --all
```

アプリ Pod には Kyverno が nodeSelector と toleration を注入するため、**アプリ（dev も本番も）は `apps-pool` にだけ載り、`system-pool` には載りません**。

### 2.3 state の置き場所

state には Cloudflare の API トークン・トンネルトークン、restic のリポジトリ鍵・認証パスワードが**平文で**入るため、ローカルには置かず GCS（`wax100-tfstate`。バージョニングとロック付き）に置きます。
以前ローカルの state で構築した環境は、`terraform init -migrate-state` で移し、ローカルの `terraform.tfstate` と `*.backup` を削除してください。
`terraform.tfvars` は Git の対象外です（`terraform/.gitignore`）。雛形の `terraform.tfvars.example` だけはコミットされています。

## 3. Secret の中身を登録する

Terraform は Secret の「器」だけを作ります。中身は手動で投入します。

> **state には平文が入ります。** restic のリポジトリパスワード・rest-server パスワードは
> Terraform が生成して Secret Manager に投入するため、Cloudflare のトンネルトークンや
> API トークンと同じく **state に平文で残ります**。そのため
> state は GCS に置きます（2.1・2.3）。
>
> **Account ID・Zone ID・Zero Trust チーム名（`cloudflare_access_team_name`）・Access を通すメールアドレスは `terraform.tfvars` に書きます（`variables.tf` の既定値は空）。**
> このリポジトリは公開されているため、これらの値はコミットしません。Secret Manager には置きません。
>
> **ゾーンに既存の `*.wax100.io` があると 2 回目の apply が失敗します。** Terraform がワイルドカードの
> CNAME を作るため、同じ名前の A レコードなどは先にダッシュボードで消しておいてください。
>
> **apply は 2 段階になります。** Cloudflare のリソースは Secret Manager の
> `cloudflare-api-token` を読んでから作られるため、1 回目は `-var=cloudflare_account_id=` で
> Cloudflare を外して apply し、下の API トークンを登録してから、`-var` なしで 2 回目を apply します。
> `terraform.tfvars` には Account ID・Zone ID・`cloudflare_access_team_name`・`platform_admin_emails` を入れておいてください（未入力・プレースホルダのままだと検証で止まります）。1 回目は account ID を空にしているので、`check` の警告が出ますが想定どおりです。
>
> **PowerShell で `"値" | gcloud ... --data-file=-` と書かないでください。** パイプで渡すと
> PowerShell が末尾に改行を足し、トークンに改行が入ったまま登録されます（認証が通らない）。
> 下の関数は、値を改行なし・BOM なしのファイルに書いてから登録します。

```powershell
# 値を画面に出さずに受け取り、改行なしで Secret Manager に登録する
function Add-SecretVersion([string]$Id, [switch]$Create) {
  $s = Read-Host -AsSecureString "$Id の値"
  $v = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
         [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))
  $f = New-TemporaryFile
  try {
    [IO.File]::WriteAllText($f, $v)   # 改行なし・BOM なし
    if ($Create) {
      gcloud secrets create $Id --data-file=$f --replication-policy=user-managed --locations=asia-northeast1 --project=wax100
    } else {
      gcloud secrets versions add $Id --data-file=$f --project=wax100
    }
  } finally {
    Remove-Item $f
  }
}

# Cloudflare API トークン（器は Terraform が作成済み）
# 必要な権限:
#   Account / Cloudflare Tunnel : Edit
#   Account / Zero Trust        : Edit
#   Account / Access: Apps and Policies : Edit
#   Zone    / DNS               : Edit
#   Zone    / Zone Settings     : Edit   （HTTPS 転送・TLS 1.2・HSTS を Terraform で設定する既定の動作に必要）
Add-SecretVersion cloudflare-api-token

# 昇格 PR・本番イメージ自動更新用の GitHub トークン
# （k8s-platform の Contents / Pull requests: Read and write を持つ Fine-grained PAT）
Add-SecretVersion vela-promote-github-token
```

`restic-repository-password` と `restic-rest-server-password` は Terraform が自動生成して投入済みです。
**`cloudflared-tunnel-token` も手動登録は不要です** — `cloudflare_manage_tunnel = true`（既定）なら
Terraform がトンネルを作り、そのトークンを Secret Manager に書き込みます。
ダッシュボードで作った既存のトンネルを使う場合だけ `cloudflare_manage_tunnel = false` と
`cloudflare_tunnel_id` を指定し、トークンを手で登録してください。

### 3.1 GitHub 側で必ず設定すること

次の設定は GitHub のリポジトリ設定にあり、コードからは確認できません。構築するときに、以下がすべて入っているか手で確認してください。

1. **`main` にルールセット（または branch protection）を付ける。** 次の条件をすべて満たすこと。
   - Pull Request でしか変更できず、承認（approve）を 1 件以上必須にする（なお、個人運用等で `app_build_triggers.<app>.prod_deploy_mode = "direct"` を使って Cloud Build から `main` へ自動 fast-forward コミットする場合は、PR 必須ルールと両立しないため `prod_deploy_mode = "pr"` にするか、自動コミット用 PAT のバイパス方針を明示判断してください）。
   - 次のステータスチェックの成功を必須にする。表示名は GitHub に出るとおりに書いています。
     - `Kustomize & Schema Validation`（ci.yml の `validate`）
     - `format-lint`（format-and-lint.yml）
     - `trufflehog` と `gitleaks`（secret-scanning.yml）
   - `Hydrate Manifests` の `render` と `commit` は**必須にしない**。hydrate.yml は `addons/**`・`components/**`・`Makefile.toml`・`.github/actions/setup-gitops-tools/**`・自身のファイルが変わった PR でしか動かないため、それ以外の PR が「Waiting」のまま止まってしまいます。
   - 管理者を含め、バイパスを許可しない。
   - force push と `main` の削除を禁止する。
2. **ルールが必要な理由。**
   - 本番は `main` に入ったものがそのまま反映されます。Cloud Build（manifest-sync）が `main` の内容を公開し、Config Sync が本番クラスタに適用します。
   - 昇格ジョブ（Namespace `infra` の `vela-promote`）は、このリポジトリへの書き込み権限を持つ PAT で昇格 PR を立てます。
   - VelaUX は最小権限 RBAC と VAP により他 Namespace の Secret（`infra/vela-promote` を含む）を読めない設計ですが、昇格ジョブ自身や PAT が漏洩した場合でも `main` への直接 push を防ぐため、ブランチ保護（PR 必須・1 件以上の承認・CI 必須）は不可欠です。
3. **PAT の条件。** 次の条件はすべて満たしてください。
   - Fine-grained PAT で、対象は `waxsd100/k8s-platform` の 1 リポジトリだけにする。
   - 権限は **Contents** と **Pull requests** の Read and write だけにする（`terraform/secrets.tf` に書いたとおり。ほかの権限は付けない）。
   - 有効期限を付ける。期限切れ後の差し替えは「8.4 Secret をローテーションしたとき」を参照。
   - PAT の持ち主のアカウントは、ルールをバイパスできず、自分が作った PR を承認できないこと（`prod_deploy_mode = "pr"` 運用の標準前提）。
4. **公開リポジトリとして、次の 2 つも有効にすることを推奨します。** Secret scanning の push protection と、Private vulnerability reporting。

## 4. コントロールプレーンへの到達経路 (DNS エンドポイント + IAM)

コントロールプレーンには口が 2 つあります。本構成では次のように使い分けます。

| 口                 | 状態                                                | 誰が使うか             |
| :----------------- | :-------------------------------------------------- | :--------------------- |
| IP エンドポイント  | **内部のみ**（`private_control_plane_only = true`） | ノード、VPC 内部       |
| DNS エンドポイント | **有効**（`enable_dns_endpoint_external = true`）   | 管理者の `kubectl`、CI |

外部 IP エンドポイントは無効で、認可ネットワークも空です。インターネットから IP で
コントロールプレーンに触ることはできません。

管理者は **DNS ベースエンドポイント**を使います。これは Google が提供する口で、
認可は**ネットワークではなく IAM**（`container.clusters.connect`）で行われます。
**クラスタ内の何にも依存しません** — `cloudflared` が落ちていても、ノードが 0 台でも
`kubectl` は通ります。踏み台も VPN も WARP も要りません。

> "Access to the control plane requires requests to be authenticated with a role with
> the new IAM permission `container.clusters.connect`."

### 4.1 アクセス権を付ける（初回のみ）

`terraform.tfvars` に列挙します。

```hcl
cluster_operator_members = [
  "user:<EMAIL>",
  # CI から触るなら
  # "serviceAccount:cloudbuild@wax100.iam.gserviceaccount.com",
]
```

`roles/container.developer`（`container.clusters.connect` を含む）が付きます。
Kubernetes 側の RBAC はこの IAM プリンシパルにマッピングされます。

**ここを空のままにすると、プロジェクトのオーナー権限を持つ人しか `kubectl` を
打てません。** 管理者を増やすときはこのリストに足して `terraform apply` するだけで、
端末側の作業はありません。

### 4.2 kubectl の設定

```powershell
gcloud auth login

gcloud container clusters get-credentials wax100-platform `
  --location asia-northeast1-a --project wax100 --dns-endpoint

kubectl get nodes
```

`--dns-endpoint` を付けると kubeconfig の `server` が Google の払い出す DNS 名になります。
認証は `gke-gcloud-auth-plugin` が毎回 `gcloud` の資格情報からトークンを取るため、
**接続を張りっぱなしにする概念がありません**。`gcloud auth login` が生きていれば打てます。

### 4.3 CI から触る

同じ経路をサービスアカウントで使えます。GitHub Actions なら Workload Identity 連携、
Cloud Build ならビルド用サービスアカウントに `roles/container.developer` を付けて、
同じ `get-credentials --dns-endpoint` を実行します。

### 4.4 守り方

ネットワークの壁が無い分、ここが防御線になります。

- **Google アカウントの 2 段階認証を必須にする。** 資格情報が漏れると、どこからでも
  コントロールプレーンに届きます。
- `container.clusters.connect` を持つプリンシパルを最小限に保つ。
- 境界が必要なら VPC Service Controls を被せる
  （`container.googleapis.com` と `kubernetesmetadata.googleapis.com` を
  restricted services に入れる）。その場合は
  `enable_dns_endpoint_external = false` にして、VPC 内部からのみ到達させます。

### 4.5 締め出されたら

**この経路では起きません。** DNS エンドポイントはクラスタの状態に依存しないため、
`cloudflared` が死んでも、ノードプールが 0 台でも、Config Sync が壊れても `kubectl` は通ります。
失うとしたら IAM 権限そのものなので、その場合はプロジェクトのオーナー権限で付け直します。

出典:
[New DNS-based endpoint for the GKE control plane](https://cloud.google.com/blog/products/containers-kubernetes/new-dns-based-endpoint-for-the-gke-control-plane) ·
[Customize your network isolation in GKE](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/latest/network-isolation)

## 5. Config Sync の開始

Terraform が済ませるのは **Fleet メンバーシップと Config Sync 機能の有効化まで**です。
同期の起点となる `RootSync` オブジェクト自体は、OCI イメージが存在してから手動で一度適用します（Config Sync `1.25.0` のメンバーシップ設定にソース指定を持たせていないため）。

```powershell
# main にマージすると Cloud Build (manifest-sync) が発火する
git push origin main
```

手動でビルドを走らせる場合:

```powershell
gcloud builds triggers run manifest-sync --region=asia-northeast1 --branch=main --project=wax100
```

`gcloud builds submit` は使いません。ローカルの作業ツリーを送るため、コミットしていない変更まで本番用のビルドに入ってしまい、PR のレビューも通らないためです。

ビルド完了後（Artifact Registry に `platform` タグが存在する状態で）、RootSync を適用します。

```powershell
kubectl apply -f bootstrap/root-sync.yaml
```

以降は Config Sync が OCI イメージを継続的に Pull します。このファイルが
`clusters/` ではなく `bootstrap/` にあるのは、**ライフサイクルが違う**ためです。
`clusters/platform/` の中身は Config Sync が繰り返し適用するもので、
root-sync.yaml はそれを起動するために人が 1 回打つものです。同期対象の中に
自分自身の起点は入れません。

RootSync の状態確認:

```powershell
kubectl get rootsync -n config-management-system
kubectl describe rootsync root-sync-platform -n config-management-system
nomos status   # nomos CLI を入れている場合
```

## 6. KubeVela / VelaUX のセットアップ

詳細は [docs/KUBEVELA_SETUP.md](KUBEVELA_SETUP.md) を参照してください。要点のみ:

1. `vela.wax100.io` のルーティングと DNS は Terraform が作成済み（`cloudflare-tunnel.tf`）。ダッシュボードでの追加作業は不要
2. ブラウザで `https://vela.wax100.io` にアクセス（Cloudflare Access を通過）
3. 初回初期化画面で、推測されにくい任意の管理者ユーザー名・強力なパスワードで初期化する（`pj-production` には `client.lifecycle.config.k8s.io/mutation: ignore` を付けているため、`admin` 以外でも Config Sync と衝突しません）
4. `Production (GitOps Read-Only)` プロジェクトが表示されていることを確認し、追加ユーザーへは `project-view` ロールのみを割り当てる
5. Cloudflare Access は `terraform/cloudflare-access.tf` が作成済み（`platform_admin_emails` のアドレスだけが通る。`cloudflare_access_team_name` も `terraform.tfvars` で指定必須）。未設定のまま公開しないこと。ログインに使う ID プロバイダを 1 つに決めているなら、その ID を `cloudflare_access_allowed_idps` に 1 件だけ書くと、選択画面を飛ばしてその IdP へ直接送られます（空なら Zero Trust に登録済みの全 IdP から選ぶ画面が出ます）

## 7. 構築確認

```powershell
# ノードプールが揃っているか
kubectl get nodes -L node-pool,workload-type

# プラットフォーム構成要素
kubectl get pods -n kyverno
kubectl get pods -n external-secrets
kubectl get pods -n infra           # cloudflared / ingress-nginx-controller / rest-server / backrest
kubectl get pods -n vela-system     # kubevela-vela-core / velaux-server

# ESO が Secret を作れているか・VelaUX データストアが揃っているか
kubectl get externalsecret -n infra # cloudflared / restic-client / vela-promote
kubectl get cm -n velaux-store pj-production

# Kyverno のイメージ書き換えが効いているか
kubectl get pod -n vela-system -o jsonpath='{.items[*].spec.containers[*].image}'
# -> asia-northeast1-docker.pkg.dev/wax100/docker-hub-cache/oamdev/... になっていれば成功
```

### 7.1 スケールアウト / スケールインの確認

ノードの増減はリソースの **requests** で決まります（実使用量ではない）。apps-pool を 0 台から増やし、0 台へ戻るところまで確かめます。

```powershell
# 1. 何も無い状態では apps-pool は 0 台
kubectl get nodes -l workload-type=app

# 2. アプリ用の Namespace に負荷用の Deployment を置く
#    requests を書かないのは意図的。Kyverno が既定の requests (100m / 128Mi) を入れ、
#    apps-pool 行きの nodeSelector と Spot の toleration も注入する。
kubectl create namespace scale-test
kubectl create deployment filler -n scale-test --image=registry.k8s.io/pause:3.10 --replicas=1
kubectl get pod -n scale-test -o jsonpath='{.items[0].spec.nodeSelector}{"\n"}{.items[0].spec.containers[0].resources}{"\n"}'
# -> {"workload-type":"app"} と {"requests":{"cpu":"100m","memory":"128Mi"}}

# 3. スケールアウト: e2-medium (1 台あたり CPU 約 940m) に入り切らない数へ増やす
kubectl scale deployment filler -n scale-test --replicas=20
kubectl get nodes -l workload-type=app -w      # 数分で 2〜3 台に増える（上限 apps_pool_max_nodes）
kubectl get events -n scale-test --field-selector reason=TriggeredScaleUp

# 4. スケールイン: 消して 10 分強待つと 0 台に戻る
kubectl delete namespace scale-test
kubectl get nodes -l workload-type=app -w
```

増えない・減らないときは、オートスケーラの判断理由をログで見ます。

```powershell
gcloud logging read 'logName="projects/wax100/logs/container.googleapis.com%2Fcluster-autoscaler-visibility"' `
  --project=wax100 --freshness=1h --limit=20 --format=json
# noScaleUp / noScaleDown の reason を見る。例:
#   no.scale.down.node.pod.kube.system.unmovable  kube-system の Pod が移せない（GKE 1.32.4 以降は 1 時間動いた Pod なら退避できる）
#   no.scale.down.node.pod.not.enough.pdb         PDB で退避できない
#   scale.up.error.quota.exceeded                  CPU などの割り当て不足
#   scale.up.error.out.of.resources                ゾーンに Spot の在庫が無い
```

各プールの想定:

| プール   | 平常時                  | 増える条件                                                               | 減る条件                         |
| :------- | :---------------------- | :----------------------------------------------------------------------- | :------------------------------- |
| system   | 1 台（作成時から 1 台） | cloudflared / ingress-nginx / kube-system の requests が 1 台に入らない  | 2 台目の Pod が残り 1 台に収まる |
| platform | 1 台（作成時から 1 台） | KubeVela・VelaUX・Config Sync・Kyverno などの requests が 1 台に入らない | 他のノードに収まる               |
| apps     | 0 台                    | アプリの Pod が Pending                                                  | アプリが無くなれば 0 台          |

NOTE: どのプールも単一ゾーン（`asia-northeast1-a`）です。Spot の在庫がそのゾーンで尽きると、オートスケーラは増やせずに待ちます（`scale.up.error.out.of.resources`）。

## 8. 運用手順

### 8.1 VelaUX データストア（`velaux-store`）と dev アプリ定義のリストア演習

**dev アプリの定義（`Application` CR）と VelaUX の設定データ（`velaux-store` の ConfigMap）は Git に存在せず、`infra/manifest-backup` が restic リポジトリへ送る暗号化スナップショットが復旧経路です。** 構築直後にスナップショットが取得・参照できることを一度確かめておきます。

```bash
repo='rest:http://rest-server.infra.svc.cluster.local:8000/'
restic() { kubectl exec -n infra deploy/backrest -- restic -r "${repo}" -p /etc/restic/password "$@"; }

# スナップショットの一覧を確認する（velaux-store と manifests の両方が存在すること）
restic snapshots --tag velaux-store
restic snapshots --tag manifests

# 中身が取り出せることをドライランで確認する（velaux-store は機密を含むためファイル保存しない）
restic ls latest --tag velaux-store
restic ls latest --tag manifests
```

実際のリストアコマンドは [BACKUP.md](BACKUP.md) の §5.2 を参照してください。

### 8.2 Artifact Registry のリモートキャッシュを手動作成済みの場合

`registry-cache.tf` のリポジトリが既に存在すると `terraform apply` は 409 で失敗します。state に取り込んでください。

```powershell
terraform import google_artifact_registry_repository.docker_hub_cache `
  projects/wax100/locations/asia-northeast1/repositories/docker-hub-cache
terraform import 'google_artifact_registry_repository.custom_caches["ghcr-cache"]' `
  projects/wax100/locations/asia-northeast1/repositories/ghcr-cache
```

### 8.3 state と実体のずれ

クラスタを手動で削除した後などは、state に存在しないリソースが残ります。`terraform plan` を必ず読み、消えている分は `terraform state rm <アドレス>` で整理してから apply してください。

### 8.4 Secret をローテーションしたとき

ESO が Secret を更新すると、**Reloader が `infra` Namespace 内の対象 Deployment を自動で rollout restart します**（`reloader.stakater.com/auto: "true"` を付けた `cloudflared` / `rest-server` / `backrest`。Reloader は `infra` の Deployment のみ監視するよう最小権限化しています）。手動操作は不要です。反映は ESO の `refreshInterval`（1 時間）に依存するため、即座に反映したい場合だけ手動で再起動してください。

```powershell
# 即時反映したいとき（例: cloudflared）
kubectl annotate externalsecret cloudflared -n infra force-sync=$(Get-Date -UFormat %s) --overwrite
kubectl rollout status deployment/cloudflared -n infra
```

### 8.5 dev から本番への昇格

VelaUX の dev 環境で確認できたら、その Namespace にラベルを付けます。**必要なのは初回だけです。**
本番は `prod-<app>` になります（`<app>` は dev の Namespace 名から先頭の `dev-` を外した名前。1〜49 文字）。

```powershell
kubectl label ns <dev の Namespace> wax100.io/promote=true
# dev に Ingress / gateway が無いが本番だけ外部公開（https://<app>.wax100.io）したい場合は以下も付ける
kubectl label ns <dev の Namespace> wax100.io/public=true
```

毎時 15 分に `infra` Namespace の `vela-promote` CronJob が動き、`components/apps/<app>/` を生成して
本リポジトリへ Pull Request を立てます。すぐ試したい場合は手動実行できます。

```powershell
kubectl create job --from=cronjob/vela-promote vela-promote-manual -n infra
kubectl logs -n infra job/vela-promote-manual -f
```

PR には `base/{application,resources,kustomization}.yaml` と `overlays/production/{namespace,velaux-sync,ingress,hpa,pdb,external-secret,kustomization}.yaml` が入ります（生成ファイル一覧と再昇格時の上書き/保持ルールは [DEPLOYMENT_FLOW.md](DEPLOYMENT_FLOW.md) の §3.1）。

**PR 本文にやることが書かれています** — 公開 URL、Secret Manager に登録が必要なシークレット ID、
PVC の警告。Secret を登録するまで本番の Pod は起動しません。

```powershell
# PR 本文に出た ID をそのまま登録する（Add-SecretVersion は「3. Secret の中身を登録する」で定義）
Add-SecretVersion prod-<app>_<secret>-<key> -Create
```

マージすると Config Sync が `prod-<app>` と `velaux-sync.yaml` へ同期し、**以降その Namespace は VelaUX から
変更できなくなります**（VelaUX UI/API 層・RBAC・`velaux-cluster-boundary` VAP・Kyverno `velaux-namespace-boundary` の 4 層が拒否。VelaUX 上での状態・ログの読取専用閲覧は可能）。
本番の変更は `components/apps/` への PR で行ってください。

**2 回目以降はラベル操作も不要です。** 一度 `components/apps/` に載ったアプリは、ジョブが
毎時 dev の状態と突き合わせ、差分があれば自動で追従 PR を立てます。同じアプリの PR が
開いている間は新しい PR を立てません。マージは常に手動です（`prod_deploy_components` による Dev 停止中の本番イメージ自動更新については [DEPLOYMENT_FLOW.md](DEPLOYMENT_FLOW.md) の §3.1.1 を参照）。

本番固有の差分（レプリカ数、リソース要求など）は `overlays/production/` に書いてください。
`base/application.yaml`（および `base/resources.yaml`）は再昇格のたびに上書きされます。

#### アプリの公開について

`*.wax100.io` は Cloudflare Tunnel がまとめて ingress-nginx に流しているため、
**アプリごとに Cloudflare 側でやることはありません**。dev に Ingress / gateway トレイトがあるか、Namespace に `wax100.io/public=true` を付けて昇格して `ingress.yaml` が Git に入った時点で `https://<app>.wax100.io` が有効になります（内部ワーカーや BOT は既定では外部公開されません）。管理ダッシュボード等に Cloudflare Access を掛けたい場合は `terraform/variables.tf` の `access_protected_apps` を先に適用してください（ルーティング仕様は [ARCHITECTURE.md](ARCHITECTURE.md) の §5）。別のホスト名にしたい場合だけ
`ingress.yaml` の `host` を書き換え、その名前の DNS を Cloudflare に足してください。

### 8.6 アプリ定義と `velaux-store` のバックアップ

dev のアプリ定義（KubeVela `Application` CR と補助リソース）および VelaUX データストア（`velaux-store`）は Git に無いため、CronJob `infra/manifest-backup` が毎日 restic リポジトリへ暗号化バックアップしています（dev マニフェストに Secret は含まない）。
取り出し方と戻し方は [BACKUP.md](BACKUP.md) の 5.2 を見てください。

### 8.7 プラットフォームの requests を見直す

プラットフォームの Pod 数は固定で、ノード数は requests で決まります。requests が実際の使用量より小さいとノードに詰め込まれて溢れ、大きいと無駄にノードが増えます。GKE の VPA を**推奨値を出すだけ**のモード（`updateMode: "Off"`、`components/infrastructure/vpa-recommendations`）で動かしているので（`vela-system/kubevela-vela-core`・`vela-system/velaux-server` も対象）、数日動かしてから推奨値と今の requests を比べます。VPA は Pod を書き換えも再起動もしません。

```powershell
# 推奨値（target が目安。lowerBound〜upperBound が妥当な範囲）
kubectl get vpa -A
kubectl get vpa -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\t"}{.status.recommendation.containerRecommendations[*].target}{"\n"}{end}'

# 今の requests
kubectl get deploy -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\t"}{.spec.template.spec.containers[*].resources.requests}{"\n"}{end}'
```

差が大きいものは、そのコンポーネントのマニフェスト（Helm の values など）の requests を直して PR を出します。Git が真実の源なので、VPA に自動で書き換えさせません。
アプリには VPA を付けません（HPA が CPU で台数を変えるので、同じ指標で VPA を重ねない）。

### 8.8 アプリの DB とバックアップ

アプリの DB は **dev も本番もクラスタ内**に置くのが基本です（KubeVela / VelaUX 本体は外部 DB を持ちません。本番のみ既存の Cloud SQL へ接続したい場合は下のオプトイン設定を利用できます）。
毎日 JST 03:30 に CronJob `infra/db-backup` がクラスタ内全 DB の論理ダンプを取り、restic で GCS 上のリポジトリに送ります（[BACKUP.md](BACKUP.md)）。

#### DB の作り方（KubeVela / VelaUX）

VelaUX の同じ `Application`（同じ Dev Namespace）に、`statefulset` コンポーネントとして公式 DB イメージを追加します。

| DB                  | イメージ      | 宣言する `containerPort` | 備考                                                              |
| :------------------ | :------------ | :----------------------- | :---------------------------------------------------------------- |
| PostgreSQL          | `postgres:18` | `5432`                   | 拡張が必要な場合は下の `wax100.io/postgres-extensions` 注釈を使う |
| MySQL（Ghost など） | `mysql:8.0`   | `3306`                   | Ghost は CI が使う `8.0` を推奨                                   |
| MariaDB             | `mariadb:11`  | `3306`                   |                                                                   |

- **永続化（PVC）**: `storage` トレイトで PVC（例: `5Gi`、クラスタ既定の `standard-rwo`）を必ず割り当ててください。指定しないとデータは Pod の一時領域に置かれ、再起動で消えます
- **パスワード**: Dev Namespace 内に Kubernetes Secret を作成し、コンポーネントの `env`（`valueFrom.secretKeyRef`）から参照します（`POSTGRES_PASSWORD` / `MYSQL_ROOT_PASSWORD` / `MARIADB_ROOT_PASSWORD`）。平文の環境変数に書かないでください
- **PostgreSQL の拡張は、イメージを替えずに注釈で足します。** DB は公式 `postgres:18` のまま、`annotations` トレイトで
  `wax100.io/postgres-extensions: "vector,pg_bigm,postgis"`（カンマ区切り・空白なし）を付けると、
  Kyverno（`addons/kyverno/base/clusterpolicy-postgres-extensions.yaml`）が Pod の作成時に拡張のファイルを
  init コンテナで写し、`extension_control_path` / `dynamic_library_path`（PostgreSQL 18 から）で読ませます。
  あとはアプリで `CREATE EXTENSION vector;` 等を実行するだけです。使える拡張はカタログ（`addons/kyverno/base/configmap-postgres-extensions.yaml`）に
  登録された 19 種（`vector`・`vectorscale`・`pg_bigm`・`rum`・`postgis`・`h3`・`pgmq`・`pg_jsonschema`・`pg_graphql`・`pg_partman`・`pg_ivm`・`hypopg`・`pg_repack`・`hll`・`roaringbitmap`・`pg_uuidv7`・`pg_hashids`・`semver`・`ip4r`）で、VelaUX の **「サービスをクイック追加」** からチップ選択で複数まとめて指定できます。
  `pgcrypto`・`pg_trgm`・`hstore`・`citext`・`uuid-ossp`・`ltree` などの contrib は公式イメージに最初から入っているので、注釈は要りません。
  `postgis` のように共有ライブラリを持つ拡張は、`pglayers-full:18` の `$ORIGIN` RUNPATH 付き隔離バンドルにより公式 `postgres:18` 上でそのまま動作します
- **Bitnami の無料イメージ（`bitnami/postgresql`・`bitnami/mysql`）は使わないでください。** Bitnami は 2025 年 8 月に無料イメージの配布を縮小し、
  `docker.io/bitnami/mysql` にはタグが残っておらず、`bitnami/postgresql` も `latest` だけです（Pod を作り直すと pull できなくなるおそれがある）。
  新しく作るときは上の公式イメージにしてください
- **同じ Dev Namespace に置けばアプリと一緒に昇格されます。** `vela-promote` がアプリと DB をまとめて `prod-<app>` へ昇格します（本番の DB は空で立ち上がり、パスワードは PR 本文の ID で Secret Manager に登録します）。DB は何台立ててもかまわず、バックアップは `containerPort` `5432` / `3306` を宣言したコンテナをすべて取ります
- **本番だけ既存の Cloud SQL へ接続する場合（オプトイン）**: Dev 側のローカル DB コンポーネントに `wax100.io/dev-only: "true"` 注釈／ラベルを付けて昇格から除外し、`terraform/variables.tf`（または `terraform.tfvars`）の `cloud_sql_client_apps` へ `<app>` を追加して `terraform apply` すると、Workload Identity Federation により `prod-<app>/cloud-sql-proxy` ServiceAccount へ静的鍵なしで `roles/cloudsql.client` が付与されます（Cloud SQL Auth Proxy 本体と ServiceAccount は `components/apps/<app>/overlays/production/` へ配置）
- DB の Pod も `apps-pool`（Spot）に載ります。回収されるとしばらく止まりますが、データは Persistent Disk にあるので消えません

#### バックアップと戻し方

DB は dev・本番とも毎日自動で取られます（本番の PVC のファイルも）。仕組み・構築直後の確認・戻し方は [BACKUP.md](BACKUP.md) にまとめています。

### 8.9 Headlamp（dashboard.wax100.io）にログインする

Cloudflare Access を通ったあと、トークンを求められる。トークンは期限付きで発行する。

```powershell
kubectl create token headlamp-user -n headlamp --duration=24h
```

管理者専用ダッシュボードのため、**`headlamp-user-admin`**（`addons/headlamp/base/rbac.yaml`）により Dev・本番（`prod-*`）・基盤 Namespace を横断して Namespace の作成/削除・Secret/ConfigMap の閲覧編集・Pod の再起動/exec/port-forward・ワークロードの編集/スケール・KubeVela/ExternalSecret/RootSync 操作・`vela-promote` の即時実行（Spawn Job）など基本的に全操作を行えます。ただし誤操作やトークン漏洩時のランサムウェア対策として、RBAC/Admission ポリシー自体の書き換えと、`infra` のバックアップ基盤（`rest-server`・`backup-watchdog` 等）の改ざん（4 つのバックアップ CronJob は **Spawn Job** と **Suspend / Resume** のみ可）および共通ワークロード安全境界（`app-storage-network-boundary` 等）だけは VAP（`headlamp-backup-boundary`）と Kyverno（`headlamp-backup-ops`）で保護しています。恒久的な本番変更は Git の PR で行ってください。

### 8.9.1 kubectl のコンテキストを dev と本番で分ける

取り違え（dev のつもりで本番に手を出す）を防ぐため、コンテキストを 3 つ作ります（Cloud Shell で 1 回。作り直しても同じ結果）。

```bash
bash hack/kubectl-contexts.sh
kubectl config use-context wax100-dev
```

| コンテキスト   | できること                                                                                                                                                                                                |
| :------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `wax100-dev`   | dev（VelaUX が作った `usage.oam.dev/runtime=target` の Namespace）の編集（Secret を含む）。本番（`prod-*`）は ConfigMap 閲覧可、ほかは `configmaps`・Secret を除いた閲覧だけ（`velaux-store` は見えない） |
| `wax100-prod`  | 閲覧だけ（Secret と `velaux-store` の ConfigMap は見えない。ConfigMap はアプリ Namespace のみ閲覧可）。本番の変更は `components/apps/` への PR                                                            |
| `wax100-admin` | 管理者（gcloud の認証そのまま）。Terraform の後始末・障害対応・昇格のラベル付け・不要な Dev Namespace の削除                                                                                              |

`wax100-dev` / `wax100-prod` は、管理者の認証のままユーザー `wax100-dev` / `wax100-prod` になりすますだけです（権限は `addons/kyverno/base/clusterpolicy-environment-access.yaml`）。
**権限の境界ではありません**（`wax100-admin` に切り替えれば何でもできる）。

### 8.10 Cloud DNS for GKE の確認と kube-dns

> 新規構築クラスタでは `terraform/gke.tf` の `dns_config` により最初から Cloud DNS が有効なため、通常は以下の切り替え手順は不要です。クラスタのアップグレード後に `kube-dns` が復活していないかの確認や、既存環境からの切り替え時の参照手順として残しています。

クラスタ内の名前解決は Cloud DNS for GKE に任せます（`terraform/gke.tf` の `dns_config`）。
kube-dns は 2 本で CPU 540m を要求し、taint の無い system-pool にしか載らないため、e2-medium の system-pool が
3 台に増えて減らない原因になっていました（各ノードの常駐 Pod だけで割り当て枠 940m のうち約 500m を使う）。

**`terraform apply` だけでは何も軽くなりません。** 次の 2 つは GKE の仕様です
（[Cloud DNS for GKE](https://cloud.google.com/kubernetes-engine/docs/how-to/cloud-dns)）。

- Pod が Cloud DNS を使い始めるのは、ノードが**新しい版**に上がったとき（または新しいノードプールを作ったとき）だけ。
  **同じ版への upgrade では切り替わらない**。オートスケーラが足した同じ版のノードも切り替わらない
- kube-dns は Cloud DNS を有効にした後も動き続ける。止めるには kube-dns とそのオートスケーラを手で 0 本にする。
  **全プールが切り替わる前に 0 本にすると、切り替わっていない Pod の名前解決が壊れる**

#### 1. apply の前に、今の版を控える

```bash
cluster=wax100-platform; loc=asia-northeast1-a
gcloud container clusters describe "${cluster}" --location "${loc}" --format='value(currentMasterVersion)'
gcloud container node-pools list --cluster "${cluster}" --location "${loc}" --format='table(name,version)'
```

#### 2. `terraform apply`

`google_container_cluster.primary` の `dns_config` の変更（in-place）と、`dns.googleapis.com` の有効化だけが出ることを plan で確かめます。

#### 3. 全プールを新しい版に上げる

（`cluster` と `loc` は 1 で決めたもの）

ノードの版がコントロールプレーンより古いプールは、そのまま上げれば切り替わります（版を省くとコントロールプレーンの版になる）。
サージ更新なので 1 台ずつ入れ替わり、止まりません。

```bash
for pool in system-pool platform-pool apps-pool; do
  gcloud container clusters upgrade "${cluster}" --location "${loc}" --node-pool "${pool}" --quiet
done
```

1 の時点でノードとコントロールプレーンの版が同じだったプールは、上の upgrade では切り替わりません。
次の自動アップグレード（STABLE チャンネル）で新しい版に上がるのを待つか、先にコントロールプレーンを
チャンネル内の新しい版へ上げてから、上のループをもう一度流します。

```bash
# STABLE で選べる版（currentMasterVersion より新しいものを使う）
gcloud container get-server-config --location "${loc}" --flatten=channels \
  --filter='channels.channel=STABLE' --format='value(channels.validVersions)'
gcloud container clusters upgrade "${cluster}" --location "${loc}" --master --cluster-version <新しい版> --quiet
```

**全プールの版が 1 で控えたものから変わるまで、4 に進まないでください。**

```bash
gcloud container node-pools list --cluster "${cluster}" --location "${loc}" --format='table(name,version)'
```

#### 4. kube-dns を止める

オートスケーラを先に止めます（先に kube-dns を 0 にすると、オートスケーラが戻してしまう）。

```bash
kubectl scale deployment kube-dns-autoscaler -n kube-system --replicas=0
kubectl scale deployment kube-dns -n kube-system --replicas=0
```

すぐに、各プールの Pod から名前が引けることを確かめます。

```bash
# platform-pool
kubectl exec -n infra deploy/backrest -- nslookup rest-server.infra.svc.cluster.local
# system-pool（infra は Kyverno の振り分けの対象外なので nodeSelector がそのまま効く）
kubectl run dnstest -n infra --rm -it --restart=Never --image=busybox:1.36 \
  --overrides='{"spec":{"nodeSelector":{"workload-type":"system"}}}' -- nslookup kubernetes.default.svc.cluster.local
# apps-pool（default は Kyverno が apps-pool に振り分ける。0 台ならノードが起きるまで数分待つ）
kubectl run dnstest -n default --rm -it --restart=Never --pod-running-timeout=10m --image=busybox:1.36 -- nslookup kubernetes.default.svc.cluster.local
```

1 つでも引けなければ、すぐに戻して 3 をやり直します。

```bash
kubectl scale deployment kube-dns-autoscaler -n kube-system --replicas=1
```

#### 5. system-pool が 1 台に戻ったことを確かめる

```bash
kubectl describe nodes -l node-pool=system-pool | grep -E "^Name:|^  cpu  "
```

オートスケーラが 1 台に戻します。20 分ほど待っても減らない場合は、手で 1 台にします。

```bash
gcloud container clusters resize "${cluster}" --location "${loc}" --node-pool system-pool --num-nodes 1
```

kube-dns は GKE が管理する部品で、Git では 0 本を保てません。念のため、クラスタのアップグレードの後は
`kubectl get deploy -n kube-system kube-dns kube-dns-autoscaler` で 0 本のままかを確かめ、戻っていれば 4 のコマンドで止め直してください。

### 8.11 Claude Code のクラウド環境からクラスタを見る（閲覧だけ）

Claude Code のクラウド環境（claude.ai/code）には GCP の認証情報が無いので、そのままではクラスタを見られません。
必要な場合のみ `terraform.tfvars` で `readonly_viewer_enabled = true`（既定 `false` のオプトイン）にして閲覧専用のサービスアカウント `claude-readonly`（`terraform/iam.tf`）を作成し、その鍵を環境の設定に入れます。
できるのは Kubernetes のリソース・ログ・Cloud Build の履歴を読むことだけです（Secret は読めない。変更もできない）。以下のコマンドは Cloud Shell または bash（macOS / Linux / WSL）で実行してください。

```bash
cd terraform
# terraform.tfvars に readonly_viewer_enabled = true を書いてから apply
terraform apply

sa="$(terraform output -raw readonly_viewer_email)"

# 鍵はリポジトリの外（一時ファイル）に作り、1 行の base64 にして表示したら確実に消す。
# 作業ツリーの中に置くと、消し忘れや git add . でコミットされてしまう
key="$(mktemp)"
trap 'rm -f "${key}"' EXIT
gcloud iam service-accounts keys create "${key}" --iam-account="${sa}"
base64 < "${key}" | tr -d '\n'; echo
rm -f "${key}"
```

表示された値を、Claude Code のセッションのタイトルバーにあるクラウド環境のメニュー → **Edit** で、
環境変数 `GCP_SA_KEY_B64` として登録します（**チャットには貼らない**）。新しいセッションから使えます。

鍵は期限の無い認証情報です。要らなくなったら消してください。

```bash
gcloud iam service-accounts keys list --iam-account="$(terraform output -raw readonly_viewer_email)"
gcloud iam service-accounts keys delete <KEY_ID> --iam-account="$(terraform output -raw readonly_viewer_email)"
# SA ごと消すなら terraform.tfvars で readonly_viewer_enabled = false（または行削除）にして apply
```

## 9. トラブルシューティング

| 症状                                               | 原因と対処                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| :------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| VelaUX / `vela-core` が起動しない                  | `kubectl describe pod -n vela-system`・`kubectl logs -n vela-system deploy/velaux-server` / `deploy/kubevela-vela-core`、および `velaux-store` Namespace と `ConfigMap/pj-production` の存在を確認                                                                                                                                                                                                                                                                                 |
| `Application` 作成が Admission で拒否される        | `vela-application-guard`（全 48 定義のうち Application 対象 43 定義・禁止パラメータ）または `ingress-hosts-by-environment`（`dev-<app>.wax100.io`）のエラーメッセージを確認                                                                                                                                                                                                                                                                                                        |
| `ImagePullBackOff`                                 | GAR のリモートキャッシュ（`registry-cache.tf`）が作られているか、ノードの SA に `roles/artifactregistry.reader` があるかを確認                                                                                                                                                                                                                                                                                                                                                     |
| アプリ Pod が Pending のまま                       | `apps-pool` の上限（`apps_pool_max_nodes`）に到達。クラスタ全体の `resource_limits` は**設定していません**（手動プールの合計にも効き、各プールの上限より先に頭打ちになるため）                                                                                                                                                                                                                                                                                                     |
| Cloud Build が失敗する                             | `kustomize build --enable-helm clusters/platform` をローカルで再現。Helm チャートの取得はビルド時にネットワークを使う                                                                                                                                                                                                                                                                                                                                                              |
| RootSync が同期しない                              | `config-sync-sa` の Workload Identity と、Artifact Registry の読み取り権限を確認                                                                                                                                                                                                                                                                                                                                                                                                   |
| `kubectl` が 401 / 403                             | `gcloud auth login` が切れているか、IAM に `container.clusters.connect`（`roles/container.developer` 等）が無い。`gcloud container clusters get-credentials ... --dns-endpoint` をやり直す                                                                                                                                                                                                                                                                                         |
| `kubectl` が接続できない                           | kubeconfig が内部 IP を指している可能性がある。`--dns-endpoint` 付きで `get-credentials` をやり直す                                                                                                                                                                                                                                                                                                                                                                                |
| アプリが `apps-pool` 以外に載る                    | Kyverno の `pin-apps-to-apps-pool` が対象 Namespace を除外していないか確認（`kubectl get clusterpolicy pin-apps-to-apps-pool -o yaml`）                                                                                                                                                                                                                                                                                                                                            |
| dev / 本番アプリが起動しない・ボリュームが見えない | dev（無条件）および本番（`prod-*`、既定有効）は基盤 Pod と統合 `apps-pool` を共有するため gVisor（GKE Sandbox）で動く。永続ボリュームは `standard-rwo` の PVC を使用し（`kubectl get pvc -n <ns>` で確認）、port-forward は [KUBEVELA_SETUP.md](KUBEVELA_SETUP.md) の §7 のスクリプト（`.sh` / `.ps1`）を使う。gVisor 非対応のシステムコールが必要な本番アプリ・DB は、GitOps 側（`prod-*`）の Namespace または Pod にラベル `wax100.io/sandbox: "false"` を付けてオプトアウトする |
| VelaUX が本番 Namespace を更新できない             | 仕様です。VelaUX UI/API 層・RBAC・`velaux-cluster-boundary` VAP・Kyverno `velaux-namespace-boundary` の 4 層が拒否しています（閲覧は `Production (GitOps Read-Only)` プロジェクトから可能）。本番の変更は `components/apps/` への PR で行ってください                                                                                                                                                                                                                              |
| 昇格 PR が立たない                                 | 初回はラベル（`kubectl get ns -l wax100.io/promote=true`）を確認。2 回目以降は `components/apps/<app>/` の有無を確認。**同じアプリの PR が開いていると新しい PR は立ちません**。Namespace `infra` の `vela-promote` CronJob ログと `infra/vela-promote` Secret（`vela-promote-github-token` の PAT 権限）を確認                                                                                                                                                                    |
| 本番アプリが `CreateContainerConfigError`          | `overlays/production/external-secret.yaml` が指す ID が Secret Manager に無い。`kubectl describe externalsecret -n prod-<app>` で不足している ID を確認                                                                                                                                                                                                                                                                                                                            |
| `https://<app>.wax100.io` が 404                   | ingress-nginx まで届いて Ingress のホストに一致していない。`kubectl get ingress -n prod-<app>` の host と、Cloudflare のトンネル設定に `*.wax100.io` があるかを確認                                                                                                                                                                                                                                                                                                                |

## 10. 完全削除 (Teardown)

以下のリソースには誤削除防止のため `lifecycle { prevent_destroy = true }` または `deletion_protection` を付けており、そのままでは `terraform destroy` が止まります。

| ファイル                    | 保護されているリソース                                                                                                                                            |
| :-------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `terraform/gke.tf`          | `google_container_cluster.primary`（`deletion_protection = true`）                                                                                                |
| `terraform/backup.tf`       | `random_password.restic_repository`・`google_secret_manager_secret.restic_repository_password`・`google_secret_manager_secret_version.restic_repository_password` |
| `terraform/storage.tf`      | `google_storage_bucket.main`（`wax100-platform`。restic リポジトリ本体）                                                                                          |
| `terraform/state-bucket.tf` | `google_storage_bucket.tf_state`（`wax100-tfstate`。Terraform state 自身の格納先）                                                                                |

> **補足**: `terraform/app-builds.tf` が作成する `wax100-app-build-scripts` バケット（Cloud Build 後処理 Python スクリプトの配信用）は Git から再生成可能なため `force_destroy = true`・ソフト削除 0 日となっており、手動で空にせずとも `terraform destroy` で自動削除されます。

本当にすべて消すときは、必要なバックアップを手元に退避したうえで、次の手順で実行します。

```powershell
cd terraform

# 1. 上表の削除保護をすべて外す（gke.tf の deletion_protection、
#    backup.tf / storage.tf の prevent_destroy = false）
terraform apply

# 2. Terraform state バケット自体は destroy 中に参照され続けるため、先に state から切り離す
terraform state rm google_storage_bucket.tf_state

# 3. バックアップ用バケットの中身を空にする（force_destroy = false のため）
gcloud storage rm -r "gs://wax100-platform/**" --project=wax100

# 4. プラットフォーム全体を破棄する（wax100-app-build-scripts は force_destroy = true のため自動削除）
terraform destroy

# 5. state バケットも不要であれば最後に手動削除する
# gcloud storage rm -r gs://wax100-tfstate --project=wax100
```

Secret Manager のシークレットと Artifact Registry のイメージは Terraform 管理外の版が残ることがあるため、必要に応じて手動で削除してください。（`wax100-platform` のソフト削除で残った分はバケットごと消えるときに消えます。）

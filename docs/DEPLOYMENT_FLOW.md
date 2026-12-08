# デプロイメント＆リリースフロー

本プラットフォームは **本番を GitOps、開発を KubeVela / VelaUX** で分担します。どの経路を通るかは「何を、どの環境に変更するか」で決まります。

| 変更対象                                                                | 経路                                                                                                     | 所要時間の目安              |
| :---------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------- | :-------------------------- |
| プラットフォーム基盤（アドオン / ミドルウェア / KubeVela・VelaUX 自身） | Git → Cloud Build → Artifact Registry (OCI) → Config Sync                                                | 数分                        |
| **本番アプリ**                                                          | `components/apps/` への PR → Cloud Build → Config Sync                                                   | 数分                        |
| **本番アプリのイメージ更新（`prod_deploy_components` 設定時）**         | アプリリポ push → Cloud Build → `k8s-platform` へ自動 PR（`"pr"`）または `main` へ直接反映（`"direct"`） | 数分（`"pr"` は +レビュー） |
| dev / プレビューのアプリ                                                | コンテナイメージ → VelaUX UI（`Application` 作成・デプロイ）                                             | 数分                        |
| dev → 本番の初回昇格                                                    | Namespace にラベル → 昇格 PR → レビュー → マージ                                                         | 最大 1 時間 + レビュー      |
| 昇格済みアプリの追従                                                    | dev を更新するだけ → 自動で追従 PR → レビュー → マージ                                                   | 最大 1 時間 + レビュー      |

## 1. プラットフォーム変更のフロー

```mermaid
sequenceDiagram
    participant Dev as 開発者
    participant GH as GitHub (k8s-platform)
    participant CI as GitHub Actions
    participant CB as Cloud Build
    participant AR as Artifact Registry
    participant CS as Config Sync
    participant GKE as GKE

    Dev->>GH: feature ブランチを push / PR
    GH->>CI: ci.yml (kustomize build + kubeconform)
    GH->>CI: hydrate.yml (_result.json を生成しコミット)
    Dev->>GH: main へマージ
    GH->>CB: manifest-sync トリガー発火
    CB->>CB: kustomize build --enable-helm clusters/platform
    CB->>AR: tar を OCI イメージとして push (tag: platform)
    CS->>AR: RootSync が platform タグを Pull
    CS->>GKE: 差分を apply
```

### 1.1 ローカルでの事前検証

> `cargo make` と `hack/*.sh` は `bash` / `ruby` / `jq` を前提としているため、macOS・Linux・WSL または Cloud Shell の bash で実行してください。

```bash
cargo make validate    # kustomize build + kubeconform + hack/check-consistency.rb（13 項目）
cargo make hydrate     # 孤立 _result.json を掃除した上で _result.json を再生成
cargo make pre-commit  # 上記 2 つをまとめて実行
```

`_result.json` は「Config Sync が最終的にクラスタへ送る API オブジェクト」のスナップショットです。PR の差分として現れるため、Helm チャートのバージョンを上げたときに**実際に何が変わるのか**をレビューできます。

### 1.2 CI で走るもの

ツール導入は `.github/actions/setup-gitops-tools`（Composite Action）で共通化しており、`ci.yml` では `KUSTOMIZE_RENDER_CACHE` により `check-consistency.rb`・`kubeconform`・`_result.json` 鮮度検証の 3 箇所で `kustomize build` を 1 回に共有しています。

| ワークフロー          | 内容                                                                                                                                                                                                      |
| :-------------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ci.yml`              | 全 20 `kustomization` の `kustomize build` + `kubeconform -strict`、`hack/check-consistency.rb`（13 項目）、`ruby -c`、`terraform/scripts/test_scripts.py`、`terraform validate`、`_result.json` 鮮度検証 |
| `hydrate.yml`         | 非特権 `render` ジョブで `cargo make hydrate` を実行し、特権分離された `commit` ジョブで検証済み `_result.json` をコミットして `ci.yml` / `format-and-lint.yml` / `secret-scanning.yml` を起動する        |
| `format-and-lint.yml` | Prettier と Super-Linter（`yamllint` / `markdownlint` / `actionlint` / `shellcheck` / `terraform fmt`）による整形・構文チェック（自動では直さない）                                                       |
| `secret-scanning.yml` | TruffleHog / gitleaks による機密情報スキャン（全ブランチの push および PR）                                                                                                                               |

### 1.3 Config Sync の適用

`bootstrap/root-sync.yaml`（ブートストラップ時に手で 1 回適用する）が OCI イメージの `platform` タグを監視します。Cloud Build（`cloudbuild.yaml`、`hack/cloudbuild-verify-main.sh` でビルド前後に `main` 先端を検証）が新しいタグを push すると、RootSync が自動的に差分を取り込みます。

デプロイ順序は `config.kubernetes.io/depends-on` アノテーションで制御しています（Namespace や CRD には付けず、必要な Deployment・Definition・ExternalSecret に限定しています）。

1. **Kyverno**（`addons/kyverno`）— 後続 Pod のイメージ書き換えと Admission 検査を確実に行うため最優先（`global.crdWatcher: true` により CRD 追加にも自動追従）
2. **External Secrets・KubeVela の Deployment**（`addons/external-secrets`・`addons/kubevela`）— Kyverno の Admission Controller に依存（CRD と Namespace は先行適用される）。KubeVela の厳選 48 定義は `kubevela-vela-core` に依存し、`velaux-server` は Kyverno Admission Controller と `kubevela-vela-core` に依存
3. **各 ExternalSecret**（`cloudflared` / `vela-promote` / `backup` / 本番アプリ）— External Secrets の Deployment と `ClusterSecretStore/gcp-secret-store` に依存（`cloudflared` Deployment 本体は依存に含めない）

### 1.4 ロールバック

Config Sync は Git（正確には OCI タグ）の状態に追従します。`git revert` して main に戻せば、Cloud Build が再ビルドし、クラスタも元に戻ります。緊急時は Artifact Registry 上の以前の `platform-<COMMIT_SHA>` タグを `platform` に付け替えることで、Git を待たずに巻き戻せます。

## 2. dev / プレビューのフロー (KubeVela / VelaUX)

dev 環境のアプリ定義は本リポジトリには存在せず、VelaUX の UI（Dev Namespace 内の KubeVela `Application` CR）で管理します。本番へ出すときは後述の昇格フローを通ります。

**Namespace の名前は自由です**（`prod-` やプラットフォーム基盤の予約名は `velaux-cluster-boundary` VAP と `velaux-namespace-boundary` が拒否します）。
dev かどうかは名前ではなく、VelaUX が Target 作成時に付けるラベル `usage.oam.dev/runtime=target`（かつ `app.kubernetes.io/managed-by` が未設定）で見分けます。
本番は、dev の Namespace 名から先頭の `dev-` を外した `prod-<app>` になります（1〜49 文字、`dev-<app>` 命名を推奨）。
dev のアプリは本番と同じ `apps-pool` に載りますが、gVisor（GKE Sandbox）の中で動き、本番の Namespace とは通信できません（dev 同士は通信できます）。gVisor では hostPath・privileged・`kubectl port-forward` が使えませんが、永続ストレージは KubeVela の `storage` / `pvc` トレイトでクラスタ既定の Persistent Disk（`standard-rwo`）を直接使い、port-forward は `dev-access` に一時中継 Pod を立てるスクリプト（`.sh` / Windows PowerShell `.ps1`。手順は [KUBEVELA_SETUP.md](KUBEVELA_SETUP.md) の §7）経由で行います。dev の Pod は例外なく gVisor で動き、中継 Pod から本番には繋がりません。hostPath と privileged は、もともとアプリには許していません（[ARCHITECTURE.md](ARCHITECTURE.md) の §1）。

```mermaid
sequenceDiagram
    participant Dev as 開発者
    participant Reg as コンテナレジストリ
    participant VX as VelaUX UI
    participant VC as vela-core (KubeVela)
    participant K8s as GKE (Dev Namespace / gVisor)

    Dev->>Reg: Cloud Build または手元でイメージをビルド・push
    Dev->>VX: Application を作成・編集
    VX->>VC: Dev Namespace に Application CR を apply
    VC->>K8s: Deployment / StatefulSet / Service / Ingress 等を展開
    K8s-->>VX: Pod の状態・トポロジ・ログを返す
```

### 2.1 コンテナイメージと Application 定義

アプリのコンテナイメージは **Cloud Build → Artifact Registry（`asia-northeast1-docker.pkg.dev/wax100/apps/<app>:{latest,sha-<commit>}`、`terraform/app-builds.tf` 管理）** でビルド・保管するのが標準です（Private リポジトリも `imagePullSecrets` なしで GKE ノードから直接 pull でき、アプリ側リポジトリに GitHub Actions や `cloudbuild.yaml` を置く必要がありません）。パブリックな Docker Hub / GHCR イメージもそのまま指定できます。VelaUX では厳選された 48 定義（5 Component / 25 Trait / 6 Policy / 7 WorkflowStep / 5 Source）から宣言的にデプロイします。クラスタ内に特権ビルダーを持たないため、攻撃面・常駐コストともにゼロです。詳細は [KUBEVELA_SETUP.md](KUBEVELA_SETUP.md) を参照してください。

### 2.2 公開

dev 環境のアプリは既定では外部公開されません。外から触りたい場合だけ、VelaUX の画面（`gateway` または `ingress-1-20` トレイト）でドメイン `dev-<app>.wax100.io` を足します（`dev-` で始まらないホスト名は Kyverno の `ingress-hosts-by-environment` が拒否します。本番のホスト名を dev が名乗って通信を横取りしないため）（`*.wax100.io` のルールが拾うので Cloudflare 側の作業は不要）。Cloudflare Access は既定では掛かりませんが、`terraform/variables.tf` の `access_protected_apps` で `protect_dev = true` にすると Dev URL も保護できます。

ホスト名は必ず `wax100.io` の 1 階層下にします。Cloudflare の無料の証明書（Universal SSL）は 1 階層下までしか効かず、`<app>.dev.wax100.io` のような名前は HTTPS がつながりません。また、ゾーンに個別のレコードがある名前やプラットフォーム予約名（`vela`・`dashboard`・`backup`・`www`・`dev` など）はワイルドカードより優先されるため、アプリ名に使えません。

**本番に昇格したアプリはオプトインで外部公開されます。** dev に `Ingress` / `gateway` トレイトがあるか、dev の Namespace に `wax100.io/public=true` ラベルが付いている場合だけ昇格ジョブが本番用の `Ingress`（`https://<app>.wax100.io`）を生成します（内部専用のワーカーや BOT を誤って公開しないため）。`*.wax100.io` を ingress-nginx にまとめて流しているワイルドカードのルールが拾うため、Cloudflare 側の作業も DNS の追加も要りません。

### 2.3 ロールバック

dev 環境は VelaUX の UI（Application のリビジョン履歴 / Revision）からロールバックします。本番は `git revert` してマージすれば Config Sync が元に戻します。

### 2.4 アプリ定義のバックアップ

VelaUX のデータストア（`velaux-store`）および Dev Namespace の `Application` CR・補助リソースは、`infra/manifest-backup` が日次で restic のリポジトリ（タグ `manifests`・`velaux-store`。Backrest の `https://backup.wax100.io` で見られる）へ暗号化バックアップしています（dev のマニフェストに Secret は含みません）。

## 3. 昇格フロー (dev → 本番)

```mermaid
sequenceDiagram
    participant Dev as 開発者
    participant VX as VelaUX (dev namespace)
    participant PJ as vela-promote CronJob (infra)
    participant GH as GitHub (k8s-platform)
    participant CS as Config Sync

    Dev->>VX: UI で Application を作り dev で確認
    Dev->>VX: kubectl label ns <dev の Namespace> wax100.io/promote=true (初回のみ)
    PJ->>VX: 毎時 15 分、ラベル付き + 追従対象の Namespace を検出
    PJ->>PJ: Application CR と補助リソースを base + overlays/production に整形
    PJ->>GH: ブランチを push し Pull Request を作成
    PJ->>VX: ラベルを promote=tracked に書き換え
    Dev->>GH: レビューしてマージ
    GH->>CS: Cloud Build 経由で OCI が更新され同期
    CS->>CS: prod-<app> と velaux-sync.yaml を同期 (VelaUX 本番可視化)
```

### 3.1 生成されるもの（正規一覧）

| ファイル                                   | 内容                                                                                                                                       | 再昇格時      |
| :----------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------- | :------------ |
| `base/kustomization.yaml`                  | `application.yaml`（および存在時 `resources.yaml`）を束ねる base Kustomization                                                             | 上書きされる  |
| `base/application.yaml`                    | サニタイズ済み KubeVela `Application` CR（許可した定義のみ。Secret は入らない）。HPA 対象には `hpa-replicas-apply-once` ポリシーを自動付与 | 上書きされる  |
| `base/resources.yaml`                      | 非所有の補助 ConfigMap / ServiceAccount / PVC がある場合のみ生成（無ければ削除）                                                           | 上書き / 削除 |
| `overlays/production/namespace.yaml`       | `prod-<app>` Namespace（`wax100.io/environment: production` + PSS `enforce: baseline`）                                                    | 上書きされる  |
| `overlays/production/velaux-sync.yaml`     | VelaUX の `Production (GitOps Read-Only)` プロジェクト可視化用 ConfigMap（`velaux-store` 内の `tg-local-prod-<app>` / `ev-prod-<app>`）    | 上書きされる  |
| `overlays/production/kustomization.yaml`   | `NamespaceTransformer`（`unsetOnly: true`）で `velaux-sync.yaml` の `namespace: velaux-store` を保ちつつ `prod-<app>` を付与               | **保持**      |
| `overlays/production/ingress.yaml`         | `https://<app>.wax100.io` で公開（dev に Ingress / gateway トレイトがあるか `wax100.io/public=true` のときのみ初回生成）                   | **保持**      |
| `overlays/production/hpa.yaml`             | Deployment コンポーネントごとの HPA（CPU 70%、最小 2・最大 5 台）。RWO PVC 付きや `wax100.io/single-replica=true` には付けず 1 台          | **保持**      |
| `overlays/production/pdb.yaml`             | 複数台で動く Deployment ごとの PodDisruptionBudget（ノードの入れ替え時も最低 1 台を残す。対象が無ければ作らない）                          | **保持**      |
| `overlays/production/external-secret.yaml` | 参照している Secret の雛形（`external-secrets.io/v1`、値は Secret Manager の `prod-<app>_<secret>-<key>`）                                 | **保持**      |

`overlays/production/kustomization.yaml` では `velaux-sync.yaml` の `namespace: velaux-store` を上書きしないよう、`unsetOnly: true` の `NamespaceTransformer` を使って `prod-<app>` を付与します。本番固有の差分（リソース要求、HPA の値、Cloud SQL Auth Proxy 等）は **overlay 側に書いてください**。

**本番は実際の負荷で台数が変わります。** 昇格ジョブは HPA 対象の Deployment コンポーネント（`webservice` / `worker`）から `scaler` / `hpa` / `cpuscaler` トレイトを除去し、代わりに `base/application.yaml` へ KubeVela の **`hpa-replicas-apply-once`**（`apply-once` ポリシー）を自動注入して `vela-core` と HPA の `replicas` 競合を防いだうえで、`overlays/production/hpa.yaml`（最小 2・最大 5・CPU 使用率 70%）を生成します。最小 2 は `apps-pool` が Spot だから（1 本だと回収で止まる）。メモリは指標にしません（使ったメモリを返さないランタイムが多く、増えたまま減らなくなる）。`statefulset` には付けません。`base/application.yaml`（および存在する場合の `base/resources.yaml`）は再昇格のたびに上書きされます。

**Ingress は公開対象のアプリにだけ自動生成されます。** `base/application.yaml` からは dev のホスト名を持つ `gateway` / `ingress-1-20` トレイトを除去し（バックエンド Service を維持するため ClusterIP の `expose` トレイトまたは `ports[].expose: true` を補完）、dev に Ingress / gateway トレイトがあるか dev の Namespace に `wax100.io/public=true` ラベルがあるときだけ、`overlays/production/ingress.yaml`（`<app>.wax100.io`）を生成します。Cloudflare 側の設定も DNS も不要です。

**認証を持たない管理ダッシュボードや社内ツールを公開する場合は、先に Cloudflare Access を被せます。** `terraform/variables.tf`（または Git 対象外の `terraform/terraform.tfvars`）の **`access_protected_apps`** にアプリキーを追加して `terraform apply` を実行すると、`*.wax100.io` ワイルドカードより前に専用ルールが挿入され、Cloudflare Access（エッジ認証）と `cloudflared`（オリジン側 JWT 検証）の両方で保護されます（ルーティング優先順は [ARCHITECTURE.md](ARCHITECTURE.md) の §5）。`hostname` 省略時は `<app>.wax100.io`、`protect_dev = true` で `dev-<app>.wax100.io` も同時保護、`bypass_paths`（完全一致 `/youtube/websub`・前方一致 `/webhooks/*`）で外部 Webhook のみ認証除外、`allowed_emails` でアプリ専用許可リストも設定できます。**無認証公開の隙間をゼロにするため、必ず `terraform apply` 完了後に Ingress（`/`）を公開してください。**

**ExternalSecret は雛形が自動生成されます。** 昇格ジョブは Secret の値を読みません（RBAC 上も読めません）。`Application` の環境変数・`storage.secret`（本番では ExternalSecret 管理とするため `mountOnly: true` を強制）・`imagePullSecrets` や補助リソースから **参照名とキーだけ**を集めて雛形を組み立てます（生成物には `config.kubernetes.io/depends-on` も自動付与します）。値は Secret Manager に `prod-<app>_<secret名>-<キー名>` の ID で登録してください（`prod-<app>` の直後だけ `_` で区切ります。大文字・小文字・`_` はそのまま、`.` は `-` に置き換え。置き換えで重なるときと 255 文字を超えるときは末尾にハッシュが付くので、**PR 本文に出た ID をそのまま使ってください**）。`imagePullSecrets` の Secret は `kubernetes.io/dockerconfigjson` 型で作られ、Secret Manager には docker の `config.json` の中身をそのまま入れます。**登録するまで本番の Pod は起動しません。** PR 本文に必要な ID の一覧が出ます。

**2 台同時に動くと壊れるアプリは、dev の Namespace に `wax100.io/single-replica=true` を付けてから昇格します。** Discord の BOT のように外へ常時接続するアプリは、2 台あると同じ出来事を 2 回処理します（ログや返信が二重になる）。このラベルがあると、昇格ジョブはそのアプリの `webservice` / `worker` コンポーネントに `scaler`（`replicas: 1`）と `k8s-update-strategy`（`Recreate`）を設定し、HPA を付けません（Recreate なので更新中も 2 台が重なりません。代わりに更新時と Spot の回収時は数十秒〜数分止まります）。初回の昇格の前に付けてください。後から付けても、作られた `overlays/production/hpa.yaml` は残るので、手で外します（PR 本文に出ます）。

**ReadWriteOnce の PVC を付けた Deployment には HPA を付けません。** `storage.pvc` / `pvc` トレイトや補助 PVC を検出すると、ディスクは 1 ノードにしか付かないため `replicas: 1`・`Recreate` にし、HPA を付けずに昇格します。また単体 PVC やボリュームテンプレートから `storageClassName: manual`・`volumeName`・`dataSource` を外してクラスタの既定（`standard-rwo` Persistent Disk）で作り直します。

**アプリの DB も同じ Dev Namespace の Application に同居させて昇格します。** アプリの DB（PostgreSQL / MySQL / MariaDB 等）は dev も本番もクラスタ内に置きます。同じ Dev Namespace 内の `Application` に `statefulset` コンポーネント + `storage`（PVC）トレイトとして配置すれば、`vela-promote` がアプリと DB をまとめて `prod-<app>` へ昇格します（DB の中身は空で作成）。アプリ設定内に書かれた dev Namespace 宛ての FQDN（`<Service>.<dev Namespace>.svc.cluster.local`）は、同一 Namespace 内の短縮名 `<Service>` へ自動で書き換えられます。Secret の値は読めないので、Secret Manager に本番の値を入れるときにホスト名を `<Service>` だけにしてください（PR 本文にも出ます）。DB のバックアップは dev・本番とも毎日取られます。本番の PVC のファイル（アップロードなど）も毎日取られます（[BACKUP.md](BACKUP.md)）。なお、本番だけ既存の外部 DB（Cloud SQL 等）に繋ぐため dev 側のローカル DB を昇格したくない場合は、該当コンポーネントの `annotations` / `labels` トレイトに `wax100.io/dev-only: "true"` を付けておくと、`vela-promote` が本番昇格時にそのコンポーネントを自動除外します（他コンポーネントの `dependsOn` やポリシー参照からも自動で外れるため、VelaUX 上は 1 つの Application のまま運用でき、本番の `overlays/production/` に Cloud SQL Auth Proxy 等の接続リソースを置けます。既存 Cloud SQL への IAM 付与は `terraform/variables.tf` の `cloud_sql_client_apps` でオプトインできます）。

### 3.1.1 2 回目以降（追従・イメージ自動更新）

一度 `components/apps/` に載ったアプリは、**ラベル無しで自動的に追従されます**。ジョブが毎時 dev の状態を見に行き、差分があれば PR を立てます。同じアプリの PR が開いている間は新しい PR を立てません。

また、`terraform/variables.tf`（または `terraform/terraform.tfvars`）の `app_build_triggers.<app>.prod_deploy_components` にコンポーネント名を設定しているアプリは、アプリリポジトリへの push を契機に Cloud Build がイメージを `:sha-<commit>` で push した直後、**Dev 環境が停止・削除されていても** `components/apps/<app>/base/application.yaml` と `_result.json` を自動更新します（既存の `vela-promote-github-token` を共用）。反映方式は `prod_deploy_mode` でアプリごとに選べます（`"pr"`〔既定〕: 単一ローリング PR `chore/bump-<app>-image` を作成・更新、`"direct"`: PR を作らず `main` へ fast-forward コミットして `manifest-sync` → Config Sync で自動反映）。

### 3.2 昇格時に落とされるもの・検査されるもの

- `status` と、更新のたびに変わるメタデータ（`resourceVersion` / `uid` / `generation`、OAM のバージョン注釈、`kubectl.kubernetes.io/restartedAt` など）
- dev のスケジューリング・サンドボックス設定（`runtimeClassName: gvisor`・`nodeSelector["sandbox.gke.io/runtime"]`・Kyverno が注入した toleration 等）
- `Application` が所有する子リソース（Deployment / Service / StatefulSet 等は `ownerReferences` または OAM ラベルで除外し、`base/application.yaml` との重複出力を防ぐ）と、既定の ServiceAccount
- **許可リストに無い kind および Definition すべて**。持ち込むのは `ALLOWED_KINDS`（`Application` / `ConfigMap` / `ServiceAccount` / `PersistentVolumeClaim`）と厳選 41 定義（全 48 定義・Application 43 定義から Ingress 系 2 Trait を除いた 5 Component / 23 Trait / 6 Policy / 7 WorkflowStep。Ingress 系 2 Trait は本番 `ingress.yaml` + `expose` へ変換）だけです。**Secret** は入りません（昇格ジョブは RBAC 上も読めません。機密は `ExternalSecret` 経由）。平文機密スキャナが環境変数・ConfigMap・`binaryData`・`command`/`args` 等を再帰検査し、機密らしい値を検知した場合は昇格を中断します
- **NetworkPolicy** は持ち込みません（NetworkPolicy は足し算で効くため、dev の許可を本番に載せると本番が他の Namespace に開きます。Kyverno が配る 3 種 `environment-isolation` / `dev-access-relay` / `dev-to-dev` は無視し、それ以外は PR 本文に名前が出ます）
- PVC の `volumeName` / `storageClassName: manual` / `dataSource` 等の環境依存フィールド、および `gateway` / `ingress-1-20` トレイトの dev ホスト名設定

dev から昇格対象が一時的に消えても（アプリの削除や再デプロイの途中）、**本番の定義は変更しません**。本番から外すときは `components/apps/<app>` を消す PR を人が出します。

### 3.3 昇格後

その Namespace は Config Sync の管理下に入り、VelaUX UI/API 層（`waxsd100/velaux` PR #16）・K8s RBAC・`velaux-cluster-boundary` VAP・Kyverno `velaux-namespace-boundary` の 4 層が VelaUX からの書き込みを拒否します。一方で `overlays/production/velaux-sync.yaml` により、VelaUX の `Production (GitOps Read-Only)` プロジェクトから状態・トポロジ・Pod・ログ・イベントを確認できます。本番の変更は `components/apps/` への PR で行い、dev 側を更新すれば追従 PR が自動で立ちます。

`vela-promote` や `prod_deploy_mode = "pr"` の PR マージは手動ですが、アプリ単位で `prod_deploy_mode = "direct"` を明示した場合は、アプリのイメージ更新のみ `main` へ fast-forward コミットして自動反映できます（`:sha-<commit>` が Git 履歴に残るため `git revert` でロールバック可能）。

## 4. 経路が交差する箇所

| 事象                                 | 影響                                                                                                                                                                                                                                                               |
| :----------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Kyverno のレジストリ書き換えポリシー | KubeVela / VelaUX がデプロイするアプリの Pod にも適用される。`*.pkg.dev`（Artifact Registry の `apps` リポジトリ等）は書き換え対象外のため、プライベートイメージは `apps` リポジトリ経由なら除外設定も `imagePullSecrets` も不要                                   |
| Kyverno の既定 requests              | requests も limits も書いていないアプリのコンテナに `cpu: 100m` / `memory: 128Mi` の requests が入る（作成時のみ）。requests が 0 のままだとオートスケーラが apps-pool を増やさず、HPA も使用率を計算できないため。本番で変えたいときは overlay で requests を書く |
| `apps-pool` の上限                   | `apps_pool_max_nodes` を超えるとアプリが Pending になる。VelaUX 側からは「起動しない」ように見える                                                                                                                                                                 |
| Namespace の間の通信の遮断           | dev（`usage.oam.dev/runtime=target`）と `prod-*` の Pod は同じ Namespace と ingress-nginx からしか受けない（Kyverno の `environment-isolation`）。dev 同士は `dev-to-dev` により通信できる。本番で別のアプリにつなぐなら本番の overlay に NetworkPolicy を足す     |
| KubeVela / VelaUX 本体の停止         | 稼働中のアプリは動き続ける。dev の新規編集・VelaUX の閲覧が一時停止するのみ。本番の Config Sync 適用済みワークロードには影響しない（ただし `vela-core` 停止中は新規 `Application` の Webhook 検証が `failurePolicy: Fail` で一時保留される）                       |
| `velaux-store` の喪失                | `infra/manifest-backup` の日次暗号化スナップショット（`--tag velaux-store`・`--tag manifests`）から復旧可能。本番は Git + Config Sync のため無傷                                                                                                                   |

## 5. 認証情報

- **Cloud Build → Artifact Registry（基盤 OCI）**: `cloudbuild-sa` サービスアカウント（`config-sync-repo` 限定、`terraform/gitops.tf`）
- **Cloud Build → Artifact Registry（アプリイメージ）**: `app-builder-sa` サービスアカウント（`apps` リポジトリ限定、`terraform/app-builds.tf`）
- **Config Sync → Artifact Registry**: `config-sync-sa` + Workload Identity。リポジトリ認証情報をクラスタに置かない
- **KubeVela (`vela-core`) → GKE API**: `vela-system/kubevela-vela-core` ServiceAccount（最小権限 `kubevela-vela-core:manager` + VAP `vela-core-cluster-boundary`）
- **VelaUX → GKE API**: `vela-system/kubevela-ux` ServiceAccount（最小権限 `velaux-minimal` + `velaux-store-datastore` + VAP `velaux-cluster-boundary`）
- **昇格ジョブ / アプリビルド本番更新 → GitHub**: Secret Manager の `vela-promote-github-token`（`k8s-platform` の Contents / Pull requests: Read and write。`vela-promote` は Namespace `infra` の ExternalSecret 経由、`app-builder-sa` は `prod_deploy_components` 有効時に単一 Secret 限定の `secretAccessor` 経由で参照）

<#
.SYNOPSIS
  dev のアプリ（gVisor で動く）に Windows PowerShell から kubectl port-forward する。

.DESCRIPTION
  GKE Sandbox（gVisor）の Pod には直接 kubectl port-forward できないため、
  Namespace dev-access に gVisor 無しの中継 Pod（socat）を一時的に作成して転送する。
  Ctrl-C で終了すると中継 Pod は自動で削除される（最大 8 時間で自動停止）。

  手元:<LocalPort> -> dev-access の中継 Pod:10000 -> <Namespace> の <Target>:<Port>
  本番（prod-*）や保護されたプラットフォーム Namespace には接続できない。

.EXAMPLE
  .\hack\dev-port-forward.ps1 dev-robopolice robopolice-postgres 5432
.EXAMPLE
  .\hack\dev-port-forward.ps1 dev-robopolice robopolice-postgres 5432 15432
.EXAMPLE
  .\hack\dev-port-forward.ps1 dev-robopolice robopolice-postgres 5432 -Context wax100-dev
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true, Position = 0)]
  [string]$Namespace,

  [Parameter(Mandatory = $true, Position = 1)]
  [string]$Target,

  [Parameter(Mandatory = $true, Position = 2)]
  [int]$Port,

  [Parameter(Mandatory = $false, Position = 3)]
  [int]$LocalPort = 0,

  [Parameter(Mandatory = $false)]
  [string]$Context = $env:KUBECTL_CONTEXT
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($LocalPort -eq 0) {
  $LocalPort = $Port
}

$ReservedNamespacePatterns = @(
  'prod', 'prod-*', 'default', 'kube-*', 'gke-*', 'gmp-*', 'config-management-*', 'resource-group-system',
  'vela-system', 'velaux-store', 'infra', 'external-secrets', 'kyverno', 'reloader', 'headlamp', 'dev-access'
)

foreach ($pattern in $ReservedNamespacePatterns) {
  if ($Namespace -like $pattern) {
    Write-Error "Namespace '$Namespace' には dev-port-forward.ps1 で接続できません（dev 対象外・NetworkPolicy で遮断されています）"
    exit 1
  }
}

function Test-DnsLabel([string]$Value) {
  return ($Value.Length -ge 1 -and $Value.Length -le 63 -and ($Value -cmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'))
}

function Test-ValidPort([int]$Value) {
  return ($Value -ge 1 -and $Value -le 65535)
}

if (-not (Test-DnsLabel $Namespace)) {
  Write-Error "NAMESPACE が不正です（DNS-1123 ラベル形式で指定してください）: $Namespace"
  exit 1
}

if (-not (Test-DnsLabel $Target)) {
  Write-Error "TARGET が不正です（DNS-1123 ラベル形式で指定してください）: $Target"
  exit 1
}

if (-not (Test-ValidPort $Port)) {
  Write-Error "PORT が不正です（1〜65535 の整数で指定してください）: $Port"
  exit 1
}

if (-not (Test-ValidPort $LocalPort)) {
  Write-Error "LOCAL_PORT が不正です（1〜65535 の整数で指定してください）: $LocalPort"
  exit 1
}

if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) {
  Write-Error 'kubectl が見つかりません。PATH に kubectl を追加してください。'
  exit 1
}

$KubectlBaseArgs = @()
if (-not [string]::IsNullOrEmpty($Context)) {
  if ($Context.StartsWith('-') -or $Context -match '[\s\p{C}]') {
    Write-Error "KUBECTL_CONTEXT が不正です: $Context"
    exit 1
  }
  $KubectlBaseArgs += "--context=$Context"
}

$RelayNamespace = 'dev-access'

# 宛先 Namespace・ラベル・Service の存在確認
$nsLabel = & kubectl @KubectlBaseArgs get namespace $Namespace -o "jsonpath={.metadata.labels.usage\.oam\.dev/runtime}"
if ($LASTEXITCODE -ne 0) {
  Write-Error "Namespace '$Namespace' の取得に失敗しました（存在しないかアクセス権限がありません）"
  exit 1
}

$managedBy = & kubectl @KubectlBaseArgs get namespace $Namespace -o "jsonpath={.metadata.labels.app\.kubernetes\.io/managed-by}"
if ($LASTEXITCODE -ne 0) {
  Write-Error "Namespace '$Namespace' の管理ラベル取得に失敗しました"
  exit 1
}

if ($managedBy -eq 'configmanagement.gke.io') {
  Write-Error "Namespace '$Namespace' は Config Sync 管理下のため接続できません（dev-access/egress-restrict で遮断されます）"
  exit 1
}

if ($nsLabel -ne 'target') {
  Write-Error "Namespace '$Namespace' にラベル usage.oam.dev/runtime=target が無いため接続できません（dev-access/egress-restrict で遮断されます）"
  exit 1
}

& kubectl @KubectlBaseArgs get service -n $Namespace $Target | Out-Null
if ($LASTEXITCODE -ne 0) {
  Write-Error "Service '$Namespace/$Target' が見つかりません"
  exit 1
}

$podSuffix = ([guid]::NewGuid().ToString('N')).Substring(0, 12)
$pod = "port-forward-relay-$podSuffix"

$manifest = @"
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $RelayNamespace
  labels:
    app.kubernetes.io/name: port-forward-relay
spec:
  restartPolicy: Never
  activeDeadlineSeconds: 28800
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: socat
      image: alpine/socat:1.8.1.3@sha256:71131702f671a88b3808a70b7330f9679cd9b9933adcafadc191508edfe55bba
      args: ["TCP-LISTEN:10000,fork,reuseaddr", "TCP:${Target}.${Namespace}.svc.cluster.local:${Port},connect-timeout=10"]
      ports:
        - containerPort: 10000
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          memory: 64Mi
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
"@

$podCreated = $false
try {
  $manifest | & kubectl @KubectlBaseArgs create -f - | Out-Null
  if ($LASTEXITCODE -ne 0) {
    throw "中継 Pod '$RelayNamespace/$pod' の作成に失敗しました"
  }
  $podCreated = $true

  $runtime = & kubectl @KubectlBaseArgs get pod -n $RelayNamespace $pod -o 'jsonpath={.spec.runtimeClassName}'
  if (-not [string]::IsNullOrEmpty($runtime)) {
    throw "中継 Pod が $runtime で作られました（port-forward できません）。$RelayNamespace にラベル usage.oam.dev/runtime が付いていないか確認してください"
  }

  & kubectl @KubectlBaseArgs wait --for=condition=Ready -n $RelayNamespace "pod/$pod" --timeout=180s | Out-Null
  if ($LASTEXITCODE -ne 0) {
    throw "中継 Pod '$RelayNamespace/$pod' が Ready になりませんでした"
  }

  Write-Host "127.0.0.1:$LocalPort -> ${Namespace}/${Target}:${Port}（Ctrl-C で終了し、中継 Pod を消します）"
  & kubectl @KubectlBaseArgs port-forward --address 127.0.0.1 -n $RelayNamespace "pod/$pod" "${LocalPort}:10000"
} finally {
  if ($podCreated) {
    & kubectl @KubectlBaseArgs delete pod -n $RelayNamespace $pod --ignore-not-found --wait=false | Out-Null
    if ($LASTEXITCODE -ne 0) {
      Write-Warning "中継 Pod '$RelayNamespace/$pod' の削除に失敗しました。手動で削除してください: kubectl delete pod -n $RelayNamespace $pod"
    }
  }
}

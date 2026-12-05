<#
.SYNOPSIS
  Port-forward to a dev Service running in GKE Sandbox (gVisor) from Windows PowerShell.

.DESCRIPTION
  GKE Sandbox (gVisor) Pods cannot be port-forwarded directly.
  This script creates a temporary non-gVisor socat relay Pod in the dev-access Namespace
  and forwards traffic:
    127.0.0.1:<LocalPort> -> dev-access relay Pod:10000 -> <Namespace>/<Target>:<Port>
  Press Ctrl-C to stop; the relay Pod is deleted automatically (or expires after 8 hours).
  Production (prod-*) and protected platform Namespaces are blocked.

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

function Exit-WithError([string]$Message) {
  [Console]::Error.WriteLine("ERROR: $Message")
  exit 1
}

if ($LocalPort -eq 0) {
  $LocalPort = $Port
}

$ReservedNamespacePatterns = @(
  'prod', 'prod-*', 'default', 'kube-*', 'gke-*', 'gmp-*', 'config-management-*', 'resource-group-system',
  'vela-system', 'velaux-store', 'infra', 'external-secrets', 'kyverno', 'reloader', 'headlamp', 'dev-access'
)

foreach ($pattern in $ReservedNamespacePatterns) {
  if ($Namespace -like $pattern) {
    Exit-WithError "Namespace '$Namespace' is blocked (non-dev or protected by NetworkPolicy)."
  }
}

function Test-DnsLabel([string]$Value) {
  return ($Value.Length -ge 1 -and $Value.Length -le 63 -and ($Value -cmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'))
}

function Test-ValidPort([int]$Value) {
  return ($Value -ge 1 -and $Value -le 65535)
}

if (-not (Test-DnsLabel $Namespace)) {
  Exit-WithError "Invalid NAMESPACE (must be a DNS-1123 label): $Namespace"
}

if (-not (Test-DnsLabel $Target)) {
  Exit-WithError "Invalid TARGET (must be a DNS-1123 label): $Target"
}

if (-not (Test-ValidPort $Port)) {
  Exit-WithError "Invalid PORT (must be 1..65535): $Port"
}

if (-not (Test-ValidPort $LocalPort)) {
  Exit-WithError "Invalid LOCAL_PORT (must be 1..65535): $LocalPort"
}

if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) {
  Exit-WithError 'kubectl not found in PATH.'
}

$KubectlBaseArgs = @()
if (-not [string]::IsNullOrEmpty($Context)) {
  if ($Context.StartsWith('-') -or $Context -match '[\s\p{C}]') {
    Exit-WithError "Invalid KUBECTL_CONTEXT: $Context"
  }
  $KubectlBaseArgs += "--context=$Context"
}

$RelayNamespace = 'dev-access'

# Verify target Namespace labels and Service before creating the relay Pod
$nsLabel = & kubectl @KubectlBaseArgs get namespace $Namespace -o 'jsonpath={.metadata.labels.usage\.oam\.dev/runtime}'
if ($LASTEXITCODE -ne 0) {
  Exit-WithError "Failed to get Namespace '$Namespace' (not found or permission denied)."
}

$managedBy = & kubectl @KubectlBaseArgs get namespace $Namespace -o 'jsonpath={.metadata.labels.app\.kubernetes\.io/managed-by}'
if ($LASTEXITCODE -ne 0) {
  Exit-WithError "Failed to read management label of Namespace '$Namespace'."
}

if ($managedBy -eq 'configmanagement.gke.io') {
  Exit-WithError "Namespace '$Namespace' is managed by Config Sync and blocked by dev-access/egress-restrict."
}

if ($nsLabel -ne 'target') {
  Exit-WithError "Namespace '$Namespace' lacks label usage.oam.dev/runtime=target (blocked by dev-access/egress-restrict)."
}

& kubectl @KubectlBaseArgs get service -n $Namespace $Target | Out-Null
if ($LASTEXITCODE -ne 0) {
  Exit-WithError "Service '$Namespace/$Target' not found."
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
    throw "Failed to create relay Pod '$RelayNamespace/$pod'."
  }
  $podCreated = $true

  $runtime = & kubectl @KubectlBaseArgs get pod -n $RelayNamespace $pod -o 'jsonpath={.spec.runtimeClassName}'
  if (-not [string]::IsNullOrEmpty($runtime)) {
    throw "Relay Pod was scheduled with runtime '$runtime' (cannot port-forward). Check labels on '$RelayNamespace'."
  }

  & kubectl @KubectlBaseArgs wait --for=condition=Ready -n $RelayNamespace "pod/$pod" --timeout=180s | Out-Null
  if ($LASTEXITCODE -ne 0) {
    throw "Relay Pod '$RelayNamespace/$pod' did not become Ready in time."
  }

  Write-Host "127.0.0.1:$LocalPort -> ${Namespace}/${Target}:${Port} (Press Ctrl-C to stop and delete relay Pod)"
  & kubectl @KubectlBaseArgs port-forward --address 127.0.0.1 -n $RelayNamespace "pod/$pod" "${LocalPort}:10000"
} finally {
  if ($podCreated) {
    & kubectl @KubectlBaseArgs delete pod -n $RelayNamespace $pod --ignore-not-found --wait=false | Out-Null
    if ($LASTEXITCODE -ne 0) {
      Write-Warning "Failed to delete relay Pod '$RelayNamespace/$pod'. Delete it manually: kubectl delete pod -n $RelayNamespace $pod"
    }
  }
}

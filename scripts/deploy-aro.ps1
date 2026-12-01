#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $ResourceGroup,
    [Parameter(Mandatory)][string] $AroResourceGroup,
    [Parameter(Mandatory)][string] $AroClusterName,
    [Parameter(Mandatory)]
    [ValidatePattern('(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Storage/storageAccounts/[^/]+$')]
    [string] $StorageResourceId,
    [Parameter(Mandatory)]
    [ValidatePattern('(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.CognitiveServices/accounts/[^/]+/projects/[^/]+$')]
    [string] $FoundryProjectResourceId,
    [ValidateLength(1,63)]
    [ValidatePattern('^[a-z0-9]([-a-z0-9]*[a-z0-9])?$')]
    [string] $Namespace = 'azure-mcp',
    [string] $IdentityName = "azure-mcp-$Namespace",
    [string] $Image = 'mcr.microsoft.com/azure-sdk/azure-mcp:latest',
    [string] $ServiceManagementReference = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-Tool {
    param([string] $Tool, [string[]] $ToolArguments)
    $result = & $Tool @ToolArguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Tool failed with exit code $LASTEXITCODE ($($ToolArguments -join ' '))."
    }
    return $result
}

foreach ($tool in @('az', 'oc')) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "Install '$tool' and sign in before running this script."
    }
}

# Capture the context and subscription once; never change the user's active selections.
$account = (Invoke-Tool az @('account', 'show', '-o', 'json')) | ConvertFrom-Json
$subscriptionId = $account.id
$context = ((Invoke-Tool oc @('config', 'current-context')) -join "`n").Trim()
if (-not $context) { throw 'Sign in to the target ARO cluster with oc login first.' }
$ocArguments = @('--context', $context)
$cluster = (Invoke-Tool az @(
    'aro', 'show', '--resource-group', $AroResourceGroup, '--name', $AroClusterName,
    '--subscription', $subscriptionId, '-o', 'json'
)) | ConvertFrom-Json
$server = ((Invoke-Tool oc ($ocArguments + @('whoami', '--show-server'))) -join "`n").Trim()
if ($server.TrimEnd('/') -ne $cluster.apiserverProfile.url.TrimEnd('/')) {
    throw 'The current oc context does not match the specified ARO cluster. Run oc login against its API URL.'
}

$issuer = ((Invoke-Tool oc ($ocArguments + @(
    'get', 'authentication', 'cluster', '-o', 'jsonpath={.spec.serviceAccountIssuer}'
))) -join "`n").Trim()
$issuerUri = $null
if (-not [uri]::TryCreate($issuer, [UriKind]::Absolute, [ref] $issuerUri) -or
    $issuerUri.Scheme -ne 'https' -or $issuerUri.Host -match '(^localhost$|\.svc$|\.local$)') {
    throw 'ARO requires a public HTTPS OIDC serviceAccountIssuer for Workload Identity. Configure the cluster before deploying.'
}
Invoke-Tool oc ($ocArguments + @(
    'get', 'deployment', 'pod-identity-webhook', '-n', 'openshift-cloud-credential-operator', '-o', 'name'
)) | Out-Host

$root = Split-Path $PSScriptRoot -Parent
$deployment = (Invoke-Tool az @(
    'deployment', 'group', 'create', '--name', $Namespace,
    '--resource-group', $ResourceGroup, '--subscription', $subscriptionId,
    '--template-file', (Join-Path $root 'infra\aro.bicep'),
    '--parameters', "storageResourceId=$StorageResourceId",
    "foundryProjectResourceId=$FoundryProjectResourceId", "oidcIssuer=$issuer",
    "namespace=$Namespace", "identityName=$IdentityName",
    "serviceManagementReference=$ServiceManagementReference",
    '--only-show-errors', '-o', 'json'
)) | ConvertFrom-Json
$outputs = $deployment.properties.outputs

$manifest = Invoke-Tool oc ($ocArguments + @(
    'process', '--local', '-f', (Join-Path $root 'openshift\azure-mcp.yaml'),
    '-p', "NAMESPACE=$Namespace",
    '-p', "AZURE_CLIENT_ID=$($outputs.AZURE_CLIENT_ID.value)",
    '-p', "AZURE_TENANT_ID=$($outputs.AZURE_TENANT_ID.value)",
    '-p', "ENTRA_APP_CLIENT_ID=$($outputs.ENTRA_APP_CLIENT_ID.value)",
    '-p', "IMAGE=$Image", '-o', 'json'
))
$manifest | & oc @ocArguments apply -f - | Out-Host
if ($LASTEXITCODE -ne 0) { throw 'oc apply failed. Inspect the error above and rerun after correcting it.' }

# Existing pods must pick up changed service-account annotations and refreshed image tags.
Invoke-Tool oc ($ocArguments + @('-n', $Namespace, 'rollout', 'restart', 'deployment/azure-mcp')) | Out-Host
Invoke-Tool oc ($ocArguments + @(
    '-n', $Namespace, 'rollout', 'status', 'deployment/azure-mcp', '--timeout=300s'
)) | Out-Host
$route = (Invoke-Tool oc ($ocArguments + @('-n', $Namespace, 'get', 'route', 'azure-mcp', '-o', 'json'))) | ConvertFrom-Json
$admitted = @($route.status.ingress | Where-Object {
    @($_.conditions | Where-Object { $_.type -eq 'Admitted' -and $_.status -eq 'True' }).Count -gt 0
})
if ($admitted.Count -eq 0) { throw 'The OpenShift router has not admitted the MCP Route. Inspect oc describe route azure-mcp.' }

[pscustomobject]@{
    MCP_SERVER_URL = "https://$($route.spec.host)"
    ENTRA_APP_CLIENT_ID = $outputs.ENTRA_APP_CLIENT_ID.value
    ENTRA_APP_OBJECT_ID = $outputs.ENTRA_APP_OBJECT_ID.value
    MANAGED_IDENTITY_RESOURCE_ID = $outputs.MANAGED_IDENTITY_RESOURCE_ID.value
    NAMESPACE = $Namespace
}

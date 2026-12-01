#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$deployScript = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts\deploy-aro.ps1'
$testState = @{
    Calls = [System.Collections.Generic.List[object]]::new()
    Scenario = 'success'
    AppliedManifest = ''
}

function Assert-True([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

# Mock CLI boundaries so the actual orchestration can run without Azure/ARO access.
function az {
    $testState.Calls.Add(@{ Tool = 'az'; Arguments = @($args) })
    $global:LASTEXITCODE = 0
    switch ("$($args[0]) $($args[1])") {
        'account show' { '{"id":"test-subscription"}' }
        'aro show' { '{"apiserverProfile":{"url":"https://api.example.com:6443/"}}' }
        'deployment group' {
            if ($testState.Scenario -eq 'deployment-failure') {
                $global:LASTEXITCODE = 1
                return
            }
            @{
                properties = @{
                    outputs = @{
                        AZURE_CLIENT_ID = @{ value = 'outbound-client' }
                        AZURE_TENANT_ID = @{ value = 'tenant' }
                        ENTRA_APP_CLIENT_ID = @{ value = 'inbound-client' }
                        ENTRA_APP_OBJECT_ID = @{ value = 'app-object' }
                        MANAGED_IDENTITY_RESOURCE_ID = @{ value = '/identity' }
                    }
                }
            } | ConvertTo-Json -Depth 6
        }
        default { throw "Unexpected az call: $args" }
    }
}

function oc {
    $testState.Calls.Add(@{ Tool = 'oc'; Arguments = @($args) })
    $global:LASTEXITCODE = 0
    $command = $args -join ' '
    switch -Regex ($command) {
        'config current-context$' { 'test-context'; break }
        'whoami --show-server$' {
            if ($testState.Scenario -eq 'wrong-cluster') { 'https://other.example.com:6443' }
            else { 'https://api.example.com:6443' }
            break
        }
        'get authentication cluster' {
            if ($testState.Scenario -eq 'missing-issuer') { '' }
            else { 'https://example.oic.aro.azure.net/tenant/cluster' }
            break
        }
        'get deployment pod-identity-webhook' {
            if ($testState.Scenario -eq 'missing-webhook') { $global:LASTEXITCODE = 1 }
            else { 'deployment.apps/pod-identity-webhook' }
            break
        }
        'process --local' { '{"apiVersion":"v1","kind":"List","items":[]}'; break }
        'apply -f -$' {
            $testState.AppliedManifest = $input -join "`n"
            if ($testState.Scenario -eq 'apply-failure') { $global:LASTEXITCODE = 1 }
            break
        }
        'rollout restart' { break }
        'rollout status' {
            if ($testState.Scenario -eq 'rollout-failure') { $global:LASTEXITCODE = 1 }
            break
        }
        'get route azure-mcp' {
            $status = if ($testState.Scenario -eq 'route-rejected') { 'False' } else { 'True' }
            @{
                spec = @{ host = 'mcp.apps.example.com' }
                status = @{ ingress = @(@{ conditions = @(@{ type = 'Admitted'; status = $status }) }) }
            } | ConvertTo-Json -Depth 8
            break
        }
        default { throw "Unexpected oc call: $args" }
    }
}

$parameters = @{
    ResourceGroup = 'mcp-rg'
    AroResourceGroup = 'aro-rg'
    AroClusterName = 'aro'
    StorageResourceId = '/subscriptions/sub/resourceGroups/storage-rg/providers/Microsoft.Storage/storageAccounts/storage'
    Namespace = 'custom-mcp'
    Image = 'registry.example.com/mcp@sha256:test'
}

$result = & $deployScript @parameters
Assert-True ($result.MCP_SERVER_URL -eq 'https://mcp.apps.example.com') 'The admitted Route must supply the HTTPS endpoint.'
Assert-True ($result.ENTRA_APP_CLIENT_ID -eq 'inbound-client') 'The audience must be the incoming API identity, not the outgoing identity.'
Assert-True (($testState.AppliedManifest | ConvertFrom-Json).kind -eq 'List') 'The processed manifest must reach oc apply through stdin.'
$deploymentCall = @($testState.Calls | Where-Object { $_.Tool -eq 'az' -and $_.Arguments[0] -eq 'deployment' })[0]
$parameterNames = @($deploymentCall.Arguments | Where-Object { $_ -match '^[a-zA-Z]+=' } | ForEach-Object { ($_ -split '=', 2)[0] } | Sort-Object)
Assert-True (($parameterNames -join ',') -eq 'identityName,namespace,oidcIssuer,serviceManagementReference,storageResourceId') 'The Azure deployment must only receive the parameters needed to host the server.'
Assert-True ($deploymentCall.Arguments -contains 'namespace=custom-mcp') 'Federation must use the requested namespace.'
Assert-True ($deploymentCall.Arguments -contains 'identityName=azure-mcp-custom-mcp') 'Namespaces must have separate default identities.'
$processCall = @($testState.Calls | Where-Object { $_.Tool -eq 'oc' -and $_.Arguments -contains 'process' })[0]
Assert-True ($processCall.Arguments -contains 'NAMESPACE=custom-mcp') 'The pod namespace must match federation.'
Assert-True ($processCall.Arguments -contains 'AZURE_CLIENT_ID=outbound-client') 'The ServiceAccount must use the outgoing identity.'
Assert-True ($processCall.Arguments -contains "IMAGE=$($parameters.Image)") 'The requested immutable image must reach the template.'
foreach ($call in @($testState.Calls | Where-Object { $_.Tool -eq 'oc' -and $_.Arguments[0] -ne 'config' })) {
    Assert-True ($call.Arguments[0] -eq '--context' -and $call.Arguments[1] -eq 'test-context') 'Every cluster operation must pin the verified context.'
}

$failureScenarios = @{
    'wrong-cluster' = 'does not match'
    'missing-issuer' = 'public HTTPS OIDC'
    'missing-webhook' = 'oc failed with exit code'
    'deployment-failure' = 'az failed with exit code'
    'apply-failure' = 'oc apply failed'
    'rollout-failure' = 'oc failed with exit code'
    'route-rejected' = 'has not admitted'
}
foreach ($scenario in $failureScenarios.Keys) {
    $testState.Scenario = $scenario
    $testState.Calls.Clear()
    $failed = $false
    try { & $deployScript @parameters | Out-Null }
    catch {
        $failed = $true
        Assert-True ($_.Exception.Message.Contains($failureScenarios[$scenario])) "Scenario '$scenario' failed for the wrong reason: $_"
    }
    Assert-True $failed "Scenario '$scenario' must fail rather than report success."
    if ($scenario -in @('wrong-cluster', 'missing-issuer', 'missing-webhook')) {
        $mutations = @($testState.Calls | Where-Object {
            ($_.Tool -eq 'az' -and $_.Arguments[0] -eq 'deployment') -or $_.Arguments -contains 'apply'
        })
        Assert-True ($mutations.Count -eq 0) "Scenario '$scenario' must stop before any mutation."
    }
    if ($scenario -eq 'deployment-failure') {
        Assert-True (@($testState.Calls | Where-Object { $_.Arguments -contains 'apply' }).Count -eq 0) 'Failed Azure provisioning must not apply a workload.'
    }
}

$testState.Scenario = 'success'
$parameters.Namespace = 'a' * 63
$testState.Calls.Clear()
& $deployScript @parameters | Out-Null
$deploymentCall = @($testState.Calls | Where-Object { $_.Tool -eq 'az' -and $_.Arguments[0] -eq 'deployment' })[0]
$nameIndex = [Array]::IndexOf($deploymentCall.Arguments, '--name') + 1
Assert-True ($deploymentCall.Arguments[$nameIndex].Length -le 64) 'A valid maximum-length namespace must not exceed the ARM deployment name limit.'

Write-Host 'PASS: deployment wiring, context isolation, and seven failure scenarios.'

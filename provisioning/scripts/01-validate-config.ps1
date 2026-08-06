<#
    Validates ia-config.yaml against its own governance_rules — no
    tenant access required. Run this on every PR that touches
    ia-config.yaml, before any provisioning script runs against a real
    tenant.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force

$config = Get-KbConfig
$failures = Test-KbGovernanceRules -Config $config

if ($failures.Count -gt 0) {
    Write-Host "ia-config.yaml FAILED governance validation:" -ForegroundColor Red
    $failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    exit 1
}

$scopeCount = $config.scopes.Count
Write-Host "ia-config.yaml passed governance validation. $scopeCount scopes -> $($scopeCount * 4) libraries, $($scopeCount * 4) Entra groups." -ForegroundColor Green

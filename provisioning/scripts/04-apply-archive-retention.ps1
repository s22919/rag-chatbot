<#
    Applies the Purview retention label to every scope's Archive
    library: delete 90 days after the label is applied on arrival, per
    docs/information-architecture/sharepoint-ia-design.md's "Archive
    specifics" section and ia-config.yaml's
    lifecycle_libraries.archive.retention block.

    Requires -Environment to resolve absolute site URLs — see
    provisioning/environments/README.md.

    NOT IMPLEMENTED beyond the dry-run listing below — Purview
    retention label creation/assignment is typically a one-time tenant
    ("delete after 90 days, auto-apply on item creation in this
    library") + PnP.PowerShell/Purview cmdlets to bind the label to
    each library. Verify current cmdlet surface (Set-PnPLabel or the
    Purview compliance PowerShell module, depending on how the label
    itself was authored) before wiring this in for real.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

$config = Get-KbConfig
$archive = $config.lifecycle_libraries | Where-Object { $_.key -eq 'archive' }
if (-not $archive -or $archive.agent_reachable -ne $false) {
    throw "Refusing to proceed: archive library config failed the agent_reachable=false invariant. Run 01-validate-config.ps1."
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment

foreach ($s in (Get-KbExpectedSitePaths -Config $config)) {
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $s.Path -Overlay $overlay
    Write-Host "Would bind retention label (delete_after_days=$($archive.retention.delete_after_days), trigger=$($archive.retention.trigger)) to: $siteUrl/$($archive.key)"
    # TODO: bind the tenant's pre-created retention label to this library.
}

Write-Host "Dry-run complete. This script only binds a label to a library — the label itself (delete-after-90-days, auto-apply-on-arrival) must exist in Purview compliance center first; it isn't created here."

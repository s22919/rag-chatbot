<#
    Creates one SharePoint site per scope and the fixed 4-library
    lifecycle template inside each, per docs/information-architecture/
    sharepoint-ia-design.md and naming-conventions.md.

    Requires -Environment to resolve absolute site URLs (ia-config.yaml
    only has tenant-relative paths — see provisioning/environments/
    README.md) and to record newly-created site IDs into the right
    overlay's resolved_sites cache. Run 06-validate-environment.ps1
    afterward to confirm everything expected actually got resolved.

    Depends on New-KbSharePointSite / New-KbSharePointLibrary
    (provisioning/modules/KbProvisioning.psm1), currently stubs.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

$config = Get-KbConfig
$failures = Test-KbGovernanceRules -Config $config
if ($failures.Count -gt 0) {
    throw "Refusing to provision: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details."
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$changed = $false

foreach ($s in (Get-KbExpectedSitePaths -Config $config)) {
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $s.Path -Overlay $overlay
    if ($overlay.resolved_sites[$s.Path]) {
        Write-Host "Already resolved in '$Environment': $siteUrl -> $($overlay.resolved_sites[$s.Path])"
    } else {
        Write-Host "Would create site: $siteUrl (scope: $($s.Scope))"
        # $newSite = New-KbSharePointSite -Url $siteUrl -Title "Knowledge Base - $($s.Scope)"
        # $overlay.resolved_sites[$s.Path] = $newSite.Id
        # $changed = $true
    }

    foreach ($lib in $config.lifecycle_libraries) {
        Write-Host "  Would create library: $siteUrl/$($lib.key) (content type: $($lib.content_type), agent_reachable: $($lib.agent_reachable))"
        # New-KbSharePointLibrary -SiteUrl $siteUrl -InternalName $lib.key -DisplayName $lib.display_name -ContentTypeKey $lib.content_type
    }
}

if ($changed) {
    Save-KbEnvironmentOverlay -Environment $Environment -Overlay $overlay
    Write-Host "Recorded newly-created site IDs into provisioning/environments/$Environment.yaml"
} else {
    Write-Host "Dry-run complete (no sites actually created — New-KbSharePointSite is still a stub). Uncomment the block above once it's implemented against your verified PnP.PowerShell module version, then re-run to populate provisioning/environments/$Environment.yaml."
}

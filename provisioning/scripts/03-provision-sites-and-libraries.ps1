<#
    Creates one SharePoint site per scope and the fixed 4-library
    lifecycle template inside each, per docs/information-architecture/
    sharepoint-ia-design.md and naming-conventions.md.

    Depends on New-KbSharePointSite / New-KbSharePointLibrary
    (provisioning/modules/KbProvisioning.psm1), currently stubs.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

$config = Get-KbConfig
$failures = Test-KbGovernanceRules -Config $config
if ($failures.Count -gt 0) {
    throw "Refusing to provision: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details."
}

function Get-KbSiteUrl {
    param($Scope, $NamingTemplates)
    switch ($Scope.type) {
        'org'        { return $NamingTemplates.site_url_template.org }
        'department' { return $NamingTemplates.site_url_template.department -replace '\{code\}', $Scope.code }
        'team'       { return ($NamingTemplates.site_url_template.team -replace '\{dept_code\}', $Scope.dept_code) -replace '\{code\}', $Scope.code }
    }
}

foreach ($scope in $config.scopes) {
    $siteUrl = Get-KbSiteUrl -Scope $scope -NamingTemplates $config.naming
    Write-Host "Would create site: $siteUrl (scope: $($scope.display_name))"
    # New-KbSharePointSite -Url $siteUrl -Title "Knowledge Base - $($scope.display_name)"

    foreach ($lib in $config.lifecycle_libraries) {
        Write-Host "  Would create library: $siteUrl/$($lib.key) (content type: $($lib.content_type), agent_reachable: $($lib.agent_reachable))"
        # New-KbSharePointLibrary -SiteUrl $siteUrl -InternalName $lib.key -DisplayName $lib.display_name -ContentTypeKey $lib.content_type
    }
}

Write-Host "Dry-run complete. Uncomment the New-KbSharePoint* calls once those functions are implemented against your verified PnP.PowerShell module version."

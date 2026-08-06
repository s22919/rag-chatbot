<#
    Registers Copilot Studio knowledge sources at library-URL
    granularity, generated exclusively from ia-config.yaml — the
    enforcement point for CLAUDE.md rule 3. Never registers a
    site-level URL. Never registers a library where agent_reachable is
    false (archive; and, per the FR-8b design decision, pending is
    never indexed either — see docs/requirements/
    fr-8b-pending-content-design-note.md, it uses a metadata-lookup
    Action instead of being a knowledge source at all).

    Depends on Register-KbKnowledgeSource (provisioning/modules/
    KbProvisioning.psm1), currently a stub pending confirmation of the
    current Copilot Studio provisioning API surface.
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
    foreach ($lib in $config.lifecycle_libraries) {
        $libraryUrl = "$siteUrl/$($lib.key)"
        if ($lib.agent_reachable) {
            Write-Host "Would register knowledge source: $libraryUrl"
            # Register-KbKnowledgeSource -LibraryUrl $libraryUrl -AgentReachable $true
        } else {
            Write-Host "Skipping (agent_reachable=false): $libraryUrl"
        }
    }
}

Write-Host "Dry-run complete. Uncomment Register-KbKnowledgeSource once it's implemented against a confirmed Copilot Studio provisioning API."

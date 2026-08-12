<#
    Registers Copilot Studio knowledge sources at library-URL
    granularity, generated exclusively from ia-config.yaml — the
    enforcement point for CLAUDE.md rule 3. Never registers a
    site-level URL. Never registers a library where agent_reachable is
    false (archive; and, per the FR-8b design decision, pending is
    never indexed either — see docs/requirements/
    fr-8b-pending-content-design-note.md, it uses a metadata-lookup
    Action instead of being a knowledge source at all).

    The actual selection logic (which library URLs qualify) lives in
    Get-KbKnowledgeSourcesToRegister, not inline here, specifically so
    it can be unit-tested independently of a live tenant or a working
    Register-KbKnowledgeSource — see provisioning/tests/
    KnowledgeSourceRegistration.Tests.ps1, which is the test that
    proves archive libraries never end up in this list rather than
    just assuming ia-config.yaml's agent_reachable flag is correct.

    Requires -Environment to resolve absolute library URLs — see
    provisioning/environments/README.md.

    Depends on Register-KbKnowledgeSource (provisioning/modules/
    KbProvisioning.psm1), currently a stub pending confirmation of the
    current Copilot Studio provisioning API surface.

    NOTE: this registers the knowledge SOURCE — which library the
    agent is allowed to retrieve from at all. It says nothing about
    which individual user can actually see which item inside that
    library once registered; that's SharePoint permission trimming,
    which lags a group membership change by up to 24-48 hours. See
    docs/information-architecture/sharepoint-ia-design.md's "Known
    limitation: Entra to SharePoint permission propagation lag"
    section.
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

$toRegister = Get-KbKnowledgeSourcesToRegister -Config $config -Overlay $overlay
$allLibraryKeys = @($config.lifecycle_libraries | ForEach-Object { $_.key })
$reachableKeys = @($config.lifecycle_libraries | Where-Object { $_.agent_reachable } | ForEach-Object { $_.key })
$skippedKeys = $allLibraryKeys | Where-Object { $reachableKeys -notcontains $_ }

foreach ($entry in $toRegister) {
    Write-Host "Would register knowledge source: $($entry.LibraryUrl)"
    # Register-KbKnowledgeSource -LibraryUrl $entry.LibraryUrl -AgentReachable $true
}
foreach ($s in (Get-KbExpectedSitePaths -Config $config)) {
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $s.Path -Overlay $overlay
    foreach ($key in $skippedKeys) {
        Write-Host "Skipping (agent_reachable=false): $siteUrl/$key"
    }
}

Write-Host "Dry-run complete. Uncomment Register-KbKnowledgeSource once it's implemented against a confirmed Copilot Studio provisioning API."

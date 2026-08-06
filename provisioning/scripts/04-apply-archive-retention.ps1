<#
    Implements the archive deletion policy decided in
    docs/adr/0002-archive-deletion-mechanism.md: a Purview retention
    label (Delete only, 90-day clock starting when the label is
    applied — not creation/modified date), published to every scope's
    site and set as the DEFAULT label on every scope's Archive library
    so items are auto-labeled on arrival with no user action. Chosen
    over a bare retention policy or a scheduled Power Automate flow
    specifically for audit survivability — see that ADR for the full
    comparison; this script does not re-litigate it.

    Two idempotent phases, both re-runnable:
      1. Tenant-level: ensure the label exists (New-KbRetentionLabel)
         and is published to our sites (New-KbRetentionLabelPolicy,
         which also reconciles the site list if a scope was added
         since the last run).
      2. Per-site: set the label as the default on each scope's
         Archive library (Set-KbLibraryDefaultRetentionLabel).

    Publishing does not propagate to sites synchronously — same
    characteristic as content type hub syndication (09/10-*.ps1). A
    fresh run on a fresh tenant is expected to report
    'NotYetPublished' for every library the first time; re-run later
    once propagation completes. That is not a failure and does not
    set a non-zero exit code by itself.

    THIS IS THE LEAST-VERIFIED PNP/PURVIEW SURFACE IN THIS REPO — see
    Connect-KbCompliance's docstring in KbProvisioning.psm1. Do not
    run this against a real tenant without first: (1) the mocked
    Pester tests, (2) a -DryRun pass, (3) manually confirming in the
    Purview compliance portal that the created label's settings match
    ADR 0002 (Delete, 90 days, clock starts on label application).

    Requires PnP.PowerShell, ExchangeOnlineManagement (for
    Connect-IPPSSession), and the same KB_APP_CLIENT_ID /
    KB_APP_CERT_THUMBPRINT env vars as the other PnP scripts, plus
    tenant.onmicrosoft_domain in the environment overlay.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [switch]$DryRun,
    [string]$OutputJson
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

foreach ($required in @('PnP.PowerShell', 'ExchangeOnlineManagement')) {
    if (-not (Get-Module -ListAvailable -Name $required)) {
        Write-Host "Required module '$required' is not installed. Run: Install-Module $required -Scope CurrentUser" -ForegroundColor Red
        exit 2
    }
}

$config = Get-KbConfig
$configFailures = Test-KbGovernanceRules -Config $config
if ($configFailures.Count -gt 0) {
    Write-Host "Refusing to proceed: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details." -ForegroundColor Red
    exit 2
}

$archive = $config.lifecycle_libraries | Where-Object { $_.key -eq 'archive' }
if (-not $archive -or $archive.agent_reachable -ne $false) {
    throw "Refusing to proceed: archive library config failed the agent_reachable=false invariant. Run 01-validate-config.ps1."
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$envCheck = Test-KbEnvironmentReferences -Config $config -Overlay $overlay
if ($envCheck.Errors.Count -gt 0) {
    Write-Host "Refusing to proceed: '$Environment' has $($envCheck.Errors.Count) unresolved site(s). Run 02/03 first." -ForegroundColor Red
    exit 2
}

$labelName = "KB-Archive-Delete-$($archive.retention.delete_after_days)"
$policyName = "KB-Archive-Retention-Policy"

$allSiteUrls = @(Get-KbExpectedSitePaths -Config $config | ForEach-Object { Get-KbAbsoluteSiteUrl -SitePath $_.Path -Overlay $overlay })

Write-Host "=== Applying archive retention: $Environment$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
Write-Host "Label: $labelName ($($archive.retention.delete_after_days) days, delete-only, clock starts on label application)"
Write-Host ""

# --- Phase 1: tenant-level label + publishing policy. ---
try {
    Connect-KbCompliance -Overlay $overlay | Out-Null
} catch {
    Write-Host "PERMISSION/CONNECTION PREFLIGHT FAILED (Security & Compliance PowerShell): $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

$labelResult = New-KbRetentionLabel -Name $labelName -RetentionDays $archive.retention.delete_after_days -DryRun:$DryRun
Write-Host "Label [$($labelResult.Action)]: $labelName" -ForegroundColor $(if ($labelResult.Action -in @('Failed', 'PermissionDenied')) { 'Red' } else { 'Gray' })
if ($labelResult.Action -in @('Failed', 'PermissionDenied')) {
    Write-Host "  $($labelResult.Detail)" -ForegroundColor Red
    exit $(if ($labelResult.Action -eq 'PermissionDenied') { 2 } else { 1 })
}

$policyResult = New-KbRetentionLabelPolicy -PolicyName $policyName -LabelName $labelName -SiteUrls $allSiteUrls -DryRun:$DryRun
Write-Host "Policy [$($policyResult.Action)]: $policyName$(if ($policyResult.SitesAdded.Count -gt 0) { " (+$($policyResult.SitesAdded.Count) site(s))" })" -ForegroundColor $(if ($policyResult.Action -in @('Failed', 'PermissionDenied')) { 'Red' } else { 'Gray' })
if ($policyResult.Action -in @('Failed', 'PermissionDenied')) {
    Write-Host "  $($policyResult.Detail)" -ForegroundColor Red
    exit $(if ($policyResult.Action -eq 'PermissionDenied') { 2 } else { 1 })
}

Write-Host ""

# --- Phase 2: per-site, set as default label on the Archive library. ---
# (No admin-center connection needed here -- every remaining operation
# is per-site, via Connect-KbPnPSite inside the loop below.)
$results = @()
$abortedOnPermissionError = $false

foreach ($s in (Get-KbExpectedSitePaths -Config $config)) {
    if ($abortedOnPermissionError) {
        $results += [PSCustomObject]@{ Scope = $s.Scope; Action = 'SkippedAfterAbort' }
        continue
    }

    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $s.Path -Overlay $overlay
    $internalName = Get-KbLibraryInternalName -Library $archive

    try {
        $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
    } catch {
        Write-Host "  Could not connect to $siteUrl : $($_.Exception.Message)" -ForegroundColor Red
        $results += [PSCustomObject]@{ Scope = $s.Scope; Action = 'ConnectionFailed'; Detail = $_.Exception.Message }
        continue
    }

    $outcome = Set-KbLibraryDefaultRetentionLabel -InternalName $internalName -LabelName $labelName -Connection $siteConnection -DryRun:$DryRun
    $results += [PSCustomObject]@{ Scope = $s.Scope; Action = $outcome.Action; Detail = $outcome.Detail }

    switch ($outcome.Action) {
        'Created'         { Write-Host "$($s.Scope)/$internalName : LABEL SET" -ForegroundColor Green }
        'AlreadyExists'   { Write-Host "$($s.Scope)/$internalName : OK (already set)" -ForegroundColor DarkGray }
        'WouldCreate'     { Write-Host "$($s.Scope)/$internalName : WOULD SET" -ForegroundColor Yellow }
        'NotYetPublished' { Write-Host "$($s.Scope)/$internalName : NOT YET PUBLISHED (retry later)" -ForegroundColor Yellow }
        'PermissionDenied' {
            Write-Host "$($s.Scope)/$internalName : PERMISSION DENIED — $($outcome.Detail)" -ForegroundColor Red
            $abortedOnPermissionError = $true
        }
        'Failed'          { Write-Host "$($s.Scope)/$internalName : FAILED — $($outcome.Detail)" -ForegroundColor Red }
    }
}

$summary = [PSCustomObject]@{
    Environment     = $Environment
    DryRun          = [bool]$DryRun
    LabelAction     = $labelResult.Action
    PolicyAction    = $policyResult.Action
    LibrariesExpected = $results.Count
    LibrariesSet    = @($results | Where-Object Action -eq 'Created').Count
    LibrariesAlreadySet = @($results | Where-Object Action -eq 'AlreadyExists').Count
    NotYetPublished = @($results | Where-Object Action -eq 'NotYetPublished').Count
    Failed          = @($results | Where-Object { $_.Action -in @('Failed', 'PermissionDenied', 'ConnectionFailed') }).Count
    Results         = $results
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, LabelAction, PolicyAction, LibrariesExpected, LibrariesSet, LibrariesAlreadySet, NotYetPublished, Failed | Format-List | Out-Host

if ($summary.NotYetPublished -gt 0) {
    Write-Host "$($summary.NotYetPublished) library/libraries waiting on label publishing to propagate — expected shortly after the label/policy are first created, not an error. Re-run later." -ForegroundColor Yellow
}

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

$exitCode = 0
if ($abortedOnPermissionError) {
    $exitCode = 2
} elseif ($summary.Failed -gt 0) {
    $exitCode = 1
}

Write-Output $summary
exit $exitCode

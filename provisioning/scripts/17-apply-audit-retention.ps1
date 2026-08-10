<#
    Implements the audit-record retention policy decided in
    docs/adr/0003-audit-record-retention.md: a Purview retention label
    — same mechanism as archive content (ADR 0002), reused via the same
    New-KbRetentionLabel/New-KbRetentionLabelPolicy functions — but a
    DIFFERENT label, with a DIFFERENT duration and, unlike archive
    content, a disposition reviewer. Applied to BOTH per-scope
    WorkflowSubmissions and WorkflowSubmissionHistory lists (one shared
    retention position — ia-config.yaml's workflow_lists.retention —
    not two independently-configured ones; see that config block's
    comment for why).

    Same two-phase idempotent shape as 04-apply-archive-retention.ps1:
      1. Tenant-level: ensure the label exists (with a reviewer email,
         since workflow_lists.retention.disposition_review is true)
         and is published to every scope's site.
      2. Per-site, per-list: set the label as the default on both
         WorkflowSubmissions and WorkflowSubmissionHistory.

    Publishing does not propagate to sites synchronously — same
    NotYetPublished handling as 04. Not a failure, not a non-zero exit
    on its own; re-run later.

    THIS IS THE LEAST-VERIFIED PNP/PURVIEW SURFACE IN THIS REPO, same
    family as 04/13 — see Connect-KbCompliance's and (now)
    New-KbRetentionLabel's docstrings. The -ReviewerEmail parameter
    this script relies on is a NEWLY-ADDED unverified surface on top of
    an already-unverified function family — confirm both the tag's
    duration/type AND that ReviewerEmail actually configures a
    disposition reviewer, by hand in the Purview portal, before
    trusting this against a real tenant.

    Requires PnP.PowerShell, ExchangeOnlineManagement, and
    tenant.disposition_reviewer_email in the environment overlay (see
    provisioning/environments/README.md) — refuses to proceed without
    it, since running with disposition_review: true configured in
    ia-config.yaml but no reviewer set would silently create a label
    nobody actually reviews.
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

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$envCheck = Test-KbEnvironmentReferences -Config $config -Overlay $overlay
if ($envCheck.Errors.Count -gt 0) {
    Write-Host "Refusing to proceed: '$Environment' has $($envCheck.Errors.Count) unresolved site(s). Run 02/03 first." -ForegroundColor Red
    exit 2
}

$retention = $config.workflow_lists.retention
if ($retention.disposition_review -and -not $overlay.tenant.disposition_reviewer_email) {
    Write-Host "Refusing to proceed: workflow_lists.retention.disposition_review is true, but this environment's overlay has no tenant.disposition_reviewer_email set. Set one (see provisioning/environments/README.md) before running -- otherwise the label would be created with no one to review it." -ForegroundColor Red
    exit 2
}

$listDefs = @(
    $config.workflow_lists.submissions.internal_name
    $config.workflow_lists.history.internal_name
)

$labelName = "KB-Audit-Delete-$($retention.delete_after_days)"
$policyName = "KB-Audit-Retention-Policy"

$allSiteUrls = @(Get-KbExpectedSitePaths -Config $config | ForEach-Object { Get-KbAbsoluteSiteUrl -SitePath $_.Path -Overlay $overlay })

Write-Host "=== Applying audit-record retention: $Environment$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
Write-Host "Label: $labelName ($($retention.delete_after_days) days, delete, clock starts on label application, disposition review: $($retention.disposition_review))"
Write-Host "Lists: $($listDefs -join ', ')"
Write-Host ""

# --- Phase 1: tenant-level label + publishing policy. ---
try {
    Connect-KbCompliance -Overlay $overlay | Out-Null
} catch {
    Write-Host "PERMISSION/CONNECTION PREFLIGHT FAILED (Security & Compliance PowerShell): $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

$labelParams = @{
    Name          = $labelName
    RetentionDays = $retention.delete_after_days
    DryRun        = $DryRun
}
if ($retention.disposition_review) { $labelParams['DispositionReviewerEmail'] = $overlay.tenant.disposition_reviewer_email }

$labelResult = New-KbRetentionLabel @labelParams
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

# --- Phase 2: per-site, per-list, set as default label. ---
$results = @()
$abortedOnPermissionError = $false

foreach ($s in (Get-KbExpectedSitePaths -Config $config)) {
    if ($abortedOnPermissionError) {
        foreach ($internalName in $listDefs) {
            $results += [PSCustomObject]@{ Scope = $s.Scope; List = $internalName; Action = 'SkippedAfterAbort' }
        }
        continue
    }

    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $s.Path -Overlay $overlay
    try {
        $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
    } catch {
        Write-Host "  Could not connect to $siteUrl : $($_.Exception.Message)" -ForegroundColor Red
        foreach ($internalName in $listDefs) {
            $results += [PSCustomObject]@{ Scope = $s.Scope; List = $internalName; Action = 'ConnectionFailed'; Detail = $_.Exception.Message }
        }
        continue
    }

    foreach ($internalName in $listDefs) {
        $outcome = Set-KbLibraryDefaultRetentionLabel -InternalName $internalName -LabelName $labelName -Connection $siteConnection -DryRun:$DryRun
        $results += [PSCustomObject]@{ Scope = $s.Scope; List = $internalName; Action = $outcome.Action; Detail = $outcome.Detail }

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
        if ($abortedOnPermissionError) { break }
    }
}

$summary = [PSCustomObject]@{
    Environment         = $Environment
    DryRun              = [bool]$DryRun
    LabelAction         = $labelResult.Action
    PolicyAction        = $policyResult.Action
    ListsExpected       = $results.Count
    ListsSet            = @($results | Where-Object Action -eq 'Created').Count
    ListsAlreadySet     = @($results | Where-Object Action -eq 'AlreadyExists').Count
    NotYetPublished     = @($results | Where-Object Action -eq 'NotYetPublished').Count
    Failed              = @($results | Where-Object { $_.Action -in @('Failed', 'PermissionDenied', 'ConnectionFailed') }).Count
    Results             = $results
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, LabelAction, PolicyAction, ListsExpected, ListsSet, ListsAlreadySet, NotYetPublished, Failed | Format-List | Out-Host

if ($summary.NotYetPublished -gt 0) {
    Write-Host "$($summary.NotYetPublished) list(s) waiting on label publishing to propagate — expected shortly after the label/policy are first created, not an error. Re-run later." -ForegroundColor Yellow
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

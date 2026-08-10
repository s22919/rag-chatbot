<#
    Reads back the EFFECTIVE retention label state on every scope's
    WorkflowSubmissions and WorkflowSubmissionHistory lists and asserts
    it matches ia-config.yaml's workflow_lists.retention block and
    ADR 0003's decision — the "prove the policy is applied" deliverable
    for audit-record retention, mirroring 13-verify-archive-
    retention.ps1's role for content retention exactly, but checking
    for the things ADR 0003 says should be DIFFERENT: a longer
    duration, and (since disposition_review: true) a configured
    reviewer, not unattended deletion.

    Read-only. Never writes anything. Uses Get-KbLibraryRetentionLabel
    Status, the SAME function 13 uses and 17 never calls — the read-
    and-assert path stays independent of the write path's assumptions,
    same anti-drift posture as every other write/verify pair in this
    repo (11/12, 04/13).

    FAILS LOUDLY (non-zero exit, itemized report) on ANY of:
      - No retention label set at all on either list.
      - A label set, but with the WRONG name.
      - The correct label name set, but RetentionAction != Delete,
        RetentionDuration != workflow_lists.retention.delete_after_days,
        or RetentionType != TaggedAgeInDays.
      - workflow_lists.retention.disposition_review is true (as
        configured) but the label's ReviewerEmail is blank — i.e. the
        label looks right by name and duration but would actually
        delete unattended, missing the one human checkpoint ADR 0003
        specifically added for these records. This is the check that
        makes this script more than a copy of 13 with different names.

    Requires PnP.PowerShell, ExchangeOnlineManagement, and the same
    connection prerequisites as 13/17.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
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
    Write-Host "Refusing to verify: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details." -ForegroundColor Red
    exit 2
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$envCheck = Test-KbEnvironmentReferences -Config $config -Overlay $overlay
if ($envCheck.Errors.Count -gt 0) {
    Write-Host "Refusing to verify: '$Environment' has $($envCheck.Errors.Count) unresolved site(s). Run 02/03 first." -ForegroundColor Red
    exit 2
}

$retention = $config.workflow_lists.retention
$listDefs = @(
    $config.workflow_lists.submissions.internal_name
    $config.workflow_lists.history.internal_name
)
$expectedLabelName = "KB-Audit-Delete-$($retention.delete_after_days)"
$expectedDays = $retention.delete_after_days

$findings = @()
$scopesChecked = 0

Write-Host "=== Verifying audit-record retention: $Environment ===" -ForegroundColor Cyan
Write-Host "Expecting label '$expectedLabelName': RetentionAction=Delete, RetentionDuration=$expectedDays, RetentionType=TaggedAgeInDays, ReviewerConfigured=$($retention.disposition_review)" -ForegroundColor Cyan
Write-Host ""

foreach ($s in (Get-KbExpectedSitePaths -Config $config)) {
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $s.Path -Overlay $overlay

    try {
        $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
    } catch {
        $findings += "[$($s.Scope)] Could not connect to $siteUrl : $($_.Exception.Message)"
        Write-Host "$($s.Scope) : CONNECTION FAILED" -ForegroundColor Red
        continue
    }
    $scopesChecked++

    foreach ($internalName in $listDefs) {
        $status = Get-KbLibraryRetentionLabelStatus -InternalName $internalName -Connection $siteConnection

        if ($status.Error) {
            $findings += "[$($s.Scope)/$internalName] Could not read retention label status: $($status.Error)"
            Write-Host "$($s.Scope)/$internalName : READ FAILED" -ForegroundColor Red
            continue
        }
        if (-not $status.LabelName) {
            $findings += "[$($s.Scope)/$internalName] NO LABEL SET — this list has no retention label at all. Run 17-apply-audit-retention.ps1."
            Write-Host "$($s.Scope)/$internalName : NO LABEL" -ForegroundColor Red
            continue
        }
        if ($status.LabelName -ne $expectedLabelName) {
            $findings += "[$($s.Scope)/$internalName] WRONG LABEL: has '$($status.LabelName)', expected '$expectedLabelName'."
            Write-Host "$($s.Scope)/$internalName : WRONG LABEL ($($status.LabelName))" -ForegroundColor Red
            continue
        }

        $mismatches = @()
        if ($status.RetentionAction -ne 'Delete') { $mismatches += "RetentionAction is '$($status.RetentionAction)', expected 'Delete'" }
        if ($status.RetentionDuration -ne $expectedDays) { $mismatches += "RetentionDuration is '$($status.RetentionDuration)', expected $expectedDays" }
        if ($status.RetentionType -ne 'TaggedAgeInDays') { $mismatches += "RetentionType is '$($status.RetentionType)', expected 'TaggedAgeInDays' (clock should start when the label is applied, not on creation/modified date)" }
        if ($retention.disposition_review -and [string]::IsNullOrWhiteSpace($status.ReviewerEmail)) {
            $mismatches += "disposition_review is true in ia-config.yaml, but this label has no ReviewerEmail configured — it would delete UNATTENDED, missing ADR 0003's one human checkpoint"
        }
        if (-not $retention.disposition_review -and -not [string]::IsNullOrWhiteSpace($status.ReviewerEmail)) {
            $mismatches += "disposition_review is false in ia-config.yaml, but this label has ReviewerEmail '$($status.ReviewerEmail)' configured — deletion is gated on a review nothing declared should be happening"
        }

        if ($mismatches.Count -gt 0) {
            foreach ($m in $mismatches) { $findings += "[$($s.Scope)/$internalName] LABEL MISCONFIGURED: $m" }
            Write-Host "$($s.Scope)/$internalName : LABEL PRESENT BUT MISCONFIGURED" -ForegroundColor Red
        } else {
            Write-Host "$($s.Scope)/$internalName : OK" -ForegroundColor DarkGray
        }
    }
}

$summary = [PSCustomObject]@{
    Environment       = $Environment
    ExpectedLabel     = $expectedLabelName
    ExpectedDays      = $expectedDays
    ExpectedReview    = [bool]$retention.disposition_review
    ScopesChecked     = $scopesChecked
    FindingsCount     = $findings.Count
    Findings          = $findings
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
if ($findings.Count -eq 0) {
    Write-Host "PASSED: every workflow list in '$Environment' ($scopesChecked scope(s) checked) has '$expectedLabelName' correctly applied — Delete, $expectedDays days, clock starts on application, reviewer configured: $($retention.disposition_review)." -ForegroundColor Green
} else {
    Write-Host "FAILED: $($findings.Count) finding(s) across $scopesChecked scope(s) checked:" -ForegroundColor Red
    $findings | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
}

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

Write-Output $summary
exit $(if ($findings.Count -gt 0) { 1 } else { 0 })

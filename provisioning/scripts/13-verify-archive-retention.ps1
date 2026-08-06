<#
    Reads back the EFFECTIVE retention label state on every scope's
    Archive library and asserts it matches ia-config.yaml's
    lifecycle_libraries.archive.retention block and ADR 0002's
    decision — the explicit "prove the policy is applied" deliverable,
    separate from 04-apply-archive-retention.ps1 which only proves
    the script *thinks* it succeeded.

    Read-only. Never writes anything. Uses
    Get-KbLibraryRetentionLabelStatus, which is intentionally never
    called by 04 — the read-and-assert path doesn't share code with
    the write path's assumptions about what it just did, so a bug in
    04 that silently no-ops can't also silently pass verification.

    FAILS LOUDLY (non-zero exit, itemized report) on ANY of:
      - No retention label set at all on an Archive library.
      - A label set, but with the WRONG name (doesn't match what
        ia-config.yaml implies) -- e.g. someone applied an unrelated
        label by hand.
      - The correct label name set, but its underlying tag definition
        doesn't actually have RetentionAction = Delete, or
        RetentionDuration != the configured delete_after_days, or
        RetentionType != TaggedAgeInDays (clock-starts-on-application)
        -- i.e. the label LOOKS right by name but was reconfigured
        underneath, which a name-only check would miss entirely. This
        is the check that actually earns the word "verify" here.

    Requires PnP.PowerShell, ExchangeOnlineManagement, and the same
    connection prerequisites as 04. See Connect-KbCompliance's
    docstring — this script inherits the same unverified-cmdlet-surface
    caveat.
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

$archive = $config.lifecycle_libraries | Where-Object { $_.key -eq 'archive' }
$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$envCheck = Test-KbEnvironmentReferences -Config $config -Overlay $overlay
if ($envCheck.Errors.Count -gt 0) {
    Write-Host "Refusing to verify: '$Environment' has $($envCheck.Errors.Count) unresolved site(s). Run 02/03 first." -ForegroundColor Red
    exit 2
}

$expectedLabelName = "KB-Archive-Delete-$($archive.retention.delete_after_days)"
$expectedDays = $archive.retention.delete_after_days

$findings = @()
$scopesChecked = 0

Write-Host "=== Verifying archive retention: $Environment ===" -ForegroundColor Cyan
Write-Host "Expecting label '$expectedLabelName': RetentionAction=Delete, RetentionDuration=$expectedDays, RetentionType=TaggedAgeInDays" -ForegroundColor Cyan
Write-Host ""

foreach ($s in (Get-KbExpectedSitePaths -Config $config)) {
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $s.Path -Overlay $overlay
    $internalName = Get-KbLibraryInternalName -Library $archive

    try {
        $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
    } catch {
        $findings += "[$($s.Scope)] Could not connect to $siteUrl : $($_.Exception.Message)"
        Write-Host "$($s.Scope) : CONNECTION FAILED" -ForegroundColor Red
        continue
    }
    $scopesChecked++

    $status = Get-KbLibraryRetentionLabelStatus -InternalName $internalName -Connection $siteConnection

    if ($status.Error) {
        $findings += "[$($s.Scope)/$internalName] Could not read retention label status: $($status.Error)"
        Write-Host "$($s.Scope)/$internalName : READ FAILED" -ForegroundColor Red
        continue
    }
    if (-not $status.LabelName) {
        $findings += "[$($s.Scope)/$internalName] NO LABEL SET — this Archive library has no retention label at all. Run 04-apply-archive-retention.ps1."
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

    if ($mismatches.Count -gt 0) {
        foreach ($m in $mismatches) { $findings += "[$($s.Scope)/$internalName] LABEL MISCONFIGURED: $m" }
        Write-Host "$($s.Scope)/$internalName : LABEL PRESENT BUT MISCONFIGURED" -ForegroundColor Red
    } else {
        Write-Host "$($s.Scope)/$internalName : OK" -ForegroundColor DarkGray
    }
}

$summary = [PSCustomObject]@{
    Environment   = $Environment
    ExpectedLabel = $expectedLabelName
    ExpectedDays  = $expectedDays
    ScopesChecked = $scopesChecked
    FindingsCount = $findings.Count
    Findings      = $findings
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
if ($findings.Count -eq 0) {
    Write-Host "PASSED: every Archive library in '$Environment' ($scopesChecked checked) has '$expectedLabelName' correctly applied — Delete, $expectedDays days, clock starts on application." -ForegroundColor Green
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

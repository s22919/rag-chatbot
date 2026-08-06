<#
    Attaches each lifecycle_libraries entry's content type (already
    provisioned at the hub by 09-provision-content-types.ps1) to the
    corresponding library on every scope's site. This is the second
    half of "content type and column provisioning" — 09 creates the
    columns/content types once at the hub; this script makes them
    actually present on the ~84 libraries 03-provision-sites-and-
    libraries.ps1 created.

    Idempotent, re-runnable: a library that already has the content
    type attached is reported AlreadyExists and skipped. A library
    whose content type hasn't synced down from the hub yet is reported
    NotYetSynced — NOT a failure, an expected transient state (see
    KbProvisioning.psm1's Test-KbContentTypeAvailable). Content type
    hub syndication runs on a timer, not synchronously, so running
    this script immediately after 09 is expected to report
    NotYetSynced everywhere the first time; re-run later once
    syndication has propagated. Don't treat NotYetSynced as something
    to work around by retrying in a tight loop within this script — it
    resolves on the hub's own schedule, not this script's.

    -DryRun computes the diff without writing — still needs a live
    read-only connection per site to know current state and check
    syndication status.

    Requires PnP.PowerShell. Connects per-site (Connect-KbPnPSite),
    same as 03 — library-scoped operations need a connection to that
    specific site, not the admin center or the hub.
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

if (-not (Get-Module -ListAvailable -Name PnP.PowerShell)) {
    Write-Host "Required module 'PnP.PowerShell' is not installed. Run: Install-Module PnP.PowerShell -Scope CurrentUser" -ForegroundColor Red
    exit 2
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
    Write-Host "Refusing to proceed: '$Environment' has $($envCheck.Errors.Count) unresolved group(s)/site(s). Run 02/03 first, then 06-validate-environment.ps1 to confirm." -ForegroundColor Red
    exit 2
}

$contentTypeNamesByKey = @{}
foreach ($ct in $config.content_types) { $contentTypeNamesByKey[$ct.key] = $ct.display_name }

$results = @()
$abortedOnPermissionError = $false

Write-Host "=== Associating content types to libraries: $Environment$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
Write-Host ""

foreach ($scope in $config.scopes) {
    if ($abortedOnPermissionError) {
        $results += [PSCustomObject]@{ Scope = (Get-KbScopePath -Scope $scope); Action = 'SkippedAfterAbort'; Detail = $null }
        continue
    }

    $scopePath = Get-KbScopePath -Scope $scope
    $sitePath = Get-KbSitePath -Scope $scope -NamingTemplates $config.naming
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $sitePath -Overlay $overlay

    try {
        $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
    } catch {
        Write-Host "  Could not connect to $siteUrl : $($_.Exception.Message)" -ForegroundColor Red
        $results += [PSCustomObject]@{ Scope = $scopePath; Action = 'ConnectionFailed'; Detail = $_.Exception.Message; Libraries = @() }
        continue
    }

    $libraryResults = @()
    foreach ($lib in $config.lifecycle_libraries) {
        $internalName = Get-KbLibraryInternalName -Library $lib
        $contentTypeName = $contentTypeNamesByKey[$lib.content_type]

        $outcome = Add-KbContentTypeToLibrary -InternalName $internalName -ContentTypeName $contentTypeName -Connection $siteConnection -DryRun:$DryRun
        $libraryResults += [PSCustomObject]@{ Library = $internalName; ContentType = $contentTypeName; Action = $outcome.Action; Detail = $outcome.Detail }

        switch ($outcome.Action) {
            'Created'       { Write-Host "  $scopePath/$internalName -> $contentTypeName : CREATED" -ForegroundColor Green }
            'AlreadyExists' { Write-Host "  $scopePath/$internalName -> $contentTypeName : OK (already attached)" -ForegroundColor DarkGray }
            'WouldCreate'   { Write-Host "  $scopePath/$internalName -> $contentTypeName : WOULD ATTACH" -ForegroundColor Yellow }
            'NotYetSynced'  { Write-Host "  $scopePath/$internalName -> $contentTypeName : NOT YET SYNCED (retry later)" -ForegroundColor Yellow }
            'PermissionDenied' {
                Write-Host "  $scopePath/$internalName -> $contentTypeName : PERMISSION DENIED — $($outcome.Detail)" -ForegroundColor Red
                $abortedOnPermissionError = $true
            }
            'Failed'        { Write-Host "  $scopePath/$internalName -> $contentTypeName : FAILED — $($outcome.Detail)" -ForegroundColor Red }
        }
        if ($abortedOnPermissionError) { break }
    }

    $results += [PSCustomObject]@{ Scope = $scopePath; Action = 'Processed'; Detail = $null; Libraries = $libraryResults }
}

$allLibraryResults = @($results | ForEach-Object { $_.Libraries })
$summary = [PSCustomObject]@{
    Environment       = $Environment
    DryRun            = [bool]$DryRun
    LibrariesExpected = $config.scopes.Count * $config.lifecycle_libraries.Count
    Attached          = @($allLibraryResults | Where-Object Action -eq 'Created').Count
    AlreadyAttached   = @($allLibraryResults | Where-Object Action -eq 'AlreadyExists').Count
    NotYetSynced      = @($allLibraryResults | Where-Object Action -eq 'NotYetSynced').Count
    Failed            = @($allLibraryResults | Where-Object { $_.Action -in @('Failed', 'PermissionDenied') }).Count
    Results           = $results
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, LibrariesExpected, Attached, AlreadyAttached, NotYetSynced, Failed | Format-List | Out-Host

if ($summary.NotYetSynced -gt 0) {
    Write-Host "$($summary.NotYetSynced) library/library-pair(s) waiting on hub syndication — this is expected shortly after 09 runs, not an error. Re-run later." -ForegroundColor Yellow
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

<#
    Idempotent, re-runnable script that creates the SharePoint
    topology ia-config.yaml implies: one site per audience scope, and
    within each site, one document library per lifecycle_libraries
    entry (4 per scope — approved_static, approved_dynamic,
    pending_approval, archive). Nothing else. Per docs/
    information-architecture/sharepoint-ia-design.md and
    naming-conventions.md.

    "Do not create anything not described in the config file" is
    enforced by construction, not by a checklist:
      - Sites are created as **Communication Sites**, not Team Sites —
        a Team Site provisions a Microsoft 365 Group (mailbox, Teams
        team, calendar) as an automatic side effect, which is exactly
        an undescribed object this script must not create. See
        New-KbSharePointSite's docstring.
      - Libraries are created as plain document libraries, looping
        over exactly config.lifecycle_libraries — no extra library, no
        content-type association (see below), no permission
        assignment.
      - Nothing beyond sites and libraries is touched: no retention
        (that's 04-apply-archive-retention.ps1), no Copilot Studio
        knowledge-source registration (05), no group/permission wiring
        (02, 07, and a not-yet-written permission-assignment script).

    Content types are deliberately NOT associated to the created
    libraries in this script, even though lifecycle_libraries entries
    reference a content_type key. Content types in this design are
    defined once and hub-syndicated (CLAUDE.md rule 6); no content
    type hub provisioning exists yet anywhere in this repo, and
    wiring content types in here before that hub exists would mean
    either failing every call or silently creating a local,
    non-syndicated content type as a workaround -- precisely the
    drift rule 6 exists to prevent. See New-KbSharePointLibrary's
    docstring.

    Open item -- site ownership vs. this project's group-only access
    model: SharePoint's tenant-level site creation API requires a
    single user UPN as the initial site collection administrator
    (-SiteOwnerUpn below). That's in real tension with CLAUDE.md rule
    5 ("no SharePoint permission is ever granted to an individual
    user"). This script does not resolve that tension -- -SiteOwnerUpn
    is bootstrap plumbing only, needed because the creation API
    demands it, not a statement about who should administer the site
    long-term. Transitioning real administration to each scope's
    `administrator` Entra group (07-assign-scope-admins.ps1) is a
    follow-up not yet built. Flagging this explicitly rather than
    letting -SiteOwnerUpn quietly read as "this person owns the site."

    -DryRun computes the full diff (AlreadyExists / WouldCreate per
    site and per library) without writing anything -- it still needs a
    live read-only PnP connection to know current state.

    Requires PnP.PowerShell, and KB_APP_CLIENT_ID +
    KB_APP_CERT_THUMBPRINT for cert-based app-only auth (see
    Connect-KbPnPAdmin / Connect-KbPnPSite in KbProvisioning.psm1 and
    provisioning/config/.env.example). Fails loudly (exit 2) if the
    admin connection can't be established before any write; aborts the
    run on the first mid-run permission error rather than partially
    applying, same posture as 02/07.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [Parameter(Mandatory)][string]$SiteOwnerUpn,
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
    Write-Host "Refusing to provision: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details." -ForegroundColor Red
    exit 2
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment

try {
    $adminConnection = Connect-KbPnPAdmin -Overlay $overlay
} catch {
    Write-Host "PERMISSION/CONNECTION PREFLIGHT FAILED: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

$results = @()
$overlayChanged = $false
$abortedOnPermissionError = $false

Write-Host "=== Provisioning SharePoint topology: $Environment$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
Write-Host "$($config.scopes.Count) sites expected, $($config.scopes.Count * $config.lifecycle_libraries.Count) libraries (4 per site)."
Write-Host ""

foreach ($scope in $config.scopes) {
    if ($abortedOnPermissionError) {
        $results += [PSCustomObject]@{ Scope = (Get-KbScopePath -Scope $scope); Action = 'SkippedAfterAbort'; Detail = $null }
        continue
    }

    $scopePath = Get-KbScopePath -Scope $scope
    $sitePath = Get-KbSitePath -Scope $scope -NamingTemplates $config.naming
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $sitePath -Overlay $overlay
    $siteTitle = "Knowledge Base - $($scope.display_name)"

    $siteOutcome = New-KbSharePointSite -Url $siteUrl -Title $siteTitle -OwnerUpn $SiteOwnerUpn -Connection $adminConnection -DryRun:$DryRun

    switch ($siteOutcome.Action) {
        'Created' {
            $overlay.resolved_sites[$sitePath] = $siteOutcome.SiteId
            $overlayChanged = $true
            Write-Host "SITE CREATED       $siteUrl -> $($siteOutcome.SiteId)" -ForegroundColor Green
        }
        'AlreadyExists' {
            if ($overlay.resolved_sites[$sitePath] -ne $siteOutcome.SiteId) {
                $overlay.resolved_sites[$sitePath] = $siteOutcome.SiteId
                $overlayChanged = $true
            }
            Write-Host "SITE OK            $siteUrl already exists -> $($siteOutcome.SiteId)" -ForegroundColor DarkGray
        }
        'WouldCreate' {
            Write-Host "SITE WOULD CREATE  $siteUrl" -ForegroundColor Yellow
        }
        'PermissionDenied' {
            Write-Host "SITE PERMISSION DENIED  $siteUrl : $($siteOutcome.Detail)" -ForegroundColor Red
            Write-Host "Aborting remaining scopes -- this looks systemic, not specific to one site." -ForegroundColor Red
            $abortedOnPermissionError = $true
        }
        'Failed' {
            Write-Host "SITE FAILED        $siteUrl : $($siteOutcome.Detail)" -ForegroundColor Red
        }
    }

    $libraryResults = @()
    if ($siteOutcome.Action -in @('Created', 'AlreadyExists') -and -not $abortedOnPermissionError) {
        # Library operations need a connection scoped to THIS site, not the admin center.
        try {
            $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
        } catch {
            Write-Host "  Could not connect to $siteUrl for library provisioning: $($_.Exception.Message)" -ForegroundColor Red
            $siteConnection = $null
        }

        if ($siteConnection) {
            foreach ($lib in $config.lifecycle_libraries) {
                $internalName = Get-KbLibraryInternalName -Library $lib
                $libOutcome = New-KbSharePointLibrary -InternalName $internalName -DisplayName $lib.display_name -Connection $siteConnection -DryRun:$DryRun
                $libraryResults += [PSCustomObject]@{
                    Library = $internalName; Action = $libOutcome.Action; ListId = $libOutcome.ListId; Detail = $libOutcome.Detail
                }

                switch ($libOutcome.Action) {
                    'Created'      { Write-Host "  LIBRARY CREATED       $internalName -> $($libOutcome.ListId)" -ForegroundColor Green }
                    'AlreadyExists' { Write-Host "  LIBRARY OK            $internalName already exists -> $($libOutcome.ListId)" -ForegroundColor DarkGray }
                    'WouldCreate'  { Write-Host "  LIBRARY WOULD CREATE  $internalName" -ForegroundColor Yellow }
                    'PermissionDenied' {
                        Write-Host "  LIBRARY PERMISSION DENIED  $internalName : $($libOutcome.Detail)" -ForegroundColor Red
                        $abortedOnPermissionError = $true
                    }
                    'Failed'       { Write-Host "  LIBRARY FAILED        $internalName : $($libOutcome.Detail)" -ForegroundColor Red }
                }
            }
        }
    }

    $results += [PSCustomObject]@{
        Scope     = $scopePath
        SiteUrl   = $siteUrl
        SiteAction = $siteOutcome.Action
        SiteId    = $siteOutcome.SiteId
        Libraries = $libraryResults
    }
}

if ($overlayChanged -and -not $DryRun) {
    Save-KbEnvironmentOverlay -Environment $Environment -Overlay $overlay
    Write-Host ""
    Write-Host "Recorded site IDs into provisioning/environments/$Environment.yaml" -ForegroundColor Cyan
}

$allLibraryResults = @($results | ForEach-Object { $_.Libraries })
$summary = [PSCustomObject]@{
    Environment          = $Environment
    DryRun               = [bool]$DryRun
    SitesExpected        = $config.scopes.Count
    SitesCreated         = @($results | Where-Object SiteAction -eq 'Created').Count
    SitesAlreadyExisted  = @($results | Where-Object SiteAction -eq 'AlreadyExists').Count
    SitesFailed          = @($results | Where-Object { $_.SiteAction -in @('Failed', 'PermissionDenied') }).Count
    LibrariesExpected    = $config.scopes.Count * $config.lifecycle_libraries.Count
    LibrariesCreated     = @($allLibraryResults | Where-Object Action -eq 'Created').Count
    LibrariesAlreadyExisted = @($allLibraryResults | Where-Object Action -eq 'AlreadyExists').Count
    LibrariesFailed      = @($allLibraryResults | Where-Object { $_.Action -in @('Failed', 'PermissionDenied') }).Count
    Results              = $results
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, SitesExpected, SitesCreated, SitesAlreadyExisted, SitesFailed, LibrariesExpected, LibrariesCreated, LibrariesAlreadyExisted, LibrariesFailed |
    Format-List | Out-Host

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

$exitCode = 0
if ($abortedOnPermissionError) {
    $exitCode = 2
} elseif ($summary.SitesFailed -gt 0 -or $summary.LibrariesFailed -gt 0) {
    $exitCode = 1
}

Write-Output $summary
exit $exitCode

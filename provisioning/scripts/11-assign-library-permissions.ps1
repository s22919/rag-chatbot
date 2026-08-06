<#
    Provisions unique permissions per site and per library, from the
    Entra groups 02-provision-entra-groups.ps1 already created. Never
    relies on default inheritance:
      - Every library explicitly BREAKS role inheritance from its site
        before anything is granted (Set-KbUniqueListPermissions) — this
        is not optional or best-effort, it's required by the model
        itself: administrator needs Full Control on all 4 libraries,
        but consumer only needs Read on 2 of them (approved_static,
        approved_dynamic — never pending_approval or archive). If
        libraries just inherited from the site, there would be no way
        to give consumer access to some libraries and not others in
        the same site. Breaking inheritance isn't a hardening
        afterthought here, it's the only way this permission model can
        exist at all.
      - The site (root web) gets its own explicit grants too — only
        the role(s) whose applies_to_libraries covers every lifecycle
        library (administrator, currently) get site-level access, so
        they can navigate/manage the site itself. A role that only
        covers some libraries (consumer) gets nothing at the site
        level; SharePoint grants it "Limited Access" automatically once
        it has unique permissions on a specific library, which this
        script doesn't need to (and doesn't) manage directly.

    Fully declarative (Sync-KbListPermissions / Sync-KbWebPermissions):
    a second run doesn't just add what's missing, it revokes anything
    present that doesn't match ia-config.yaml — including fixing a
    permission level that's drifted (e.g. someone manually upgraded
    consumer to Edit). This is the provisioning half of the anti-drift
    posture; 12-verify-library-permissions.ps1 is the detection half —
    run that after this, and periodically afterward, since provisioning
    correctly once doesn't mean it stays correct.

    Individual users found during a role-assignment read-back are
    reported (a direct CLAUDE.md rule 5 violation — no SharePoint
    permission should ever be granted to a person directly) but NOT
    auto-revoked by this script. Removing a human's access
    automatically, with no review step, is a different risk than
    reconciling group grants — a false positive there (wrong human
    flagged) locks someone out silently; a false positive on group
    permissions just re-grants something that was already correct.
    Treat any UnexpectedIndividuals finding as something a person
    reviews, not something this script silently fixes.

    THE LEAST-VERIFIED PNP SURFACE IN THIS REPO IS HERE: granting an
    Entra ID security group direct SharePoint permissions (as opposed
    to going through a SharePoint group) depends on the claims-encoded
    login name format (Get-KbClaimsLoginName's docstring — the single
    most uncertain line in this codebase) and CSOM property traversal
    for reading back role assignments (Get-KbCurrentListRoleAssignments).
    Do not run this against a real tenant without first: (1) running
    the mocked Pester tests, (2) a -DryRun pass, (3) manually verifying
    against ONE test library that the granted principal and permission
    level actually look right in the SharePoint UI.

    Requires PnP.PowerShell and Group.ReadWrite.All-equivalent SharePoint
    permission (Full Control on the site, or an app registration with
    Sites.FullControl.All). Fails loudly before any write if the
    connection can't be established; aborts the run on the first
    mid-run permission error rather than partially applying, same
    posture as every other script in this repo.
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

$results = @()
$abortedOnPermissionError = $false
$totalUnexpectedIndividuals = @()

Write-Host "=== Assigning library permissions: $Environment$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
Write-Host ""

foreach ($scope in $config.scopes) {
    if ($abortedOnPermissionError) {
        $results += [PSCustomObject]@{ Scope = (Get-KbScopePath -Scope $scope); Action = 'SkippedAfterAbort' }
        continue
    }

    $scopePath = Get-KbScopePath -Scope $scope
    $sitePath = Get-KbSitePath -Scope $scope -NamingTemplates $config.naming
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $sitePath -Overlay $overlay

    try {
        $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
    } catch {
        Write-Host "  Could not connect to $siteUrl : $($_.Exception.Message)" -ForegroundColor Red
        $results += [PSCustomObject]@{ Scope = $scopePath; Action = 'ConnectionFailed'; Detail = $_.Exception.Message }
        continue
    }

    # --- Site (web) level. ---
    $siteExpectedRoles = Get-KbExpectedSitePermissions -Config $config
    $siteExpected = Resolve-KbExpectedPermissions -RolePermissions $siteExpectedRoles -ScopePath $scopePath -Overlay $overlay -Connection $siteConnection -EnsurePrincipal
    $siteSync = Sync-KbWebPermissions -Expected $siteExpected -Connection $siteConnection -DryRun:$DryRun

    if ($siteSync.Diff.UnexpectedIndividuals.Count -gt 0) {
        $totalUnexpectedIndividuals += $siteSync.Diff.UnexpectedIndividuals | ForEach-Object { [PSCustomObject]@{ Scope = $scopePath; Target = 'site'; LoginName = $_.LoginName; Title = $_.Title } }
    }
    Write-Host "$scopePath [site]   grant:$($siteSync.Diff.ToGrant.Count) revoke:$($siteSync.Diff.ToRevoke.Count) individuals-found:$($siteSync.Diff.UnexpectedIndividuals.Count)" -ForegroundColor $(if ($siteSync.Errors.Count -gt 0) { 'Red' } else { 'Gray' })
    $siteSync.Errors | ForEach-Object { Write-Host "    - $_" -ForegroundColor Red }
    if ($siteSync.Errors | Where-Object { $_ -match 'Authorization_RequestDenied|Insufficient privileges|\(403\)|Forbidden' }) {
        $abortedOnPermissionError = $true
    }

    # --- Library level. ---
    $libraryResults = @()
    if (-not $abortedOnPermissionError) {
        foreach ($lib in $config.lifecycle_libraries) {
            $internalName = Get-KbLibraryInternalName -Library $lib
            $libExpectedRoles = Get-KbExpectedLibraryPermissions -Config $config -Library $lib
            $libExpected = Resolve-KbExpectedPermissions -RolePermissions $libExpectedRoles -ScopePath $scopePath -Overlay $overlay -Connection $siteConnection -EnsurePrincipal
            $libSync = Sync-KbListPermissions -InternalName $internalName -Expected $libExpected -Connection $siteConnection -DryRun:$DryRun

            if ($libSync.Diff -and $libSync.Diff.UnexpectedIndividuals.Count -gt 0) {
                $totalUnexpectedIndividuals += $libSync.Diff.UnexpectedIndividuals | ForEach-Object { [PSCustomObject]@{ Scope = $scopePath; Target = $internalName; LoginName = $_.LoginName; Title = $_.Title } }
            }

            $grantCount = if ($libSync.Diff) { $libSync.Diff.ToGrant.Count } else { 0 }
            $revokeCount = if ($libSync.Diff) { $libSync.Diff.ToRevoke.Count } else { 0 }
            $individualCount = if ($libSync.Diff) { $libSync.Diff.UnexpectedIndividuals.Count } else { 0 }
            Write-Host "  $internalName [$($libSync.BreakResult.Action)]   grant:$grantCount revoke:$revokeCount individuals-found:$individualCount" -ForegroundColor $(if ($libSync.Errors.Count -gt 0) { 'Red' } else { 'DarkGray' })
            $libSync.Errors | ForEach-Object { Write-Host "      - $_" -ForegroundColor Red }

            if ($libSync.Errors | Where-Object { $_ -match 'Authorization_RequestDenied|Insufficient privileges|\(403\)|Forbidden' }) {
                $abortedOnPermissionError = $true
            }

            $libraryResults += [PSCustomObject]@{
                Library = $internalName; BreakAction = $libSync.BreakResult.Action
                Granted = $grantCount; Revoked = $revokeCount; UnexpectedIndividuals = $individualCount
                Errors = $libSync.Errors
            }
            if ($abortedOnPermissionError) { break }
        }
    }

    $results += [PSCustomObject]@{
        Scope = $scopePath; Action = 'Processed'
        SiteGranted = $siteSync.Diff.ToGrant.Count; SiteRevoked = $siteSync.Diff.ToRevoke.Count
        SiteErrors = $siteSync.Errors
        Libraries = $libraryResults
    }
}

$allLibraryResults = @($results | ForEach-Object { $_.Libraries })
$summary = [PSCustomObject]@{
    Environment            = $Environment
    DryRun                 = [bool]$DryRun
    ScopesProcessed        = @($results | Where-Object Action -eq 'Processed').Count
    LibrariesWithErrors    = @($allLibraryResults | Where-Object { $_.Errors.Count -gt 0 }).Count
    TotalGranted           = (@($results | ForEach-Object { $_.SiteGranted }) | Measure-Object -Sum).Sum + (@($allLibraryResults | ForEach-Object { $_.Granted }) | Measure-Object -Sum).Sum
    TotalRevoked           = (@($results | ForEach-Object { $_.SiteRevoked }) | Measure-Object -Sum).Sum + (@($allLibraryResults | ForEach-Object { $_.Revoked }) | Measure-Object -Sum).Sum
    UnexpectedIndividuals  = $totalUnexpectedIndividuals
    Results                = $results
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, ScopesProcessed, LibrariesWithErrors, TotalGranted, TotalRevoked | Format-List | Out-Host

if ($totalUnexpectedIndividuals.Count -gt 0) {
    Write-Host "$($totalUnexpectedIndividuals.Count) individual-user permission grant(s) found — CLAUDE.md rule 5 violation, review before deciding whether to remove manually:" -ForegroundColor Red
    $totalUnexpectedIndividuals | ForEach-Object { Write-Host "  - $($_.Scope)/$($_.Target): $($_.Title) ($($_.LoginName))" -ForegroundColor Red }
}

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

$exitCode = 0
if ($abortedOnPermissionError) {
    $exitCode = 2
} elseif ($summary.LibrariesWithErrors -gt 0 -or $totalUnexpectedIndividuals.Count -gt 0) {
    $exitCode = 1
}

Write-Output $summary
exit $exitCode

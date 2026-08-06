<#
    Reads back the EFFECTIVE, live permissions on every site and
    library and asserts they match what ia-config.yaml declares —
    this is the detection half of the anti-drift posture (see
    11-assign-library-permissions.ps1 for the provisioning half).
    Silent permission drift — someone resets a library to inherit,
    manually adds a person directly, upgrades a role's permission
    level by hand — is this design's primary oversharing risk
    precisely because nothing else in this repo would notice it
    happened. This script is the thing that notices. Run it after
    11, and periodically afterward (e.g. in CI on a schedule) — a
    clean run today says nothing about tomorrow.

    Read-only. Never writes anything to SharePoint. Uses the SAME
    Get-KbExpectedLibraryPermissions / Get-KbExpectedSitePermissions /
    Resolve-KbExpectedPermissions functions 11 uses to decide what to
    grant, so this script's notion of "correct" cannot drift from
    11's — a shared source of truth for both sides of the anti-drift
    story, not two independently-maintained lists that could
    quietly diverge from each other.

    FAILS LOUDLY (non-zero exit, full itemized report) on ANY of:
      - A library that is NOT uniquely permissioned
        (HasUniqueRoleAssignments = $false) — i.e. still inheriting,
        or was reset to inherit after 11 broke it. This is checked
        explicitly and separately from the grant/revoke diff, because
        "still inheriting" can coexist with permissions that
        *currently* look fine (inherited-from-site permissions can
        accidentally match what's expected) while remaining
        structurally wrong and one site-level change away from
        leaking pending_approval/archive to consumer.
      - Any expected (role, permission level) pair missing.
      - Any extra/unexpected principal, or a principal with the wrong
        permission level.
      - Any INDIVIDUAL USER holding direct permissions anywhere — a
        CLAUDE.md rule 5 violation regardless of what config says,
        surfaced as its own finding category, not folded into the
        generic "unexpected principal" bucket, since it's a different
        severity of problem (a person, not a governance role,
        holding an unaccountable direct grant).

    Requires PnP.PowerShell and read access equivalent to what 11
    needs to write (see that script's permission-verification caveat —
    the CSOM property-loading and claims-login-name resolution this
    script depends on are the least-verified PnP surface in this
    repo).
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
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
    Write-Host "Refusing to verify: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details." -ForegroundColor Red
    exit 2
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$envCheck = Test-KbEnvironmentReferences -Config $config -Overlay $overlay
if ($envCheck.Errors.Count -gt 0) {
    Write-Host "Refusing to verify: '$Environment' has $($envCheck.Errors.Count) unresolved group(s)/site(s). Run 02/03 first." -ForegroundColor Red
    exit 2
}

$findings = @()   # every entry is an ERROR — this script has no "warning" tier, unlike 06's orphan handling; permission drift is always worth a look
$scopesChecked = 0

Write-Host "=== Verifying library permissions: $Environment ===" -ForegroundColor Cyan
Write-Host ""

foreach ($scope in $config.scopes) {
    $scopePath = Get-KbScopePath -Scope $scope
    $sitePath = Get-KbSitePath -Scope $scope -NamingTemplates $config.naming
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $sitePath -Overlay $overlay

    try {
        $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
    } catch {
        $findings += "[$scopePath] Could not connect to $siteUrl : $($_.Exception.Message)"
        Write-Host "  $scopePath : CONNECTION FAILED — $($_.Exception.Message)" -ForegroundColor Red
        continue
    }
    $scopesChecked++

    # --- Site (web) level. ---
    $siteExpectedRoles = Get-KbExpectedSitePermissions -Config $config
    $siteExpected = Resolve-KbExpectedPermissions -RolePermissions $siteExpectedRoles -ScopePath $scopePath -Overlay $overlay -Connection $siteConnection
    $siteCurrent = Get-KbCurrentWebRoleAssignments -Connection $siteConnection
    $siteDiff = Get-KbPermissionDiff -Current $siteCurrent -Expected $siteExpected

    foreach ($g in $siteDiff.ToGrant) { $findings += "[$scopePath/site] MISSING: expected '$($g.LoginName)' to have '$($g.PermissionLevel)', not found." }
    foreach ($r in $siteDiff.ToRevoke) { $findings += "[$scopePath/site] UNEXPECTED: '$($r.LoginName)' $($r.Reason)." }
    foreach ($u in $siteDiff.UnexpectedIndividuals) { $findings += "[$scopePath/site] RULE 5 VIOLATION: individual user '$($u.Title)' ($($u.LoginName)) has direct permissions [$($u.Levels -join ', ')]." }

    $siteStatus = if (($siteDiff.ToGrant.Count + $siteDiff.ToRevoke.Count + $siteDiff.UnexpectedIndividuals.Count) -eq 0) { 'OK' } else { 'MISMATCH' }
    Write-Host "$scopePath [site]: $siteStatus" -ForegroundColor $(if ($siteStatus -eq 'OK') { 'DarkGray' } else { 'Red' })

    # --- Library level. ---
    foreach ($lib in $config.lifecycle_libraries) {
        $internalName = Get-KbLibraryInternalName -Library $lib
        $libExpectedRoles = Get-KbExpectedLibraryPermissions -Config $config -Library $lib
        $libExpected = Resolve-KbExpectedPermissions -RolePermissions $libExpectedRoles -ScopePath $scopePath -Overlay $overlay -Connection $siteConnection

        try {
            $libCurrent = Get-KbCurrentListRoleAssignments -InternalName $internalName -Connection $siteConnection
        } catch {
            $findings += "[$scopePath/$internalName] Could not read role assignments: $($_.Exception.Message)"
            Write-Host "  $internalName : READ FAILED — $($_.Exception.Message)" -ForegroundColor Red
            continue
        }

        if (-not $libCurrent.HasUniqueRoleAssignments) {
            $findings += "[$scopePath/$internalName] STILL INHERITING: HasUniqueRoleAssignments is false — this library is not uniquely permissioned. Run 11-assign-library-permissions.ps1."
        }

        $libDiff = Get-KbPermissionDiff -Current $libCurrent.Assignments -Expected $libExpected
        foreach ($g in $libDiff.ToGrant) { $findings += "[$scopePath/$internalName] MISSING: expected '$($g.LoginName)' to have '$($g.PermissionLevel)', not found." }
        foreach ($r in $libDiff.ToRevoke) { $findings += "[$scopePath/$internalName] UNEXPECTED: '$($r.LoginName)' $($r.Reason)." }
        foreach ($u in $libDiff.UnexpectedIndividuals) { $findings += "[$scopePath/$internalName] RULE 5 VIOLATION: individual user '$($u.Title)' ($($u.LoginName)) has direct permissions [$($u.Levels -join ', ')]." }

        $mismatchCount = $libDiff.ToGrant.Count + $libDiff.ToRevoke.Count + $libDiff.UnexpectedIndividuals.Count + $(if (-not $libCurrent.HasUniqueRoleAssignments) { 1 } else { 0 })
        $libStatus = if ($mismatchCount -eq 0) { 'OK' } else { 'MISMATCH' }
        Write-Host "  $internalName : $libStatus" -ForegroundColor $(if ($libStatus -eq 'OK') { 'DarkGray' } else { 'Red' })
    }
}

$summary = [PSCustomObject]@{
    Environment    = $Environment
    ScopesChecked  = $scopesChecked
    FindingsCount  = $findings.Count
    Findings       = $findings
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
if ($findings.Count -eq 0) {
    Write-Host "PASSED: effective permissions on every site and library in '$Environment' match ia-config.yaml. $scopesChecked scope(s) checked." -ForegroundColor Green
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

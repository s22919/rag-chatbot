<#
    THE main ongoing control against this design quietly rotting.
    Everything else in provisioning/scripts/ either builds something
    once or verifies one specific slice of it (12 = permissions, 13 =
    retention, 14 = file types, 06 = group/site existence, 08 = admin
    access). This script is the umbrella: it runs all of those
    comparisons together, in one pass, against the live tenant, and
    reports every category of drift from ia-config.yaml in a single
    machine-readable + human-readable output — meant to be scheduled
    (CI cron, Azure Automation, etc.), not run by hand on demand only.

    Read-only. Never writes anything to the tenant. Categories:

      - MissingSite    — a site ia-config.yaml expects has no resolved
                          ID in this environment's overlay, or a
                          resolved ID no longer exists live.
      - MissingGroup    — same, for Entra groups.
      - ExtraLibrary    — a document library exists in a site that
                          lifecycle_libraries does not describe (rule
                          7: nothing should exist that isn't in the
                          config). Heuristic — see Get-KbUnexpected
                          Libraries's docstring on default-library
                          exclusions.
      - PermissionMismatch — effective site/library permissions don't
                          match ia-config.yaml's permission_roles, a
                          library isn't uniquely permissioned (still
                          inheriting), or an individual user holds a
                          direct grant (rule 5 violation). Same
                          expected-permissions functions 11/12 use, so
                          this can't quietly define "correct"
                          differently than they do.
      - RetentionLabelDrift — an Archive library's retention label is
                          missing, wrong-named, or its underlying tag
                          doesn't match ADR 0002 (Delete/90 days/
                          TaggedAgeInDays). Same function 13 uses.
      - AdminMembershipDrift — administrator-group membership or
                          consumer-group ownership no longer matches
                          provisioning/environments/<Env>-admins.yaml.
                          Same diff function 07 uses to decide what to
                          write.

    Every category is independently SKIPPABLE (not fatal) if its
    prerequisite module isn't installed or its live check fails to
    connect — a missing ExchangeOnlineManagement module shouldn't blank
    out permission-drift reporting, and one unreachable site shouldn't
    abort the whole run. Skips are reported explicitly, not silently
    swallowed, so a schedule of this script degrading to "checks
    nothing" over time would still be visible in its own output.

    More self-contained than 13: establishes its own Connect-
    KbCompliance session for retention checks rather than assuming one
    is already ambient (13's actual behavior today — see its
    docstring). Everything this script reads live is UNVERIFIED
    against a real tenant to the same degree as the scripts it draws
    on — see Get-KbClaimsLoginName's and Connect-KbCompliance's
    docstrings before trusting a clean run as proof of anything.

    Exit codes: 0 = no drift found (in whatever categories could run).
    1 = drift found in at least one category. 2 = could not even
    start (bad config, unresolved environment prerequisites, no
    PnP.PowerShell).
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [string]$OutputJson,
    [string]$OutputMarkdown
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

if (-not (Get-Module -ListAvailable -Name PnP.PowerShell)) {
    Write-Host "Required module 'PnP.PowerShell' is not installed. Run: Install-Module PnP.PowerShell -Scope CurrentUser" -ForegroundColor Red
    exit 2
}
$graphAvailable = @('Microsoft.Graph.Authentication', 'Microsoft.Graph.Groups', 'Microsoft.Graph.Users') | ForEach-Object { Get-Module -ListAvailable -Name $_ } | Where-Object { $_ }
$graphAvailable = (@($graphAvailable).Count -ge 3)
$complianceAvailable = [bool](Get-Module -ListAvailable -Name ExchangeOnlineManagement)

$config = Get-KbConfig
$configFailures = Test-KbGovernanceRules -Config $config
if ($configFailures.Count -gt 0) {
    Write-Host "Refusing to scan: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details." -ForegroundColor Red
    exit 2
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$envCheck = Test-KbEnvironmentReferences -Config $config -Overlay $overlay

$findings = [ordered]@{
    MissingSite           = @()
    MissingGroup          = @()
    ExtraLibrary          = @()
    PermissionMismatch    = @()
    RetentionLabelDrift   = @()
    AdminMembershipDrift  = @()
}
$skipped = @()
$orphans = @($envCheck.Warnings)

foreach ($err in $envCheck.Errors) {
    if ($err -match "^Group '") {
        $findings.MissingGroup += $err
    } else {
        $findings.MissingSite += $err
    }
}

Write-Host "=== Detecting drift: $Environment ===" -ForegroundColor Cyan
Write-Host ""

# --- Live-existence pass for everything the overlay claims IS resolved. ---
if ($graphAvailable) {
    foreach ($entry in $overlay.entra_group_object_ids.GetEnumerator()) {
        if ([string]::IsNullOrWhiteSpace($entry.Value)) { continue }
        try {
            if (-not (Test-KbLiveGroupExists -ObjectId $entry.Value)) {
                $findings.MissingGroup += "Group '$($entry.Key)' resolves to '$($entry.Value)' in the overlay, but no longer exists live."
            }
        } catch {
            $skipped += "Live check for group '$($entry.Key)': $($_.Exception.Message)"
        }
    }
} else {
    $skipped += "MissingGroup live-existence checks — Microsoft.Graph modules not installed (overlay cross-reference above still ran)."
}

$pnpAdminConnection = $null
try {
    $pnpAdminConnection = Connect-KbPnPAdmin -Overlay $overlay
} catch {
    $skipped += "PnP admin connection (site live-existence checks, extra-library checks all depend on per-site connections below, unaffected): $($_.Exception.Message)"
}
if ($pnpAdminConnection) {
    foreach ($entry in $overlay.resolved_sites.GetEnumerator()) {
        if ([string]::IsNullOrWhiteSpace($entry.Value)) { continue }
        try {
            if (-not (Test-KbLiveSiteExists -SiteId $entry.Value -Connection $pnpAdminConnection)) {
                $findings.MissingSite += "Site '$($entry.Key)' resolves to '$($entry.Value)' in the overlay, but no longer exists live."
            }
        } catch {
            $skipped += "Live check for site '$($entry.Key)': $($_.Exception.Message)"
        }
    }
}

# --- Compliance (retention) session, established once for the whole run. ---
$complianceReady = $false
if ($complianceAvailable) {
    try {
        Connect-KbCompliance -Overlay $overlay | Out-Null
        $complianceReady = $true
    } catch {
        $skipped += "RetentionLabelDrift — could not establish a Security & Compliance session: $($_.Exception.Message)"
    }
} else {
    $skipped += "RetentionLabelDrift — ExchangeOnlineManagement module not installed."
}

$archiveLib = $config.lifecycle_libraries | Where-Object { $_.key -eq 'archive' }
$expectedArchiveLabel = "KB-Archive-Delete-$($archiveLib.retention.delete_after_days)"
$expectedArchiveDays = $archiveLib.retention.delete_after_days

$unresolvedSitePaths = @($findings.MissingSite | ForEach-Object {
    if ($_ -match "^Site '([^']+)'") { $Matches[1] }
})

$scopesChecked = 0
foreach ($scope in $config.scopes) {
    $scopePath = Get-KbScopePath -Scope $scope
    $sitePath = Get-KbSitePath -Scope $scope -NamingTemplates $config.naming

    if ($unresolvedSitePaths -contains $sitePath) {
        Write-Host "  $scopePath : SKIPPED (site not resolved/live — see MissingSite)" -ForegroundColor DarkYellow
        continue
    }

    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $sitePath -Overlay $overlay
    try {
        $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
    } catch {
        $findings.MissingSite += "[$scopePath] Resolved but could not connect to $siteUrl : $($_.Exception.Message)"
        Write-Host "  $scopePath : CONNECTION FAILED" -ForegroundColor Red
        continue
    }
    $scopesChecked++

    # --- Extra libraries. ---
    $expectedInternalNames = @($config.lifecycle_libraries | ForEach-Object { Get-KbLibraryInternalName -Library $_ })
    try {
        $extras = Get-KbUnexpectedLibraries -ExpectedInternalNames $expectedInternalNames -Connection $siteConnection
        foreach ($extra in $extras) {
            $findings.ExtraLibrary += "[$scopePath] Unexpected library '$($extra.Title)' (internal name '$($extra.InternalName)') exists but is not in ia-config.yaml's lifecycle_libraries."
        }
    } catch {
        $skipped += "[$scopePath] ExtraLibrary check: $($_.Exception.Message)"
    }

    # --- Site-level permissions. ---
    $siteExpectedRoles = Get-KbExpectedSitePermissions -Config $config
    $siteExpected = Resolve-KbExpectedPermissions -RolePermissions $siteExpectedRoles -ScopePath $scopePath -Overlay $overlay -Connection $siteConnection
    $siteCurrent = Get-KbCurrentWebRoleAssignments -Connection $siteConnection
    $siteDiff = Get-KbPermissionDiff -Current $siteCurrent -Expected $siteExpected
    foreach ($g in $siteDiff.ToGrant) { $findings.PermissionMismatch += "[$scopePath/site] MISSING: '$($g.LoginName)' should have '$($g.PermissionLevel)'." }
    foreach ($r in $siteDiff.ToRevoke) { $findings.PermissionMismatch += "[$scopePath/site] UNEXPECTED: '$($r.LoginName)' $($r.Reason)." }
    foreach ($u in $siteDiff.UnexpectedIndividuals) { $findings.PermissionMismatch += "[$scopePath/site] RULE 5 VIOLATION: individual '$($u.Title)' ($($u.LoginName)) has direct permissions." }

    # --- Per-library: permissions + extra-library exclusion set + retention (archive only). ---
    foreach ($lib in $config.lifecycle_libraries) {
        $internalName = Get-KbLibraryInternalName -Library $lib

        try {
            $libCurrent = Get-KbCurrentListRoleAssignments -InternalName $internalName -Connection $siteConnection
            if (-not $libCurrent.HasUniqueRoleAssignments) {
                $findings.PermissionMismatch += "[$scopePath/$internalName] STILL INHERITING — not uniquely permissioned."
            }
            $libExpectedRoles = Get-KbExpectedLibraryPermissions -Config $config -Library $lib
            $libExpected = Resolve-KbExpectedPermissions -RolePermissions $libExpectedRoles -ScopePath $scopePath -Overlay $overlay -Connection $siteConnection
            $libDiff = Get-KbPermissionDiff -Current $libCurrent.Assignments -Expected $libExpected
            foreach ($g in $libDiff.ToGrant) { $findings.PermissionMismatch += "[$scopePath/$internalName] MISSING: '$($g.LoginName)' should have '$($g.PermissionLevel)'." }
            foreach ($r in $libDiff.ToRevoke) { $findings.PermissionMismatch += "[$scopePath/$internalName] UNEXPECTED: '$($r.LoginName)' $($r.Reason)." }
            foreach ($u in $libDiff.UnexpectedIndividuals) { $findings.PermissionMismatch += "[$scopePath/$internalName] RULE 5 VIOLATION: individual '$($u.Title)' ($($u.LoginName)) has direct permissions." }
        } catch {
            $skipped += "[$scopePath/$internalName] PermissionMismatch check: $($_.Exception.Message)"
        }

        if ($lib.key -eq 'archive' -and $complianceReady) {
            try {
                $status = Get-KbLibraryRetentionLabelStatus -InternalName $internalName -Connection $siteConnection
                if ($status.Error) {
                    $findings.RetentionLabelDrift += "[$scopePath/$internalName] Could not read retention status: $($status.Error)"
                } elseif (-not $status.LabelName) {
                    $findings.RetentionLabelDrift += "[$scopePath/$internalName] NO LABEL SET."
                } elseif ($status.LabelName -ne $expectedArchiveLabel) {
                    $findings.RetentionLabelDrift += "[$scopePath/$internalName] WRONG LABEL: has '$($status.LabelName)', expected '$expectedArchiveLabel'."
                } else {
                    if ($status.RetentionAction -ne 'Delete') { $findings.RetentionLabelDrift += "[$scopePath/$internalName] RetentionAction is '$($status.RetentionAction)', expected 'Delete'." }
                    if ($status.RetentionDuration -ne $expectedArchiveDays) { $findings.RetentionLabelDrift += "[$scopePath/$internalName] RetentionDuration is '$($status.RetentionDuration)', expected $expectedArchiveDays." }
                    if ($status.RetentionType -ne 'TaggedAgeInDays') { $findings.RetentionLabelDrift += "[$scopePath/$internalName] RetentionType is '$($status.RetentionType)', expected 'TaggedAgeInDays'." }
                }
            } catch {
                $skipped += "[$scopePath/$internalName] RetentionLabelDrift check: $($_.Exception.Message)"
            }
        }
    }

    # NOTE: deliberately .StartsWith(), not -like — a -like pattern beginning with
    # an unescaped '[' is parsed as a wildcard character class, not literal text,
    # and would silently fail to match every one of these findings.
    $scopePrefix = "[$scopePath"
    $scopeMismatchCount = @($findings.ExtraLibrary + $findings.PermissionMismatch + $findings.RetentionLabelDrift | Where-Object { $_.StartsWith($scopePrefix) }).Count
    Write-Host "  $scopePath : $(if ($scopeMismatchCount -eq 0) { 'OK' } else { "$scopeMismatchCount finding(s)" })" -ForegroundColor $(if ($scopeMismatchCount -eq 0) { 'DarkGray' } else { 'Red' })
}

# --- Admin membership drift (Graph, once per environment — not per-site). ---
if ($graphAvailable) {
    $adminsPath = Join-Path $PSScriptRoot '..' 'environments' "$Environment-admins.yaml"
    if (Test-Path $adminsPath) {
        try {
            $membershipResults = Get-KbAdminMembershipDrift -Config $config -Environment $Environment -Overlay $overlay
            foreach ($r in $membershipResults) {
                if ($r.Status -eq 'Drift') {
                    if ($r.MemberDiff.ToAdd.Count -gt 0) { $findings.AdminMembershipDrift += "[$($r.Scope)/administrator] $($r.MemberDiff.ToAdd.Count) declared admin(s) not yet members live: $($r.MemberDiff.ToAdd -join ', ')." }
                    if ($r.MemberDiff.ToRemove.Count -gt 0) { $findings.AdminMembershipDrift += "[$($r.Scope)/administrator] $($r.MemberDiff.ToRemove.Count) member(s) live are not in the declaration (undeclared access): $($r.MemberDiff.ToRemove -join ', ')." }
                    if ($r.OwnerDiff.ToAdd.Count -gt 0) { $findings.AdminMembershipDrift += "[$($r.Scope)/consumer-ownership] $($r.OwnerDiff.ToAdd.Count) declared admin(s) missing consumer-group ownership: $($r.OwnerDiff.ToAdd -join ', ')." }
                    if ($r.OwnerDiff.ToRemove.Count -gt 0) { $findings.AdminMembershipDrift += "[$($r.Scope)/consumer-ownership] $($r.OwnerDiff.ToRemove.Count) unexpected consumer-group owner(s): $($r.OwnerDiff.ToRemove -join ', ')." }
                }
                if ($r.UnresolvableUpns.Count -gt 0) {
                    $findings.AdminMembershipDrift += "[$($r.Scope)] $($r.UnresolvableUpns.Count) UPN(s) in the admin declaration could not be resolved: $($r.UnresolvableUpns -join ', ')."
                }
            }
        } catch {
            $skipped += "AdminMembershipDrift: $($_.Exception.Message)"
        }
    } else {
        $skipped += "AdminMembershipDrift — no admin declaration file found at $adminsPath."
    }
} else {
    $skipped += "AdminMembershipDrift — Microsoft.Graph modules not installed."
}

# --- Aggregate, render, write. ---
$totalFindings = ($findings.Values | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum
$utcNow = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$commit = $null
try { $g = git rev-parse HEAD 2>$null; if ($LASTEXITCODE -eq 0) { $commit = $g } } catch {}

$report = [PSCustomObject]@{
    Environment    = $Environment
    GeneratedUtc   = $utcNow
    Commit         = $commit
    ScopesChecked  = $scopesChecked
    TotalFindings  = $totalFindings
    Findings       = $findings
    Skipped        = $skipped
    Orphans        = $orphans
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
foreach ($cat in $findings.Keys) {
    $count = $findings[$cat].Count
    Write-Host "  $cat : $count" -ForegroundColor $(if ($count -eq 0) { 'DarkGray' } else { 'Red' })
}
if ($skipped.Count -gt 0) {
    Write-Host "$($skipped.Count) check(s) skipped (not drift findings — see Skipped in the report):" -ForegroundColor Yellow
    $skipped | ForEach-Object { Write-Host "  - $_" -ForegroundColor Yellow }
}
if ($totalFindings -eq 0) {
    Write-Host "PASSED: no drift detected across $scopesChecked scope(s) checked." -ForegroundColor Green
} else {
    Write-Host "DRIFT DETECTED: $totalFindings finding(s) across $scopesChecked scope(s) checked." -ForegroundColor Red
}

# --- Markdown human summary. ---
if (-not $OutputMarkdown -or -not $OutputJson) {
    $reportsDir = Join-Path $PSScriptRoot '..' '..' 'compliance' 'drift-reports'
    New-Item -ItemType Directory -Force -Path $reportsDir | Out-Null
    $fileTimestamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
    if (-not $OutputMarkdown) { $OutputMarkdown = Join-Path $reportsDir "drift-$Environment-$fileTimestamp.md" }
    if (-not $OutputJson) { $OutputJson = Join-Path $reportsDir "drift-$Environment-$fileTimestamp.json" }
}

$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine("# Drift Report — $Environment")
[void]$md.AppendLine()
[void]$md.AppendLine("| | |")
[void]$md.AppendLine("|---|---|")
[void]$md.AppendLine("| Generated (UTC) | $utcNow |")
[void]$md.AppendLine("| Repository commit | $(if ($commit) { $commit } else { '(not available)' }) |")
[void]$md.AppendLine("| Scopes checked | $scopesChecked |")
[void]$md.AppendLine("| Total findings | $totalFindings |")
[void]$md.AppendLine()
[void]$md.AppendLine($(if ($totalFindings -eq 0) { "**PASSED** — no drift detected in any category that ran." } else { "**DRIFT DETECTED** — $totalFindings finding(s), see below." }))
[void]$md.AppendLine()
foreach ($cat in $findings.Keys) {
    [void]$md.AppendLine("## $cat ($($findings[$cat].Count))")
    [void]$md.AppendLine()
    if ($findings[$cat].Count -eq 0) {
        [void]$md.AppendLine("None.")
    } else {
        foreach ($f in $findings[$cat]) { [void]$md.AppendLine("- $f") }
    }
    [void]$md.AppendLine()
}
if ($skipped.Count -gt 0) {
    [void]$md.AppendLine("## Skipped checks ($($skipped.Count))")
    [void]$md.AppendLine()
    [void]$md.AppendLine("Not drift findings — a prerequisite module or connection wasn't available this run. A schedule of this script should not show these growing over time; that would itself mean coverage is silently shrinking.")
    [void]$md.AppendLine()
    foreach ($s in $skipped) { [void]$md.AppendLine("- $s") }
    [void]$md.AppendLine()
}
if ($orphans.Count -gt 0) {
    [void]$md.AppendLine("## Orphaned overlay entries ($($orphans.Count))")
    [void]$md.AppendLine()
    [void]$md.AppendLine("Informational, not a failure: overlay entries with no corresponding ia-config.yaml scope anymore.")
    [void]$md.AppendLine()
    foreach ($o in $orphans) { [void]$md.AppendLine("- $o") }
}

$md.ToString() | Set-Content -Path $OutputMarkdown -Encoding utf8
$report | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8
Write-Host ""
Write-Host "Machine-readable report: $OutputJson" -ForegroundColor Cyan
Write-Host "Human summary: $OutputMarkdown" -ForegroundColor Cyan

Write-Output $report
exit $(if ($totalFindings -gt 0) { 1 } else { 0 })

<#
    Reconciles each audience scope's administrator-group membership
    and consumer-group ownership to match a declarative list
    (provisioning/environments/<Environment>-admins.yaml). "Declarative"
    means full reconciliation, not additive-only: remove a UPN from
    the list and re-run, and that person loses access — they aren't
    just left alone.

    Per scope, the same set of declared people becomes:
      - members of grp-kb-<scope>-administrator (approval-workflow
        access, general scope administration)
      - owners of grp-kb-<scope>-consumer (so they can self-service
        manage that group's membership via Entra's My Groups, without
        needing a directory-wide admin role) — this is the mechanism
        behind "the admin group controls the consumer group's member
        list." See CLAUDE.md rule 12 and docs/information-architecture/
        sharepoint-ia-design.md's Permissions model.

    Consumer-group ownership is never reconciled down to zero even for
    a scope with no declared admins — Entra refuses to remove a
    group's last owner, and Sync-KbGroupOwners won't try; it leaves
    existing ownership in place and reports a warning instead. A
    zero-admin scope is a real governance gap (nobody can approve
    content, and nobody can manage that scope's consumer membership)
    — this script flags it loudly, and 08-report-admin-access.ps1
    flags it again on every review.

    -DryRun computes the full per-scope diff (who would be added to /
    removed from the administrator group and the consumer group's
    ownership) without writing anything.

    Requires Group.ReadWrite.All (membership/ownership) and
    User.Read.All (resolving declared UPNs to object IDs). Same
    fail-loud-before-writing and abort-on-first-permission-error
    posture as 02-provision-entra-groups.ps1: a permission error
    aborts the remaining scopes rather than partially applying.

    Prerequisite: run 02-provision-entra-groups.ps1 (and 03) first —
    this script refuses to run if any group ia-config.yaml expects
    isn't yet resolved in the target environment's overlay (same check
    06-validate-environment.ps1 does).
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

foreach ($required in @('Microsoft.Graph.Authentication', 'Microsoft.Graph.Groups', 'Microsoft.Graph.Users')) {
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

try {
    $groupScopes = if ($DryRun) { @('Group.Read.All', 'Group.ReadWrite.All') } else { @('Group.ReadWrite.All') }
    Assert-KbGraphScopes -AnyOf $groupScopes -Purpose 'managing group membership/ownership'
    Assert-KbGraphScopes -AnyOf @('User.Read.All', 'User.ReadBasic.All', 'Directory.Read.All') -Purpose 'resolving admin UPNs to user objects'
} catch {
    Write-Host "PERMISSION PREFLIGHT FAILED: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$declaration = Get-KbAdminDeclaration -Environment $Environment

$envCheck = Test-KbEnvironmentReferences -Config $config -Overlay $overlay
if ($envCheck.Errors.Count -gt 0) {
    Write-Host "Refusing to proceed: '$Environment' has $($envCheck.Errors.Count) unresolved group(s)/site(s). Run 02-provision-entra-groups.ps1 (and 03) first, then 06-validate-environment.ps1 to confirm." -ForegroundColor Red
    exit 2
}

$results = @()
$abortedOnPermissionError = $false

Write-Host "=== Assigning scope admins: $Environment$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
Write-Host ""

foreach ($scope in $config.scopes) {
    $scopePath = Get-KbScopePath -Scope $scope
    $adminGroupName = "grp-kb-$scopePath-administrator"
    $consumerGroupName = "grp-kb-$scopePath-consumer"
    $adminGroupId = $overlay.entra_group_object_ids[$adminGroupName]
    $consumerGroupId = $overlay.entra_group_object_ids[$consumerGroupName]

    $declaredUpns = @($declaration.scope_admins[$scopePath])
    if ($declaredUpns.Count -eq 0) {
        Write-Host "WARNING   $scopePath has zero declared admins." -ForegroundColor Yellow
    }

    if ($abortedOnPermissionError) {
        $results += [PSCustomObject]@{ Scope = $scopePath; Action = 'SkippedAfterAbort'; Detail = $null }
        continue
    }

    $desiredIds = @()
    $resolveErrors = @()
    foreach ($upn in $declaredUpns) {
        try {
            $desiredIds += Resolve-KbUserId -UserPrincipalName $upn
        } catch {
            $resolveErrors += $_.Exception.Message
        }
    }
    if ($resolveErrors.Count -gt 0) {
        Write-Host "FAILED    $scopePath -- could not resolve $($resolveErrors.Count) declared admin(s):" -ForegroundColor Red
        $resolveErrors | ForEach-Object { Write-Host "    - $_" -ForegroundColor Red }
        $results += [PSCustomObject]@{ Scope = $scopePath; Action = 'ResolveFailed'; Detail = ($resolveErrors -join '; ') }
        continue
    }

    $memberSync = Sync-KbGroupMembers -GroupId $adminGroupId -DesiredUserIds $desiredIds -DryRun:$DryRun
    $ownerSync = Sync-KbGroupOwners -GroupId $consumerGroupId -DesiredUserIds $desiredIds -DryRun:$DryRun

    $allErrors = @($memberSync.Errors + $ownerSync.Errors)
    if ($allErrors | Where-Object { $_ -match 'Authorization_RequestDenied|Insufficient privileges' }) {
        $abortedOnPermissionError = $true
        Write-Host "PERMISSION DENIED at $scopePath -- aborting remaining scopes." -ForegroundColor Red
    }

    $line = "$scopePath -- admins: +$($memberSync.ToAdd.Count) -$($memberSync.ToRemove.Count); consumer owners: +$($ownerSync.ToAdd.Count) -$($ownerSync.ToRemove.Count)"
    if ($ownerSync.Warning) { $line += " [$($ownerSync.Warning)]" }
    Write-Host $line -ForegroundColor $(if ($allErrors.Count -gt 0) { 'Red' } else { 'Gray' })
    $allErrors | ForEach-Object { Write-Host "    - $_" -ForegroundColor Red }

    $results += [PSCustomObject]@{
        Scope          = $scopePath
        Action         = if ($allErrors.Count -gt 0) { 'SyncedWithErrors' } else { 'Synced' }
        MembersAdded   = $memberSync.ToAdd
        MembersRemoved = $memberSync.ToRemove
        OwnersAdded    = $ownerSync.ToAdd
        OwnersRemoved  = $ownerSync.ToRemove
        OwnerWarning   = $ownerSync.Warning
        Errors         = $allErrors
    }
}

$zeroAdminScopes = @($config.scopes | ForEach-Object { Get-KbScopePath -Scope $_ } | Where-Object {
    @($declaration.scope_admins[$_]).Count -eq 0
})

$summary = [PSCustomObject]@{
    Environment      = $Environment
    DryRun           = [bool]$DryRun
    ScopesProcessed  = $results.Count
    ScopesWithErrors = @($results | Where-Object { $_.Errors -and $_.Errors.Count -gt 0 }).Count
    ZeroAdminScopes  = $zeroAdminScopes
    Results          = $results
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, ScopesProcessed, ScopesWithErrors | Format-List | Out-Host
if ($zeroAdminScopes.Count -gt 0) {
    Write-Host "$($zeroAdminScopes.Count) scope(s) with zero declared admins: $($zeroAdminScopes -join ', ')" -ForegroundColor Yellow
}

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 8 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

$exitCode = 0
if ($abortedOnPermissionError) {
    $exitCode = 2
} elseif ($summary.ScopesWithErrors -gt 0) {
    $exitCode = 1
}

Write-Output $summary
exit $exitCode

<#
    Provisions the two SharePoint lists the submission/approval
    workflow (docs/requirements/file-submission-workflow-design.md)
    depends on, per scope: WorkflowSubmissions (current state) and
    WorkflowSubmissionHistory (append-only audit log) — siblings to
    the 4 lifecycle libraries in each scope's site, never a single
    global list (see ia-config.yaml's workflow_lists comment block for
    why: the same "structural boundary, not a metadata column"
    reasoning already used for lifecycle state, applied here to
    workflow data instead of documents).

    Per scope: create-or-confirm both lists (New-KbSharePointLibrary
    -Template GenericList — same idempotent contract used for the
    lifecycle libraries, just a different PnP template), create-or-
    confirm every field ia-config.yaml's workflow_lists declares
    (New-KbListField — LIST-scoped, deliberately NOT hub-syndicated
    content-type columns; see that function's docstring), then break
    inheritance and grant administrator-only Full Control (Get-KbExpected
    WorkflowListPermissions — hardcoded, no consumer access at all,
    same population that already has Full Control on pending_approval
    and archive). Fully declarative on the permission step, same as
    11-assign-library-permissions.ps1: a second run revokes anything
    that doesn't match, not just adds what's missing.

    Does NOT create Managed Metadata fields (none are declared in
    workflow_lists today) or associate a content type — these lists
    intentionally have no content type; every field is list-scoped.

    Shares this repo's least-verified-PnP-surface caveats with every
    other write script here (New-PnPField's parameter set, the claims-
    login-name permission-granting path) — see Get-KbClaimsLoginName's
    and New-KbSiteColumn's docstrings before trusting this against a
    real tenant.

    Requires PnP.PowerShell and the same permission level as
    03/09/11.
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

$listDefs = @(
    @{ Key = 'submissions'; Def = $config.workflow_lists.submissions }
    @{ Key = 'history'; Def = $config.workflow_lists.history }
)

$results = @()
$abortedOnPermissionError = $false
$expectedRoles = Get-KbExpectedWorkflowListPermissions -Config $config

Write-Host "=== Provisioning workflow lists: $Environment$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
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
        Write-Host "  $scopePath : CONNECTION FAILED — $($_.Exception.Message)" -ForegroundColor Red
        $results += [PSCustomObject]@{ Scope = $scopePath; Action = 'ConnectionFailed'; Detail = $_.Exception.Message }
        continue
    }

    $listResults = @()
    foreach ($entry in $listDefs) {
        $internalName = $entry.Def.internal_name
        $listCreate = New-KbSharePointLibrary -InternalName $internalName -DisplayName $entry.Def.display_name -Connection $siteConnection -Template GenericList -DryRun:$DryRun
        Write-Host "  $scopePath/$internalName : $($listCreate.Action)" -ForegroundColor $(if ($listCreate.Action -in @('Failed', 'PermissionDenied')) { 'Red' } else { 'DarkGray' })
        if ($listCreate.Action -eq 'PermissionDenied') { $abortedOnPermissionError = $true }

        $fieldResults = @()
        if (-not $DryRun -and $listCreate.Action -in @('AlreadyExists', 'Created')) {
            foreach ($column in $entry.Def.fields) {
                $fieldResult = New-KbListField -Column $column -List $internalName -Connection $siteConnection
                $fieldResults += $fieldResult
                if ($fieldResult.Action -in @('Failed', 'PermissionDenied')) {
                    Write-Host "    field $($fieldResult.InternalName) : $($fieldResult.Action) — $($fieldResult.Detail)" -ForegroundColor Red
                    if ($fieldResult.Action -eq 'PermissionDenied') { $abortedOnPermissionError = $true }
                }
            }
        }

        $permSync = $null
        if (-not $DryRun -and -not $abortedOnPermissionError -and $listCreate.Action -in @('AlreadyExists', 'Created')) {
            $expected = Resolve-KbExpectedPermissions -RolePermissions $expectedRoles -ScopePath $scopePath -Overlay $overlay -Connection $siteConnection -EnsurePrincipal
            $permSync = Sync-KbListPermissions -InternalName $internalName -Expected $expected -Connection $siteConnection -DryRun:$DryRun
            $grantCount = if ($permSync.Diff) { $permSync.Diff.ToGrant.Count } else { 0 }
            $revokeCount = if ($permSync.Diff) { $permSync.Diff.ToRevoke.Count } else { 0 }
            Write-Host "    permissions [$($permSync.BreakResult.Action)] grant:$grantCount revoke:$revokeCount" -ForegroundColor $(if ($permSync.Errors.Count -gt 0) { 'Red' } else { 'DarkGray' })
            $permSync.Errors | ForEach-Object { Write-Host "      - $_" -ForegroundColor Red }
            if ($permSync.Errors | Where-Object { $_ -match 'Authorization_RequestDenied|Insufficient privileges|\(403\)|Forbidden' }) {
                $abortedOnPermissionError = $true
            }
        }

        $listResults += [PSCustomObject]@{
            List = $internalName; ListAction = $listCreate.Action
            FieldsCreated = @($fieldResults | Where-Object Action -eq 'Created').Count
            FieldsFailed = @($fieldResults | Where-Object Action -in @('Failed', 'PermissionDenied', 'Unsupported')).Count
            PermissionSync = $permSync
        }
        if ($abortedOnPermissionError) { break }
    }

    $results += [PSCustomObject]@{ Scope = $scopePath; Action = 'Processed'; Lists = $listResults }
}

$allLists = @($results | ForEach-Object { $_.Lists })
$summary = [PSCustomObject]@{
    Environment       = $Environment
    DryRun            = [bool]$DryRun
    ScopesProcessed   = @($results | Where-Object Action -eq 'Processed').Count
    ListsWithFailures = @($allLists | Where-Object { $_.FieldsFailed -gt 0 }).Count
    Results           = $results
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, ScopesProcessed, ListsWithFailures | Format-List | Out-Host

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

$exitCode = 0
if ($abortedOnPermissionError) {
    $exitCode = 2
} elseif ($summary.ListsWithFailures -gt 0) {
    $exitCode = 1
}

Write-Output $summary
exit $exitCode

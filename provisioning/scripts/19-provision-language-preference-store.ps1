<#
    Provisions the single global SharePoint list the language-preference
    feature depends on: UserLanguagePreferences (ia-config.yaml's
    agent_preferences.language) — one row per user, sited in the ORG
    scope's site, never per-scope. See
    docs/requirements/language-preference-design-note.md for why this
    is a single global list rather than a sibling to the per-scope
    workflow_lists.

    Unlike 16-provision-workflow-lists.ps1, there is no per-scope loop
    here — exactly one site, the org scope's, is ever touched. Same
    idempotent create-or-confirm contract otherwise: New-KbSharePointLibrary
    -Template GenericList for the list itself, New-KbListField for each
    declared field (list-scoped, not hub-syndicated — same reasoning as
    workflow_lists' fields), then a declarative permission sync
    (Get-KbExpectedLanguagePreferenceListPermissions — org-scope
    administrator only, Full Control, no consumer access) that revokes
    anything that doesn't match on a second run, not just adds what's
    missing.

    Shares this repo's least-verified-PnP-surface caveats with every
    other write script here — see Get-KbClaimsLoginName's and
    New-KbSiteColumn's docstrings before trusting this against a real
    tenant.

    Requires PnP.PowerShell and the same permission level as 03/09/11/16.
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

$orgScope = $config.scopes | Where-Object { $_.type -eq 'org' } | Select-Object -First 1
if (-not $orgScope) {
    Write-Host "Refusing to proceed: ia-config.yaml has no 'org' scope — agent_preferences.language has nowhere to live." -ForegroundColor Red
    exit 2
}

$listDef = $config.agent_preferences.language
$scopePath = Get-KbScopePath -Scope $orgScope
$sitePath = Get-KbSitePath -Scope $orgScope -NamingTemplates $config.naming
$siteUrl = Get-KbAbsoluteSiteUrl -SitePath $sitePath -Overlay $overlay

Write-Host "=== Provisioning language preference store: $Environment$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
Write-Host ""

$expectedRoles = Get-KbExpectedLanguagePreferenceListPermissions -Config $config
$internalName = $listDef.internal_name

try {
    $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
} catch {
    Write-Host "  $scopePath : CONNECTION FAILED — $($_.Exception.Message)" -ForegroundColor Red
    $summary = [PSCustomObject]@{
        Environment = $Environment; DryRun = [bool]$DryRun
        Action      = 'ConnectionFailed'; Detail = $_.Exception.Message
    }
    if ($OutputJson) { $summary | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8 }
    Write-Output $summary
    exit 2
}

$listCreate = New-KbSharePointLibrary -InternalName $internalName -DisplayName $listDef.display_name -Connection $siteConnection -Template GenericList -DryRun:$DryRun
Write-Host "  $scopePath/$internalName : $($listCreate.Action)" -ForegroundColor $(if ($listCreate.Action -in @('Failed', 'PermissionDenied')) { 'Red' } else { 'DarkGray' })

$abortedOnPermissionError = ($listCreate.Action -eq 'PermissionDenied')

$fieldResults = @()
if (-not $DryRun -and -not $abortedOnPermissionError -and $listCreate.Action -in @('AlreadyExists', 'Created')) {
    foreach ($column in $listDef.fields) {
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

$summary = [PSCustomObject]@{
    Environment   = $Environment
    DryRun        = [bool]$DryRun
    Scope         = $scopePath
    List          = $internalName
    ListAction    = $listCreate.Action
    FieldsCreated = @($fieldResults | Where-Object Action -eq 'Created').Count
    FieldsFailed  = @($fieldResults | Where-Object Action -in @('Failed', 'PermissionDenied', 'Unsupported')).Count
    PermissionSync = $permSync
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, Scope, List, ListAction, FieldsCreated, FieldsFailed | Format-List | Out-Host

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

$exitCode = 0
if ($abortedOnPermissionError) {
    $exitCode = 2
} elseif ($summary.FieldsFailed -gt 0) {
    $exitCode = 1
}

Write-Output $summary
exit $exitCode

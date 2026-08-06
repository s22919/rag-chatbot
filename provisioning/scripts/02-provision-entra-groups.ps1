<#
    Idempotent, re-runnable script that creates the Entra ID security
    groups ia-config.yaml implies for every scope — one 'administrator'
    and one 'consumer' group per scope (see ia-config.yaml's
    permission_roles for why it's these 2 roles, not more).

    -DryRun computes and prints the full diff (AlreadyExists /
    WouldCreate / Ambiguous) without creating anything — it still
    needs a live read-only Graph session to know current state; it
    isn't a pure offline guess. Without -DryRun, only groups that
    don't already exist get created, and newly-created object IDs are
    recorded into the target environment's overlay (provisioning/
    environments/<Environment>.yaml). Re-running after a partial or
    full run is safe: already-resolved groups are confirmed, not
    recreated, and make zero write calls.

    Fails loudly, before any write, if the current Graph session lacks
    the required scope — see Assert-KbGraphScopes. If a permission
    error is still hit mid-run (e.g. a tenant-level restriction beyond
    what the token's scopes show), the run aborts on the FIRST such
    error instead of ploughing through the remaining ~40 groups
    accumulating the same failure over and over — that's the
    difference between "clear failure" and "partial application" this
    script is required to preserve.

    Requires: Microsoft.Graph.Authentication and Microsoft.Graph.Groups,
    plus an active Connect-MgGraph session (interactive or app-only —
    see provisioning/scripts/00-connect.ps1) holding Group.Read.All
    (dry-run) or Group.ReadWrite.All (real run).

    Structured output: returns a summary object (Environment, DryRun,
    counts per outcome, and the full per-group Results array) suitable
    for a CI step to capture and branch on. Pass -OutputJson to also
    write the same structure to a file for log/artifact upload. Exit
    codes: 0 = clean, 1 = one or more per-group failures/ambiguities,
    2 = aborted before or during the run due to a permission problem
    or invalid config — deliberately distinct from 1 so CI can tell
    "something needs a human to fix a specific group" apart from
    "this whole run needs different credentials."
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

foreach ($required in @('Microsoft.Graph.Authentication', 'Microsoft.Graph.Groups')) {
    if (-not (Get-Module -ListAvailable -Name $required)) {
        Write-Host "Required module '$required' is not installed. Run: Install-Module $required -Scope CurrentUser" -ForegroundColor Red
        exit 2
    }
}

$config = Get-KbConfig
$configFailures = Test-KbGovernanceRules -Config $config
if ($configFailures.Count -gt 0) {
    Write-Host "Refusing to provision: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details." -ForegroundColor Red
    $configFailures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    exit 2
}

# --- Pre-flight: fail loudly on insufficient permissions BEFORE any writes. ---
try {
    $requiredScopes = if ($DryRun) { @('Group.Read.All', 'Group.ReadWrite.All') } else { @('Group.ReadWrite.All') }
    Assert-KbGraphScopes -AnyOf $requiredScopes -Purpose 'creating Entra groups'
} catch {
    Write-Host "PERMISSION PREFLIGHT FAILED: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$expectedGroups = Get-KbExpectedGroupNames -Config $config

$results = @()
$overlayChanged = $false
$abortedOnPermissionError = $false

Write-Host "=== Provisioning Entra groups: $Environment$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
Write-Host "$($expectedGroups.Count) groups expected (2 per scope x $($config.scopes.Count) scopes)."
Write-Host ""

foreach ($g in $expectedGroups) {
    if ($abortedOnPermissionError) {
        $results += [PSCustomObject]@{
            Name = $g.Name; Scope = $g.Scope; Role = $g.Role
            Action = 'SkippedAfterAbort'; ObjectId = $null
            Detail = 'Run aborted after an earlier permission error — not attempted.'
        }
        continue
    }

    $outcome = New-KbEntraGroup -DisplayName $g.Name -MailNickname $g.Name -DryRun:$DryRun

    $results += [PSCustomObject]@{
        Name = $g.Name; Scope = $g.Scope; Role = $g.Role
        Action = $outcome.Action; ObjectId = $outcome.ObjectId; Detail = $outcome.Detail
    }

    switch ($outcome.Action) {
        'Created' {
            $overlay.entra_group_object_ids[$g.Name] = $outcome.ObjectId
            $overlayChanged = $true
            Write-Host "CREATED       $($g.Name) -> $($outcome.ObjectId)" -ForegroundColor Green
        }
        'AlreadyExists' {
            if ($overlay.entra_group_object_ids[$g.Name] -ne $outcome.ObjectId) {
                $overlay.entra_group_object_ids[$g.Name] = $outcome.ObjectId
                $overlayChanged = $true
            }
            Write-Host "OK            $($g.Name) already exists -> $($outcome.ObjectId)" -ForegroundColor DarkGray
        }
        'WouldCreate' {
            Write-Host "WOULD CREATE  $($g.Name)" -ForegroundColor Yellow
        }
        'Ambiguous' {
            Write-Host "AMBIGUOUS     $($g.Name): $($outcome.Detail)" -ForegroundColor Red
        }
        'PermissionDenied' {
            Write-Host "PERMISSION DENIED  $($g.Name): $($outcome.Detail)" -ForegroundColor Red
            Write-Host "Aborting remaining groups — this looks systemic, not specific to one group." -ForegroundColor Red
            $abortedOnPermissionError = $true
        }
        'Failed' {
            Write-Host "FAILED        $($g.Name): $($outcome.Detail)" -ForegroundColor Red
        }
    }
}

if ($overlayChanged -and -not $DryRun) {
    Save-KbEnvironmentOverlay -Environment $Environment -Overlay $overlay
    Write-Host ""
    Write-Host "Recorded object IDs into provisioning/environments/$Environment.yaml" -ForegroundColor Cyan
}

$summary = [PSCustomObject]@{
    Environment       = $Environment
    DryRun            = [bool]$DryRun
    Expected          = $expectedGroups.Count
    Created           = @($results | Where-Object Action -eq 'Created').Count
    AlreadyExisted    = @($results | Where-Object Action -eq 'AlreadyExists').Count
    WouldCreate       = @($results | Where-Object Action -eq 'WouldCreate').Count
    Ambiguous         = @($results | Where-Object Action -eq 'Ambiguous').Count
    Failed            = @($results | Where-Object Action -eq 'Failed').Count
    PermissionDenied  = @($results | Where-Object Action -eq 'PermissionDenied').Count
    SkippedAfterAbort = @($results | Where-Object Action -eq 'SkippedAfterAbort').Count
    Results           = $results
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, Expected, Created, AlreadyExisted, WouldCreate, Ambiguous, Failed, PermissionDenied, SkippedAfterAbort |
    Format-List | Out-Host

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 6 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

$exitCode = 0
if ($summary.PermissionDenied -gt 0 -or $summary.SkippedAfterAbort -gt 0) {
    $exitCode = 2
} elseif ($summary.Ambiguous -gt 0 -or $summary.Failed -gt 0) {
    $exitCode = 1
}

Write-Output $summary
exit $exitCode

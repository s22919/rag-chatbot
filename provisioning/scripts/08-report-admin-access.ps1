<#
    Access review report for GDPR Article 5(2) accountability: for
    every audience scope, who currently has administrator-group
    membership and consumer-group ownership, per LIVE Graph state —
    not the declarative file. The point of a review is to catch drift
    between what's declared and what's actually there, so this reads
    the tenant directly rather than just re-printing
    provisioning/environments/<Environment>-admins.yaml.

    Cross-checks the invariant 07-assign-scope-admins.ps1 is supposed
    to maintain (consumer-group ownership == administrator-group
    membership, per scope) and flags any scope where they've drifted
    apart — likely a manual change made outside that script, or a
    prior run that partially failed. Also flags any scope with zero
    admins. Both are surfaced at the top of the report, not buried in
    the full table.

    Read-only: requires Group.Read.All (or ReadWrite) and User.Read.All
    to resolve object IDs back to UPNs for the report. Never writes
    anything to Entra.

    Accountability fields recorded in the output itself (not just
    inferred from file metadata, since the report is meant to stand on
    its own as evidence): UTC + local generation timestamp, the Graph
    identity that ran it (falling back to the OS identity if the
    session has no user account — e.g. an app-only/service-principal
    run), the environment reviewed, and the repository commit the
    review was generated from, if available.

    Default output path: compliance/access-reviews/access-review-
    <Environment>-<UTC timestamp>.md. See compliance/access-reviews/
    README.md for why that directory's contents are gitignored by
    default, and the git-vs-restricted-store decision that implies —
    this script doesn't decide that for you, it just writes the file.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [string]$OutputPath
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

try {
    Assert-KbGraphScopes -AnyOf @('Group.Read.All', 'Group.ReadWrite.All') -Purpose 'reading group membership/ownership for the access review'
    Assert-KbGraphScopes -AnyOf @('User.Read.All', 'User.ReadBasic.All', 'Directory.Read.All') -Purpose 'resolving user object IDs to UPNs'
} catch {
    Write-Host "PERMISSION PREFLIGHT FAILED: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

$config = Get-KbConfig
$overlay = Get-KbEnvironmentOverlay -Environment $Environment

# --- Accountability metadata: who ran this, when, from what. ---
$context = Get-MgContext
$runByGraph = if ($context -and $context.Account) { $context.Account } else { '(no Graph account on session context — app-only/service-principal run?)' }
$runByOs = "$env:USERDOMAIN\$env:USERNAME"
$utcNow = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$localNow = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')
$commit = $null
try {
    $gitOutput = git rev-parse HEAD 2>$null
    if ($LASTEXITCODE -eq 0) { $commit = $gitOutput }
} catch {}

$rows = @()
$zeroAdminScopes = @()
$driftScopes = @()
$unresolvedScopes = @()

foreach ($scope in $config.scopes) {
    $scopePath = Get-KbScopePath -Scope $scope
    $adminGroupName = "grp-kb-$scopePath-administrator"
    $consumerGroupName = "grp-kb-$scopePath-consumer"
    $adminGroupId = $overlay.entra_group_object_ids[$adminGroupName]
    $consumerGroupId = $overlay.entra_group_object_ids[$consumerGroupName]

    if (-not $adminGroupId -or -not $consumerGroupId) {
        $unresolvedScopes += $scopePath
        $rows += [PSCustomObject]@{
            Scope = $scopePath; AdminGroup = $adminGroupName; Admins = '(group not resolved in this environment)'
            ConsumerGroup = $consumerGroupName; OwnershipMatches = 'N/A'
        }
        continue
    }

    $adminMembers = @(Get-MgGroupMember -GroupId $adminGroupId -All -ErrorAction Stop)
    $consumerOwners = @(Get-MgGroupOwner -GroupId $consumerGroupId -All -ErrorAction Stop)

    $adminIds = @($adminMembers | ForEach-Object { $_.Id }) | Sort-Object
    $ownerIds = @($consumerOwners | ForEach-Object { $_.Id }) | Sort-Object
    $matches = -not (Compare-Object $adminIds $ownerIds)

    $adminUpns = @($adminMembers | ForEach-Object {
        try { (Get-MgUser -UserId $_.Id -ErrorAction Stop).UserPrincipalName } catch { "$($_.Id) (could not resolve UPN)" }
    })

    if ($adminMembers.Count -eq 0) { $zeroAdminScopes += $scopePath }
    if (-not $matches) { $driftScopes += $scopePath }

    $rows += [PSCustomObject]@{
        Scope             = $scopePath
        AdminGroup        = $adminGroupName
        Admins            = if ($adminUpns.Count -gt 0) { $adminUpns -join ', ' } else { '(none)' }
        ConsumerGroup     = $consumerGroupName
        OwnershipMatches  = if ($matches) { 'Yes' } else { 'NO — drift, see findings' }
    }
}

# --- Render markdown. ---
$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine("# Access Review: Knowledge Base Admin Groups — $Environment")
[void]$md.AppendLine()
[void]$md.AppendLine("This is a GDPR Article 5(2) accountability record: who had administrative access to which audience scope as of the timestamp below, and who ran the review that confirms it.")
[void]$md.AppendLine()
[void]$md.AppendLine("| | |")
[void]$md.AppendLine("|---|---|")
[void]$md.AppendLine("| Generated (UTC) | $utcNow |")
[void]$md.AppendLine("| Generated (local) | $localNow |")
[void]$md.AppendLine("| Run by (Graph identity) | $runByGraph |")
[void]$md.AppendLine("| Run by (OS identity) | $runByOs |")
[void]$md.AppendLine("| Environment | $Environment |")
[void]$md.AppendLine("| Repository commit | $(if ($commit) { $commit } else { '(not available — not run from a git checkout, or git not on PATH)' }) |")
[void]$md.AppendLine()
[void]$md.AppendLine("## Findings requiring attention")
[void]$md.AppendLine()
if ($zeroAdminScopes.Count -eq 0 -and $driftScopes.Count -eq 0 -and $unresolvedScopes.Count -eq 0) {
    [void]$md.AppendLine("None. Every scope has at least one declared administrator, and every consumer group's ownership matches its administrator group's membership.")
} else {
    if ($unresolvedScopes.Count -gt 0) {
        [void]$md.AppendLine("- **Unresolved groups** ($($unresolvedScopes.Count)): $($unresolvedScopes -join ', ') — administrator/consumer group not yet created in this environment. Run 02-provision-entra-groups.ps1.")
    }
    if ($zeroAdminScopes.Count -gt 0) {
        [void]$md.AppendLine("- **Zero-admin scopes** ($($zeroAdminScopes.Count)): $($zeroAdminScopes -join ', ') — nobody can approve content or manage the consumer group's membership here until an admin is declared in provisioning/environments/$Environment-admins.yaml and 07-assign-scope-admins.ps1 is re-run.")
    }
    if ($driftScopes.Count -gt 0) {
        [void]$md.AppendLine("- **Ownership drift** ($($driftScopes.Count)): $($driftScopes -join ', ') — consumer-group ownership does not match administrator-group membership. Likely a manual change made outside 07-assign-scope-admins.ps1, or a prior run that partially failed. Investigate before relying on this scope's access controls.")
    }
}
[void]$md.AppendLine()
[void]$md.AppendLine("## Full admin map")
[void]$md.AppendLine()
[void]$md.AppendLine("| Scope | Administrator group | Current admins (member of administrator group) | Consumer group | Consumer ownership matches admins? |")
[void]$md.AppendLine("|---|---|---|---|---|")
foreach ($row in $rows) {
    [void]$md.AppendLine("| $($row.Scope) | $($row.AdminGroup) | $($row.Admins) | $($row.ConsumerGroup) | $($row.OwnershipMatches) |")
}

if (-not $OutputPath) {
    $reportsDir = Join-Path $PSScriptRoot '..' '..' 'compliance' 'access-reviews'
    New-Item -ItemType Directory -Force -Path $reportsDir | Out-Null
    $fileTimestamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
    $OutputPath = Join-Path $reportsDir "access-review-$Environment-$fileTimestamp.md"
}
$md.ToString() | Set-Content -Path $OutputPath -Encoding utf8

Write-Host "Access review written to $OutputPath" -ForegroundColor Cyan
if ($zeroAdminScopes.Count -gt 0 -or $driftScopes.Count -gt 0 -or $unresolvedScopes.Count -gt 0) {
    Write-Host "$($zeroAdminScopes.Count) zero-admin scope(s), $($driftScopes.Count) drift scope(s), $($unresolvedScopes.Count) unresolved scope(s) — see 'Findings requiring attention' in the report." -ForegroundColor Yellow
}

exit 0

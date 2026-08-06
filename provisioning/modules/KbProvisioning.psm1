<#
    Shared helpers for all provisioning scripts. Import with:
        Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force

    Functions that talk to a live tenant (Entra, SharePoint, Power
    Platform, Copilot Studio) are intentionally left as stubs — see the
    "NOT IMPLEMENTED" markers below. This module is safe to import and
    exercise (Get-KbConfig / Test-KbGovernanceRules) without any tenant
    access or credentials at all; that's deliberate, so config
    correctness can be checked in CI without touching production.

    Rule 8 in CLAUDE.md: no secret ever lives in an env var value or a
    file in this repo. Get-KbSecret is the only sanctioned way to read
    credential material, and it always resolves from Key Vault.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Import-KbDotEnv {
    <#
        Loads a local .env file into the current process's environment
        variables, for interactive dev convenience only. Does nothing
        (and errors nothing) if the file doesn't exist — CI/automation
        should supply real pipeline variables instead of relying on
        this at all.
    #>
    param(
        [string]$Path = (Join-Path $PSScriptRoot '..' 'config' '.env')
    )

    if (-not (Test-Path $Path)) {
        return
    }

    Get-Content -Path $Path | ForEach-Object {
        $line = $_.Trim()
        if ($line -eq '' -or $line.StartsWith('#')) { return }
        $idx = $line.IndexOf('=')
        if ($idx -lt 1) { return }
        $name = $line.Substring(0, $idx).Trim()
        $value = $line.Substring($idx + 1).Trim()
        [System.Environment]::SetEnvironmentVariable($name, $value, 'Process')
    }
}

function Get-KbRequiredEnv {
    <# Fails loudly instead of silently provisioning against $null. #>
    param([Parameter(Mandatory)][string]$Name)

    $value = [System.Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "Required environment variable '$Name' is not set. See provisioning/config/.env.example."
    }
    return $value
}

function Get-KbSecret {
    <#
        The ONLY sanctioned way to read credential material in this
        repo. Always resolves from Key Vault — never from an env var
        value, never from a file. See CLAUDE.md rule 8.

        Requires the Az.KeyVault module and an already-authenticated
        Az context (Connect-AzAccount, or a workload-identity /
        managed-identity context in CI) — that authentication itself
        must not depend on a secret stored in this repo either.
    #>
    param([Parameter(Mandatory)][string]$SecretName)

    $vaultUri = Get-KbRequiredEnv -Name 'KB_KEYVAULT_URI'
    $vaultName = ([Uri]$vaultUri).Host.Split('.')[0]

    if (-not (Get-Module -ListAvailable -Name Az.KeyVault)) {
        throw "Az.KeyVault module not installed. Run: Install-Module Az.KeyVault -Scope CurrentUser"
    }

    $secret = Get-AzKeyVaultSecret -VaultName $vaultName -Name $SecretName -AsPlainText
    if (-not $secret) {
        throw "Secret '$SecretName' not found in vault '$vaultName'."
    }
    return $secret
}

function Get-KbConfig {
    <#
        Loads and parses ia-config.yaml — the single source of truth
        (docs/information-architecture/ia-config.yaml). Requires the
        powershell-yaml module: Install-Module powershell-yaml -Scope
        CurrentUser.
    #>
    param(
        [string]$Path = $env:KB_IA_CONFIG_PATH
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        $Path = Join-Path $PSScriptRoot '..' '..' 'docs' 'information-architecture' 'ia-config.yaml'
    }
    $Path = (Resolve-Path $Path).Path

    if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
        throw "powershell-yaml module not installed. Run: Install-Module powershell-yaml -Scope CurrentUser"
    }
    Import-Module powershell-yaml -ErrorAction Stop

    $raw = Get-Content -Path $Path -Raw
    return ConvertFrom-Yaml $raw
}

function Test-KbGovernanceRules {
    <#
        Structural validation of ia-config.yaml against its own
        governance_rules block. This needs no tenant access at all —
        it's pure config validation, safe to run in CI on every PR
        that touches ia-config.yaml.

        Returns an array of failure objects (empty array = pass).
        Doesn't throw on failure by default so callers can decide
        whether to fail a pipeline or just report.
    #>
    param(
        [Parameter(Mandatory)]$Config
    )

    $failures = @()

    # archive-never-reachable
    $archive = $Config.lifecycle_libraries | Where-Object { $_.key -eq 'archive' }
    if (-not $archive) {
        $failures += "lifecycle_libraries has no 'archive' entry."
    } elseif ($archive.agent_reachable -ne $false) {
        $failures += "lifecycle_libraries.archive.agent_reachable must be false — found '$($archive.agent_reachable)'."
    }

    # every-team-has-a-department
    $deptCodes = @($Config.scopes | Where-Object { $_.type -eq 'department' } | ForEach-Object { $_.code })
    foreach ($scope in ($Config.scopes | Where-Object { $_.type -eq 'team' })) {
        if ($deptCodes -notcontains $scope.dept_code) {
            $failures += "Team '$($scope.code)' references dept_code '$($scope.dept_code)', which has no matching department scope."
        }
    }

    # single-content-type-definition (no duplicate keys)
    $ctKeys = @($Config.content_types | ForEach-Object { $_.key })
    $dupeCtKeys = $ctKeys | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }
    foreach ($dupe in $dupeCtKeys) {
        $failures += "content_types key '$dupe' is defined more than once."
    }

    # scope codes unique within their addressing namespace
    $orgAndDept = @($Config.scopes | Where-Object { $_.type -in @('org', 'department') } | ForEach-Object { $_.code })
    $dupeScope = $orgAndDept | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }
    foreach ($dupe in $dupeScope) {
        $failures += "Org/department code '$dupe' is not unique."
    }
    foreach ($deptGroup in ($Config.scopes | Where-Object { $_.type -eq 'team' } | Group-Object dept_code)) {
        $dupeTeam = $deptGroup.Group | ForEach-Object { $_.code } | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }
        foreach ($dupe in $dupeTeam) {
            $failures += "Team code '$dupe' is not unique within department '$($deptGroup.Name)'."
        }
    }

    return $failures
}

function Get-KbScopePath {
    <# Scope addressing segment used in group names, e.g. 'dept-fin', 'team-fin-ap'. #>
    param([Parameter(Mandatory)]$Scope)
    switch ($Scope.type) {
        'org'        { return 'org' }
        'department' { return "dept-$($Scope.code)" }
        'team'       { return "team-$($Scope.dept_code)-$($Scope.code)" }
        default      { throw "Unknown scope type '$($Scope.type)' for scope '$($Scope.code)'." }
    }
}

function Get-KbSitePath {
    <# Tenant-relative site path, e.g. '/sites/kb-dept-fin'. Environment-agnostic — no hostname. #>
    param(
        [Parameter(Mandatory)]$Scope,
        [Parameter(Mandatory)]$NamingTemplates
    )
    switch ($Scope.type) {
        'org'        { return $NamingTemplates.site_url_template.org }
        'department' { return $NamingTemplates.site_url_template.department -replace '\{code\}', $Scope.code }
        'team'       { return ($NamingTemplates.site_url_template.team -replace '\{dept_code\}', $Scope.dept_code) -replace '\{code\}', $Scope.code }
        default      { throw "Unknown scope type '$($Scope.type)' for scope '$($Scope.code)'." }
    }
}

function Get-KbExpectedGroupNames {
    <#
        The full set of Entra group names ia-config.yaml implies for
        every scope — the "what should exist" side of environment
        validation. Environment-agnostic: names don't vary by
        environment, only their resolved object IDs do (see
        entra_group_object_ids in each environments/<env>.yaml).
    #>
    param([Parameter(Mandatory)]$Config)

    $result = @()
    foreach ($scope in $Config.scopes) {
        $scopePath = Get-KbScopePath -Scope $scope
        foreach ($role in $Config.permission_roles.PSObject.Properties.Name) {
            $roleKey = $role -replace '_', '-'
            $result += [PSCustomObject]@{
                Name  = "grp-kb-$scopePath-$roleKey"
                Scope = $scope.code
                Role  = $role
            }
        }
    }
    return $result
}

function Get-KbExpectedSitePaths {
    <# The full set of tenant-relative site paths ia-config.yaml implies — one per scope. #>
    param([Parameter(Mandatory)]$Config)

    $result = @()
    foreach ($scope in $Config.scopes) {
        $result += [PSCustomObject]@{
            Path  = Get-KbSitePath -Scope $scope -NamingTemplates $Config.naming
            Scope = $scope.code
        }
    }
    return $result
}

function Get-KbEnvironmentOverlay {
    <#
        Loads an environment overlay (provisioning/environments/
        <Environment>.yaml) — the environment-specific coordinates
        (tenant hostname, Power Platform environment ID, Key Vault
        URI) plus the sparse resolved-object-ID cache
        (entra_group_object_ids / resolved_sites) that
        ia-config.yaml deliberately does not contain. See
        provisioning/environments/README.md.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment
    )

    if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
        throw "powershell-yaml module not installed. Run: Install-Module powershell-yaml -Scope CurrentUser"
    }
    Import-Module powershell-yaml -ErrorAction Stop

    $path = Join-Path $PSScriptRoot '..' 'environments' "$Environment.yaml"
    if (-not (Test-Path $path)) {
        throw "No environment overlay found for '$Environment' at $path"
    }

    $overlay = ConvertFrom-Yaml (Get-Content -Path $path -Raw)
    if ($overlay.environment -ne $Environment) {
        throw "Overlay file $path declares environment '$($overlay.environment)', expected '$Environment' — filename/content mismatch."
    }
    foreach ($required in @('tenant', 'power_platform', 'key_vault')) {
        if (-not $overlay.$required) {
            throw "Overlay $path is missing required section '$required'."
        }
    }
    if (-not $overlay.entra_group_object_ids) { $overlay.entra_group_object_ids = @{} }
    if (-not $overlay.resolved_sites) { $overlay.resolved_sites = @{} }
    return $overlay
}

function Save-KbEnvironmentOverlay {
    <# Writes a (mutated) overlay object back to its YAML file — used after recording newly-resolved object IDs. #>
    param(
        [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
        [Parameter(Mandatory)]$Overlay
    )
    Import-Module powershell-yaml -ErrorAction Stop
    $path = Join-Path $PSScriptRoot '..' 'environments' "$Environment.yaml"
    ConvertTo-Yaml $Overlay | Set-Content -Path $path -Encoding utf8
}

function Get-KbAbsoluteSiteUrl {
    <# Combines an environment-agnostic site path with an environment overlay's tenant hostname. #>
    param(
        [Parameter(Mandatory)][string]$SitePath,
        [Parameter(Mandatory)]$Overlay
    )
    return "https://$($Overlay.tenant.hostname)$SitePath"
}

function Test-KbEnvironmentReferences {
    <#
        The local (no-tenant-access) half of environment validation:
        cross-references what ia-config.yaml says should exist against
        what the environment overlay's resolved-ID caches claim
        exists. Does NOT call the live tenant — that's the caller's
        job (see provisioning/scripts/06-validate-environment.ps1),
        because a live Graph/PnP call needs an authenticated session
        this function has no business requiring just to do string/hash
        comparison.

        Returns @{ Errors = [...]; Warnings = [...] }. Errors mean
        "this script must fail loudly" (an expected group or site has
        no resolved ID at all — CLAUDE.md's own ask). Warnings are
        orphans: entries in the overlay that no longer correspond to
        anything in ia-config.yaml (e.g. a team was removed from
        scopes but its group ID is still cached) — worth surfacing,
        not necessarily a failure on their own.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Overlay
    )

    $errors = @()
    $warnings = @()

    $expectedGroups = Get-KbExpectedGroupNames -Config $Config
    $expectedGroupNames = @($expectedGroups | ForEach-Object { $_.Name })
    foreach ($g in $expectedGroups) {
        $resolved = $Overlay.entra_group_object_ids[$g.Name]
        if ([string]::IsNullOrWhiteSpace($resolved)) {
            $errors += "Group '$($g.Name)' (scope: $($g.Scope), role: $($g.Role)) has no resolved object ID in this environment — not yet provisioned, or provisioning failed silently."
        }
    }
    foreach ($cachedName in $Overlay.entra_group_object_ids.Keys) {
        if ($expectedGroupNames -notcontains $cachedName) {
            $warnings += "Group '$cachedName' has a cached object ID but is no longer referenced by ia-config.yaml — confirm it was deliberately deprovisioned, then remove this entry."
        }
    }

    $expectedSites = Get-KbExpectedSitePaths -Config $Config
    $expectedSitePaths = @($expectedSites | ForEach-Object { $_.Path })
    foreach ($s in $expectedSites) {
        $resolved = $Overlay.resolved_sites[$s.Path]
        if ([string]::IsNullOrWhiteSpace($resolved)) {
            $errors += "Site '$($s.Path)' (scope: $($s.Scope)) has no resolved site ID in this environment — not yet provisioned, or provisioning failed silently."
        }
    }
    foreach ($cachedPath in $Overlay.resolved_sites.Keys) {
        if ($expectedSitePaths -notcontains $cachedPath) {
            $warnings += "Site '$cachedPath' has a cached site ID but is no longer referenced by ia-config.yaml — confirm it was deliberately deprovisioned, then remove this entry."
        }
    }

    return @{ Errors = $errors; Warnings = $warnings }
}

function Test-KbGraphPermissionError {
    <#
        Best-effort classification of a Graph SDK exception as a
        permission/authorization failure vs. something else (bad
        request, throttling, transient network error). Matches on
        well-known Graph error codes/message substrings rather than a
        specific .NET exception type, since the exact exception shape
        has varied across Microsoft.Graph module versions — this is
        the pragmatic option, not a guaranteed one. Re-verify these
        patterns still match if you upgrade the module and this stops
        catching real permission errors.
    #>
    param([Parameter(Mandatory)]$ErrorRecord)

    $message = $ErrorRecord.Exception.Message
    $patterns = @(
        'Authorization_RequestDenied',
        'Insufficient privileges',
        'insufficient privileges',
        'Access is denied',
        'does not have sufficient privileges'
    )
    foreach ($p in $patterns) {
        if ($message -match [regex]::Escape($p)) { return $true }
    }
    return $false
}

function Assert-KbGraphScopes {
    <#
        Pre-flight permission check — run this BEFORE any write call
        (or before a read that would be misleading without the right
        scope) so a missing scope fails loudly and immediately,
        instead of silently partially-applying and failing confusingly
        partway through. Throws (doesn't return $false) so callers
        fail closed by default.

        Checks the CURRENT session's granted scopes (Get-MgContext),
        which is a necessary but not sufficient condition — a tenant
        could still block the operation for other reasons (conditional
        access, directory-level restrictions) even with the right
        scope consented. This catches the common case (wrong/missing
        consent) cheaply and early; it is not a substitute for the
        per-call PermissionDenied handling in New-KbEntraGroup /
        Sync-KbGroupMembers / Sync-KbGroupOwners, which is the backstop
        for everything this check can't see.

        Call once per distinct capability needed (e.g. once for
        group read/write, once for user lookup) with the set of
        scopes that would each individually satisfy that capability —
        simpler to reason about and test than one call expressing
        "(A or B) and (C or D)".
    #>
    param(
        [Parameter(Mandatory)][string[]]$AnyOf,
        [Parameter(Mandatory)][string]$Purpose
    )

    $context = Get-MgContext
    if (-not $context) {
        throw "No active Microsoft Graph session. Run Connect-MgGraph (see provisioning/scripts/00-connect.ps1) before running this script."
    }

    $granted = @($context.Scopes)
    $hasRequired = @($AnyOf | Where-Object { $granted -contains $_ }).Count -gt 0

    if (-not $hasRequired) {
        throw "Insufficient Microsoft Graph permissions for $Purpose`: this session holds [$($granted -join ', ')], but one of [$($AnyOf -join ', ')] is required. Reconnect with the right scope (or have an admin consent to it) before running this script."
    }
}

function Get-KbMembershipDiff {
    <#
        Pure set-diff between current and desired membership/ownership
        — no Graph calls, so it's trivially unit-testable on its own.
        Both parameters are arrays of comparable identifiers (Entra
        object IDs in practice) using the same identifier space.
    #>
    param(
        [string[]]$Current = @(),
        [string[]]$Desired = @()
    )
    $toAdd = @($Desired | Where-Object { $Current -notcontains $_ })
    $toRemove = @($Current | Where-Object { $Desired -notcontains $_ })
    return [PSCustomObject]@{ ToAdd = $toAdd; ToRemove = $toRemove }
}

function Get-KbAdminDeclaration {
    <#
        Loads the declarative admin list for an environment
        (provisioning/environments/<Environment>-admins.yaml) — the
        sole input to Assign-KbScopeAdmins / 07-assign-scope-
        admins.ps1. Keys are scope paths (Get-KbScopePath output);
        values are lists of UPNs. Full reconciliation source, not
        additive — see the file's own header comment.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment
    )

    if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
        throw "powershell-yaml module not installed. Run: Install-Module powershell-yaml -Scope CurrentUser"
    }
    Import-Module powershell-yaml -ErrorAction Stop

    $path = Join-Path $PSScriptRoot '..' 'environments' "$Environment-admins.yaml"
    if (-not (Test-Path $path)) {
        throw "No admin declaration found for '$Environment' at $path"
    }

    $decl = ConvertFrom-Yaml (Get-Content -Path $path -Raw)
    if ($decl.environment -ne $Environment) {
        throw "Admin declaration $path declares environment '$($decl.environment)', expected '$Environment' — filename/content mismatch."
    }
    if (-not $decl.scope_admins) { $decl.scope_admins = @{} }
    return $decl
}

function Resolve-KbUserId {
    <#
        Resolves a UPN to its Entra object ID. Throws on a not-found
        rather than returning $null — an unresolvable UPN in a
        declarative admin list is a data-entry error worth failing
        loudly on, not silently dropping (silently dropping it would
        mean someone believes they granted access that never actually
        applied).
    #>
    param([Parameter(Mandatory)][string]$UserPrincipalName)

    try {
        $user = Get-MgUser -UserId $UserPrincipalName -ErrorAction Stop
        return $user.Id
    } catch {
        throw "Could not resolve user '$UserPrincipalName': $($_.Exception.Message)"
    }
}

function Sync-KbGroupMembers {
    <#
        Reconciles a group's membership to exactly $DesiredUserIds
        (Entra object IDs) — idempotent: a second call with the same
        desired set makes zero write calls. Unlike ownership, Entra
        allows a group to have zero members, so no special-casing is
        needed for an empty desired set here (contrast Sync-
        KbGroupOwners).

        Never throws for a single user's add/remove failure — returns
        it in Errors instead, so one bad ID doesn't abort
        reconciliation for the rest of the group. The exact *ByRef
        cmdlet parameter shape (New-MgGroupMemberByRef /
        Remove-MgGroupMemberByRef) has varied across Microsoft.Graph
        SDK versions; verify against yours before trusting this
        against a real tenant — same caveat as everywhere else this
        repo calls Graph directly.
    #>
    param(
        [Parameter(Mandatory)][string]$GroupId,
        [Parameter(Mandatory)][string[]]$DesiredUserIds,
        [switch]$DryRun
    )

    $current = @(Get-MgGroupMember -GroupId $GroupId -All -ErrorAction Stop | ForEach-Object { $_.Id })
    $diff = Get-KbMembershipDiff -Current $current -Desired $DesiredUserIds

    $errors = @()
    if (-not $DryRun) {
        foreach ($userId in $diff.ToAdd) {
            try {
                New-MgGroupMemberByRef -GroupId $GroupId -BodyParameter @{ '@odata.id' = "https://graph.microsoft.com/v1.0/directoryObjects/$userId" } -ErrorAction Stop
            } catch {
                $errors += "Add member $userId to $GroupId failed: $($_.Exception.Message)"
            }
        }
        foreach ($userId in $diff.ToRemove) {
            try {
                Remove-MgGroupMemberByRef -GroupId $GroupId -DirectoryObjectId $userId -ErrorAction Stop
            } catch {
                $errors += "Remove member $userId from $GroupId failed: $($_.Exception.Message)"
            }
        }
    }

    return [PSCustomObject]@{ ToAdd = $diff.ToAdd; ToRemove = $diff.ToRemove; Errors = $errors }
}

function Sync-KbGroupOwners {
    <#
        Same reconciliation shape as Sync-KbGroupMembers, but for
        ownership, with one deliberate difference: Entra refuses to
        remove a group's last owner, and this function won't try. If
        removing everyone in the computed ToRemove set would leave
        zero owners (only possible when no new owners are being added
        in the same call), the removal phase is skipped entirely —
        existing owners are left in place — and a human-readable
        Warning explains why. Adds always happen before removals, so a
        call that both adds and removes never passes through a
        zero-owner instant.

        This matters most for a scope with no declared admins yet
        (desired = empty list), but the guard is general — it
        protects any caller, not just 07-assign-scope-admins.ps1's
        specific flow.
    #>
    param(
        [Parameter(Mandatory)][string]$GroupId,
        [Parameter(Mandatory)][string[]]$DesiredUserIds,
        [switch]$DryRun
    )

    $current = @(Get-MgGroupOwner -GroupId $GroupId -All -ErrorAction Stop | ForEach-Object { $_.Id })
    $diff = Get-KbMembershipDiff -Current $current -Desired $DesiredUserIds

    $toRemove = $diff.ToRemove
    $warning = $null
    $wouldRemain = @($current | Where-Object { $toRemove -notcontains $_ })
    if ($toRemove.Count -gt 0 -and $wouldRemain.Count -eq 0 -and $diff.ToAdd.Count -eq 0) {
        $warning = "Skipped owner removal: would leave zero owners, which Entra doesn't allow. Add at least one desired owner before the existing ones can be removed."
        $toRemove = @()
    }

    $errors = @()
    if (-not $DryRun) {
        foreach ($userId in $diff.ToAdd) {
            try {
                New-MgGroupOwnerByRef -GroupId $GroupId -BodyParameter @{ '@odata.id' = "https://graph.microsoft.com/v1.0/directoryObjects/$userId" } -ErrorAction Stop
            } catch {
                $errors += "Add owner $userId to $GroupId failed: $($_.Exception.Message)"
            }
        }
        foreach ($userId in $toRemove) {
            try {
                Remove-MgGroupOwnerByRef -GroupId $GroupId -DirectoryObjectId $userId -ErrorAction Stop
            } catch {
                $errors += "Remove owner $userId from $GroupId failed: $($_.Exception.Message)"
            }
        }
    }

    return [PSCustomObject]@{ ToAdd = $diff.ToAdd; ToRemove = $toRemove; Errors = $errors; Warning = $warning }
}

function New-KbEntraGroup {
    <#
        Idempotent create-or-confirm for a single Entra ID security
        group. Looks the group up by displayName first (Get-MgGroup);
        only calls New-MgGroup if nothing matches. If more than one
        group already has that displayName (Entra doesn't enforce
        uniqueness), returns Action = 'Ambiguous' rather than guessing
        which one is "the" group or creating a third.

        Does NOT reconcile properties on an existing group against
        what's expected (security-enabled, non-mail-enabled) —
        idempotency here means "create if missing," not "fix drift on
        what's already there." A group that exists with the right name
        but wrong settings won't be caught by this function.

        Requires an active Connect-MgGraph session with Group.Read.All
        (dry-run) or Group.ReadWrite.All (real run) — call
        Assert-KbGraphScopes once before looping over many groups
        rather than relying on this function to catch a missing scope
        on every single call.

        Returns a PSCustomObject: { Name; Action; ObjectId; Detail }
        where Action is one of AlreadyExists / WouldCreate / Created /
        Ambiguous / PermissionDenied / Failed. Never throws for a
        per-group failure — callers decide how to react (see
        provisioning/scripts/02-provision-entra-groups.ps1, which
        aborts the remaining loop on the first PermissionDenied but
        continues past a plain Failed).
    #>
    param(
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$MailNickname,
        [switch]$DryRun
    )

    $escaped = $DisplayName.Replace("'", "''")

    try {
        $existing = @(Get-MgGroup -Filter "displayName eq '$escaped'" -All -ErrorAction Stop)
    } catch {
        $isPermissionError = Test-KbGraphPermissionError -ErrorRecord $_
        return [PSCustomObject]@{
            Name     = $DisplayName
            Action   = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
            ObjectId = $null
            Detail   = "Lookup failed: $($_.Exception.Message)"
        }
    }

    if ($existing.Count -gt 1) {
        return [PSCustomObject]@{
            Name = $DisplayName; Action = 'Ambiguous'; ObjectId = $null
            Detail = "$($existing.Count) groups already exist with this display name — resolve manually (rename or delete the duplicate) before re-running."
        }
    }
    if ($existing.Count -eq 1) {
        return [PSCustomObject]@{
            Name = $DisplayName; Action = 'AlreadyExists'; ObjectId = $existing[0].Id; Detail = $null
        }
    }

    if ($DryRun) {
        return [PSCustomObject]@{
            Name = $DisplayName; Action = 'WouldCreate'; ObjectId = $null; Detail = $null
        }
    }

    try {
        $created = New-MgGroup -DisplayName $DisplayName -MailNickname $MailNickname -SecurityEnabled:$true -MailEnabled:$false -GroupTypes @() -ErrorAction Stop
        return [PSCustomObject]@{
            Name = $DisplayName; Action = 'Created'; ObjectId = $created.Id; Detail = $null
        }
    } catch {
        $isPermissionError = Test-KbGraphPermissionError -ErrorRecord $_
        return [PSCustomObject]@{
            Name     = $DisplayName
            Action   = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
            ObjectId = $null
            Detail   = $_.Exception.Message
        }
    }
}

function New-KbSharePointSite {
    <# NOT IMPLEMENTED — tenant-specific. Expected to wrap PnP.PowerShell's New-PnPSite. #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Title
    )
    throw "New-KbSharePointSite is a stub. Implement against PnP.PowerShell before use."
}

function New-KbSharePointLibrary {
    <# NOT IMPLEMENTED — tenant-specific. Expected to wrap PnP.PowerShell's New-PnPList + content-type association. #>
    param(
        [Parameter(Mandatory)][string]$SiteUrl,
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$ContentTypeKey
    )
    throw "New-KbSharePointLibrary is a stub. Implement against PnP.PowerShell before use."
}

function Register-KbKnowledgeSource {
    <#
        NOT IMPLEMENTED — deliberately. As of writing there isn't a
        confirmed, stable public cmdlet/API surface for registering a
        Copilot Studio knowledge source unattended; verify current
        capability (pac CLI, Power Platform API, or Studio UI-only)
        before building this out. This function exists as the single
        enforcement point for CLAUDE.md rule 3 (library-level URLs
        only, archive never registered) — whatever mechanism you wire
        in here MUST reject any library where agent_reachable is
        false, and MUST reject site-level URLs outright.
    #>
    param(
        [Parameter(Mandatory)][string]$LibraryUrl,
        [Parameter(Mandatory)][bool]$AgentReachable
    )
    if (-not $AgentReachable) {
        throw "Refusing to register '$LibraryUrl' as a knowledge source: agent_reachable is false for this library."
    }
    throw "Register-KbKnowledgeSource is a stub pending confirmation of the current Copilot Studio provisioning API. See docstring."
}

function Test-KbLiveGroupExists {
    <#
        The live-tenant half of environment validation for a single
        resolved group object ID: does it still exist? Returns $false
        on a clean not-found (404) rather than letting that propagate
        as an error — a deleted group is an expected, checkable state,
        not an exceptional one. Re-throws anything else (permission
        errors, throttling) rather than masking it as "doesn't exist,"
        since those aren't the same finding and 06-validate-
        environment.ps1 already has its own try/catch around this call
        to report the distinction.
    #>
    param([Parameter(Mandatory)][string]$ObjectId)

    try {
        Get-MgGroup -GroupId $ObjectId -ErrorAction Stop | Out-Null
        return $true
    } catch {
        if ($_.Exception.Message -match 'Request_ResourceNotFound' -or $_.Exception.Message -match 'does not exist' -or $_.Exception.Message -match '404') {
            return $false
        }
        throw
    }
}

function Test-KbLiveSiteExists {
    <# NOT IMPLEMENTED — the live-tenant half of environment validation for a single resolved site ID. Expected to wrap Get-PnPTenantSite or Graph's /sites/{id}. #>
    param([Parameter(Mandatory)][string]$SiteId)
    throw "Test-KbLiveSiteExists is a stub. Implement against PnP.PowerShell or Microsoft.Graph.Sites before use."
}

Export-ModuleMember -Function `
    Import-KbDotEnv, `
    Get-KbRequiredEnv, `
    Get-KbSecret, `
    Get-KbConfig, `
    Test-KbGovernanceRules, `
    Get-KbScopePath, `
    Get-KbSitePath, `
    Get-KbExpectedGroupNames, `
    Get-KbExpectedSitePaths, `
    Get-KbEnvironmentOverlay, `
    Save-KbEnvironmentOverlay, `
    Get-KbAbsoluteSiteUrl, `
    Test-KbEnvironmentReferences, `
    Test-KbGraphPermissionError, `
    Assert-KbGraphScopes, `
    Get-KbMembershipDiff, `
    Get-KbAdminDeclaration, `
    Resolve-KbUserId, `
    Sync-KbGroupMembers, `
    Sync-KbGroupOwners, `
    New-KbEntraGroup, `
    New-KbSharePointSite, `
    New-KbSharePointLibrary, `
    Register-KbKnowledgeSource, `
    Test-KbLiveGroupExists, `
    Test-KbLiveSiteExists

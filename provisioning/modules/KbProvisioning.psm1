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

    # file-type-allowlist-non-empty
    $exts = @($Config.file_type_policy.allowed_extensions)
    if ($exts.Count -eq 0) {
        $failures += "file_type_policy.allowed_extensions must not be empty."
    } else {
        foreach ($ext in $exts) {
            if ($ext -cne $ext.ToLowerInvariant()) {
                $failures += "file_type_policy.allowed_extensions entry '$ext' must be lowercase."
            }
        }
        $dupeExt = $exts | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }
        foreach ($dupe in $dupeExt) {
            $failures += "file_type_policy.allowed_extensions entry '$dupe' is listed more than once."
        }
    }

    # workflow-lists-have-fields
    foreach ($listName in @('submissions', 'history')) {
        $list = $Config.workflow_lists.$listName
        $fields = @($list.fields)
        if ($fields.Count -eq 0) {
            $failures += "workflow_lists.$listName.fields must not be empty."
        } else {
            $dupeFields = $fields | ForEach-Object { $_.key } | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }
            foreach ($dupe in $dupeFields) {
                $failures += "workflow_lists.$listName.fields key '$dupe' is listed more than once."
            }
        }
    }

    # workflow-policy-sla-sane
    $policy = $Config.workflow_policy
    if ($policy.admin_sla_reminder_at_days -ge $policy.admin_sla_days) {
        $failures += "workflow_policy.admin_sla_reminder_at_days ($($policy.admin_sla_reminder_at_days)) must be strictly less than admin_sla_days ($($policy.admin_sla_days))."
    }
    if ($policy.submitter_sla_reminder_at_days -ge $policy.submitter_correction_sla_days) {
        $failures += "workflow_policy.submitter_sla_reminder_at_days ($($policy.submitter_sla_reminder_at_days)) must be strictly less than submitter_correction_sla_days ($($policy.submitter_correction_sla_days))."
    }

    # audit-retention-outlives-content-retention
    $auditDays = $Config.workflow_lists.retention.delete_after_days
    $contentDays = $archive.retention.delete_after_days
    if ($auditDays -and $contentDays -and $auditDays -le $contentDays) {
        $failures += "workflow_lists.retention.delete_after_days ($auditDays) must be strictly greater than lifecycle_libraries.archive.retention.delete_after_days ($contentDays) — see ADR 0003."
    }

    # agent-preference-list-has-fields
    $langFields = @($Config.agent_preferences.language.fields)
    if ($langFields.Count -eq 0) {
        $failures += "agent_preferences.language.fields must not be empty."
    } else {
        $dupeLangFields = $langFields | ForEach-Object { $_.key } | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }
        foreach ($dupe in $dupeLangFields) {
            $failures += "agent_preferences.language.fields key '$dupe' is listed more than once."
        }
    }

    # contribution-followup-lists-have-fields
    foreach ($listKey in @('contribution_opt_outs', 'contribution_follow_ups')) {
        $cfFields = @($Config.agent_preferences.$listKey.fields)
        if ($cfFields.Count -eq 0) {
            $failures += "agent_preferences.$listKey.fields must not be empty."
        } else {
            $dupeCfFields = $cfFields | ForEach-Object { $_.key } | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }
            foreach ($dupe in $dupeCfFields) {
                $failures += "agent_preferences.$listKey.fields key '$dupe' is listed more than once."
            }
        }
    }

    # contribution-followup-policy-sane
    $cfPolicy = $Config.contribution_followup_policy
    if ($cfPolicy.ask_cooldown_days -le 0) {
        $failures += "contribution_followup_policy.ask_cooldown_days ($($cfPolicy.ask_cooldown_days)) must be a positive integer."
    }
    if ($cfPolicy.reminder_delay_days -le 0) {
        $failures += "contribution_followup_policy.reminder_delay_days ($($cfPolicy.reminder_delay_days)) must be a positive integer."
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

function ConvertTo-KbPascalCase {
    <#
        'approved_static' -> 'ApprovedStatic'. ia-config.yaml's
        lifecycle_libraries keys are snake_case (matching the rest of
        the file's key style), but docs/information-architecture/
        naming-conventions.md documents the library *internal
        (URL-safe) name* as PascalCase ('ApprovedStatic', not
        'approved_static') — this is the conversion that reconciles
        the two. Pure string function, no config/Graph/PnP dependency.
    #>
    param([Parameter(Mandatory)][string]$SnakeCase)

    ($SnakeCase -split '_' | ForEach-Object {
        if ($_.Length -gt 0) { $_.Substring(0, 1).ToUpper() + $_.Substring(1) } else { '' }
    }) -join ''
}

function Get-KbLibraryInternalName {
    <# The naming-conventions.md-documented internal/URL-safe name for a lifecycle_libraries entry, e.g. 'ApprovedStatic'. #>
    param([Parameter(Mandatory)]$Library)
    return ConvertTo-KbPascalCase -SnakeCase $Library.key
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

function Get-KbGroupIdForScope {
    <#
        Looks up an environment overlay's resolved object ID for
        grp-kb-<ScopePath>-<Role>. Throws if not yet resolved — same
        "missing beats wrong, but loud beats missing" posture as every
        other lookup against entra_group_object_ids in this repo.

        The canonical home for this lookup — originally written inside
        evaluation/scripts/lib/KbEvaluation.psm1 (as
        Get-KbEvalGroupIdForScope) before Get-KbScopeSiteConfigJson
        below needed the exact same thing from a plain provisioning
        script. Moved here rather than duplicated a second time or
        left with provisioning code depending on the evaluation
        module (the wrong direction — KbEvaluation.psm1 already
        imports this module, not the reverse). KbEvaluation.psm1 now
        calls this function directly instead of defining its own copy.
    #>
    param(
        [Parameter(Mandatory)]$Overlay,
        [Parameter(Mandatory)][string]$ScopePath,
        [Parameter(Mandatory)][ValidateSet('administrator', 'consumer')][string]$Role
    )
    $groupName = "grp-kb-$ScopePath-$Role"
    $groupId = $Overlay.entra_group_object_ids[$groupName]
    if (-not $groupId) {
        throw "No resolved object ID for '$groupName' in this environment's overlay -- has 02-provision-entra-groups.ps1 run yet?"
    }
    return $groupId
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

function Test-KbPermissionError {
    <#
        Best-effort classification of an exception as a
        permission/authorization failure vs. something else (bad
        request, throttling, transient network error) — shared by both
        Microsoft Graph calls (New-KbEntraGroup) and PnP/SPO calls
        (New-KbSharePointSite, New-KbSharePointLibrary), since both
        surface authorization failures as message text rather than a
        distinguishable exception type. Matches on well-known error
        code/message substrings rather than a specific .NET exception
        type — the exact exception shape has varied across both
        Microsoft.Graph and PnP.PowerShell module versions, so this is
        the pragmatic option, not a guaranteed one. Re-verify these
        patterns still match if you upgrade either module and this
        stops catching real permission errors.
    #>
    param([Parameter(Mandatory)]$ErrorRecord)

    $message = $ErrorRecord.Exception.Message
    $patterns = @(
        'Authorization_RequestDenied',
        'Insufficient privileges',
        'insufficient privileges',
        'Access is denied',
        'does not have sufficient privileges',
        'Access denied',
        '\(403\)',
        'Forbidden',
        'does not have permission'
    )
    foreach ($p in $patterns) {
        if ($message -match $p) { return $true }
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
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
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
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{
            Name     = $DisplayName
            Action   = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
            ObjectId = $null
            Detail   = $_.Exception.Message
        }
    }
}

function Connect-KbPnPAdmin {
    <#
        Connects to the SharePoint Admin Center for tenant-level site
        operations (create/existence-check) — cert-based app-only
        auth, credentials resolved from env vars + Key Vault (never a
        literal in this repo — CLAUDE.md rule 8). Returns a connection
        object; pass it explicitly via -Connection to every PnP cmdlet
        rather than relying on PnP's ambient "current connection"
        state, so a script juggling an admin connection and many
        per-site connections (see Connect-KbPnPSite) can't accidentally
        run a call against the wrong site.

        Requires KB_APP_CLIENT_ID (existing) and a new env var,
        KB_APP_CERT_THUMBPRINT — a certificate thumbprint, not a
        secret itself (the private key lives in the local machine/user
        certificate store, referenced by thumbprint only), so it's
        fine alongside the other non-secret identifiers in
        provisioning/config/.env.example.
    #>
    param([Parameter(Mandatory)]$Overlay)

    $clientId = Get-KbRequiredEnv -Name 'KB_APP_CLIENT_ID'
    $thumbprint = Get-KbRequiredEnv -Name 'KB_APP_CERT_THUMBPRINT'
    return Connect-PnPOnline -Url $Overlay.tenant.admin_url -ClientId $clientId -Tenant $Overlay.tenant.entra_tenant_id -Thumbprint $thumbprint -ReturnConnection -ErrorAction Stop
}

function Connect-KbPnPSite {
    <# Same auth as Connect-KbPnPAdmin, scoped to a single site — needed because library operations (New-PnPList, Get-PnPList) run against a specific site's context, not the admin center. #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)]$Overlay
    )

    $clientId = Get-KbRequiredEnv -Name 'KB_APP_CLIENT_ID'
    $thumbprint = Get-KbRequiredEnv -Name 'KB_APP_CERT_THUMBPRINT'
    return Connect-PnPOnline -Url $Url -ClientId $clientId -Tenant $Overlay.tenant.entra_tenant_id -Thumbprint $thumbprint -ReturnConnection -ErrorAction Stop
}

function New-KbSharePointSite {
    <#
        Idempotent create-or-confirm for a single SharePoint site,
        mirroring New-KbEntraGroup's contract. Looks the site up by
        URL first (Get-PnPTenantSite); URLs are unique by construction
        so there's no 'Ambiguous' case the way there was for Entra
        group display names.

        Deliberately creates a **Communication Site**
        (-Type CommunicationSite), not a Team Site — a Team Site
        provisions a Microsoft 365 Group (mailbox, Teams team, the
        works) as a side effect, which is exactly the kind of
        not-described-in-the-config object this script must not
        create. A Communication Site is a SharePoint site and nothing
        else.

        Requires an explicit -Connection (see Connect-KbPnPAdmin) —
        this function does not connect on your behalf, so a caller
        working through many sites reuses one admin connection rather
        than reconnecting per site (only library operations need a
        per-site connection — see New-KbSharePointLibrary).

        -OwnerUpn is a bootstrap value only: SharePoint's tenant-level
        site creation API requires a single user UPN as the initial
        site collection administrator, which is in tension with this
        project's group-only access model (CLAUDE.md rule 5). This is
        a known, unresolved gap — see the "Site ownership" note in
        provisioning/scripts/03-provision-sites-and-libraries.ps1's
        docstring — not something this function papers over.

        Returns a PSCustomObject: { Url; Action; SiteId; Detail } where
        Action is one of AlreadyExists / WouldCreate / Created /
        PermissionDenied / Failed.
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$OwnerUpn,
        [Parameter(Mandatory)]$Connection,
        [int]$TimeZoneId = 13,
        [switch]$DryRun
    )

    try {
        $existing = Get-PnPTenantSite -Url $Url -Connection $Connection -ErrorAction Stop
    } catch {
        if ($_.Exception.Message -notmatch 'does not exist|Cannot find|could not be found|404') {
            $isPermissionError = Test-KbPermissionError -ErrorRecord $_
            return [PSCustomObject]@{
                Url = $Url; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
                SiteId = $null; Detail = "Lookup failed: $($_.Exception.Message)"
            }
        }
        $existing = $null
    }

    if ($existing) {
        return [PSCustomObject]@{ Url = $Url; Action = 'AlreadyExists'; SiteId = $existing.SiteId; Detail = $null }
    }

    if ($DryRun) {
        return [PSCustomObject]@{ Url = $Url; Action = 'WouldCreate'; SiteId = $null; Detail = $null }
    }

    try {
        New-PnPTenantSite -Title $Title -Url $Url -Owner $OwnerUpn -Type CommunicationSite -TimeZone $TimeZoneId -Wait -Connection $Connection -ErrorAction Stop | Out-Null
        $created = Get-PnPTenantSite -Url $Url -Connection $Connection -ErrorAction Stop
        return [PSCustomObject]@{ Url = $Url; Action = 'Created'; SiteId = $created.SiteId; Detail = $null }
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{
            Url = $Url; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
            SiteId = $null; Detail = $_.Exception.Message
        }
    }
}

function New-KbSharePointLibrary {
    <#
        Idempotent create-or-confirm for a single document library
        within a site, mirroring New-KbEntraGroup's contract. Looks
        the library up by internal name first (Get-PnPList).

        Deliberately does NOT associate a content type. ia-config.yaml's
        lifecycle_libraries entries do reference a content_type key,
        but content types in this design are defined once and
        hub-syndicated (CLAUDE.md rule 6) — no content type hub
        provisioning exists yet anywhere in this repo. Wiring content
        types in here, before that hub exists, would mean either
        failing every call (the referenced content type isn't
        available to add) or silently creating a local, non-syndicated
        content type as a workaround — the latter is exactly the
        drift-prone pattern rule 6 exists to prevent. Content type
        association belongs in a later script once hub provisioning
        exists, not bolted onto this one.

        Requires an explicit -Connection scoped to the TARGET SITE
        (see Connect-KbPnPSite), not the admin connection — library
        operations run against a specific site's context.

        -Template defaults to DocumentLibrary (the only thing this
        function created before workflow lists existed). Also used
        with -Template GenericList by 16-provision-workflow-lists.ps1
        for WorkflowSubmissions/WorkflowSubmissionHistory — those are
        process state for the approval flow, not documents, so a
        generic list is the correct PnP template, not a reuse-for-
        convenience shortcut. Same idempotent create-or-confirm
        contract either way.

        Returns a PSCustomObject: { InternalName; Action; ListId; Detail }
        where Action is one of AlreadyExists / WouldCreate / Created /
        PermissionDenied / Failed.
    #>
    param(
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)]$Connection,
        [string]$Template = 'DocumentLibrary',
        [switch]$DryRun
    )

    try {
        $existing = Get-PnPList -Identity $InternalName -Connection $Connection -ErrorAction Stop
    } catch {
        if ($_.Exception.Message -notmatch 'does not exist|Cannot find|could not be found|404') {
            $isPermissionError = Test-KbPermissionError -ErrorRecord $_
            return [PSCustomObject]@{
                InternalName = $InternalName; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
                ListId = $null; Detail = "Lookup failed: $($_.Exception.Message)"
            }
        }
        $existing = $null
    }

    if ($existing) {
        return [PSCustomObject]@{ InternalName = $InternalName; Action = 'AlreadyExists'; ListId = $existing.Id.ToString(); Detail = $null }
    }

    if ($DryRun) {
        return [PSCustomObject]@{ InternalName = $InternalName; Action = 'WouldCreate'; ListId = $null; Detail = $null }
    }

    try {
        $list = New-PnPList -Title $DisplayName -Url $InternalName -Template $Template -Connection $Connection -ErrorAction Stop
        return [PSCustomObject]@{ InternalName = $InternalName; Action = 'Created'; ListId = $list.Id.ToString(); Detail = $null }
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{
            InternalName = $InternalName; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
            ListId = $null; Detail = $_.Exception.Message
        }
    }
}

function Get-KbPnPFieldType {
    <#
        Maps an ia-config.yaml metadata_columns[].type value to the
        PnP.PowerShell New-PnPField -Type parameter value. Returns
        $null for ManagedMetadata — that type is not provisioned by
        New-KbSiteColumn (see its docstring for why).
    #>
    param([Parameter(Mandatory)][string]$ColumnType)

    switch ($ColumnType) {
        'Note'            { return 'Note' }
        'Text'            { return 'Text' }
        'DateTime'        { return 'DateTime' }
        'Choice'          { return 'Choice' }
        'PersonOrGroup'   { return 'User' }
        'YesNo'           { return 'Boolean' }
        'Number'          { return 'Number' }
        'ManagedMetadata' { return $null }
        default { throw "Unknown metadata_columns type '$ColumnType' — no PnP field type mapping defined for it." }
    }
}

function New-KbSiteColumn {
    <#
        Idempotent create-or-confirm for a single site column (field)
        at the Content Type Hub, mirroring New-KbEntraGroup's
        contract. Looks the field up by internal name first
        (Get-PnPField); the internal name is derived from the column's
        snake_case key via ConvertTo-KbPascalCase (e.g.
        'content_owner' -> 'ContentOwner'), same conversion used for
        library internal names.

        Returns Action = 'Unsupported' for a ManagedMetadata column
        without attempting anything, rather than failing or silently
        skipping without a trace — Managed Metadata fields require an
        existing Term Store term set (New-PnPTaxonomyField, a
        different cmdlet with a different prerequisite), which is a
        separate, not-yet-built piece of infrastructure. Callers
        (New-KbContentType) must treat 'Unsupported' the same as a
        failure for the purpose of "did this content type actually get
        every column it's supposed to have" — it did not.

        Requires an explicit -Connection to the Content Type Hub site.
        NEW-PNPFIELD'S EXACT PARAMETER SET (particularly -Choices for
        Choice fields and -Required) is the least-verified part of
        this repo's PnP surface — more version-sensitive than the
        site/library cmdlets in New-KbSharePointSite/Library. Verify
        against your installed PnP.PowerShell version before trusting
        this against a real tenant.
    #>
    param(
        [Parameter(Mandatory)]$Column,
        [Parameter(Mandatory)]$Connection,
        [switch]$DryRun
    )

    $internalName = ConvertTo-KbPascalCase -SnakeCase $Column.key
    $pnpType = Get-KbPnPFieldType -ColumnType $Column.type

    if (-not $pnpType) {
        return [PSCustomObject]@{
            Key = $Column.key; InternalName = $internalName; Action = 'Unsupported'
            Detail = "Column type '$($Column.type)' has no PnP field mapping (Managed Metadata needs a Term Store term set first — not yet built)."
        }
    }

    try {
        $existing = Get-PnPField -Identity $internalName -Connection $Connection -ErrorAction Stop
    } catch {
        if ($_.Exception.Message -notmatch 'does not exist|Cannot find|could not be found|404') {
            $isPermissionError = Test-KbPermissionError -ErrorRecord $_
            return [PSCustomObject]@{
                Key = $Column.key; InternalName = $internalName
                Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
                Detail = "Lookup failed: $($_.Exception.Message)"
            }
        }
        $existing = $null
    }

    if ($existing) {
        return [PSCustomObject]@{ Key = $Column.key; InternalName = $internalName; Action = 'AlreadyExists'; Detail = $null }
    }
    if ($DryRun) {
        return [PSCustomObject]@{ Key = $Column.key; InternalName = $internalName; Action = 'WouldCreate'; Detail = $null }
    }

    try {
        $params = @{
            DisplayName  = $Column.display_name
            InternalName = $internalName
            Type         = $pnpType
            Group        = 'Knowledge Base'
            Connection   = $Connection
            ErrorAction  = 'Stop'
        }
        if ($pnpType -eq 'Choice' -and $Column.choices) { $params['Choices'] = $Column.choices }
        if ($Column.required) { $params['Required'] = $true }

        New-PnPField @params | Out-Null
        return [PSCustomObject]@{ Key = $Column.key; InternalName = $internalName; Action = 'Created'; Detail = $null }
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{
            Key = $Column.key; InternalName = $internalName
            Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
            Detail = $_.Exception.Message
        }
    }
}

function New-KbListField {
    <#
        Idempotent create-or-confirm for a single LIST-SCOPED field
        (as opposed to New-KbSiteColumn's hub-syndicated SITE column).
        Used by 16-provision-workflow-lists.ps1 for WorkflowSubmissions/
        WorkflowSubmissionHistory's fields (ia-config.yaml's
        workflow_lists) — these are process state specific to those two
        lists, not governance metadata meant to be reused across
        content types (CLAUDE.md rule 6 / that section's own comment
        block), so they deliberately do NOT go through the Content
        Type Hub the way metadata_columns/content_types do. Mirrors
        New-KbSiteColumn's contract otherwise (same internal-name
        derivation, same Choices/Required handling, same Unsupported-
        for-ManagedMetadata behavior via Get-KbPnPFieldType), so the two
        functions can't quietly define "how do we turn a column config
        entry into a PnP field" two different ways.

        Requires an explicit -Connection to the TARGET SITE (not the
        hub) and -List (the internal name New-KbSharePointLibrary
        created, e.g. WorkflowSubmissions).

        Same unverified-parameter-set caveat as New-KbSiteColumn —
        New-PnPField's -List-scoped call shares the identical
        version-sensitivity risk.
    #>
    param(
        [Parameter(Mandatory)]$Column,
        [Parameter(Mandatory)][string]$List,
        [Parameter(Mandatory)]$Connection,
        [switch]$DryRun
    )

    $internalName = ConvertTo-KbPascalCase -SnakeCase $Column.key
    $pnpType = Get-KbPnPFieldType -ColumnType $Column.type

    if (-not $pnpType) {
        return [PSCustomObject]@{
            Key = $Column.key; InternalName = $internalName; Action = 'Unsupported'
            Detail = "Column type '$($Column.type)' has no PnP field mapping."
        }
    }

    try {
        $existing = Get-PnPField -List $List -Identity $internalName -Connection $Connection -ErrorAction Stop
    } catch {
        if ($_.Exception.Message -notmatch 'does not exist|Cannot find|could not be found|404') {
            $isPermissionError = Test-KbPermissionError -ErrorRecord $_
            return [PSCustomObject]@{
                Key = $Column.key; InternalName = $internalName
                Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
                Detail = "Lookup failed: $($_.Exception.Message)"
            }
        }
        $existing = $null
    }

    if ($existing) {
        return [PSCustomObject]@{ Key = $Column.key; InternalName = $internalName; Action = 'AlreadyExists'; Detail = $null }
    }
    if ($DryRun) {
        return [PSCustomObject]@{ Key = $Column.key; InternalName = $internalName; Action = 'WouldCreate'; Detail = $null }
    }

    try {
        $params = @{
            List         = $List
            DisplayName  = $Column.display_name
            InternalName = $internalName
            Type         = $pnpType
            Connection   = $Connection
            ErrorAction  = 'Stop'
        }
        if ($pnpType -eq 'Choice' -and $Column.choices) { $params['Choices'] = $Column.choices }
        if ($Column.required) { $params['Required'] = $true }

        New-PnPField @params | Out-Null
        return [PSCustomObject]@{ Key = $Column.key; InternalName = $internalName; Action = 'Created'; Detail = $null }
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{
            Key = $Column.key; InternalName = $internalName
            Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
            Detail = $_.Exception.Message
        }
    }
}

function New-KbContentType {
    <#
        Idempotent create-or-confirm for a single content type at the
        Content Type Hub, plus attaching every column it references in
        ia-config.yaml. $ColumnInternalNames maps column key -> the
        internal name New-KbSiteColumn produced for it (or is missing
        the key entirely if that column wasn't successfully
        provisioned) — a content type that's missing one of its
        columns is a partial, explicitly reported state
        (ColumnsFailed), never a silent success.

        Add-PnPFieldToContentType's idempotency isn't independently
        verified — this treats an "already"/"duplicate"/"exists"-
        flavored error from it as success (field already attached)
        rather than a failure, since re-running this function is
        expected to be a no-op on a second pass. Verify this pattern
        actually matches your installed PnP.PowerShell version's error
        text.

        Requires an explicit -Connection to the Content Type Hub site.
    #>
    param(
        [Parameter(Mandatory)]$ContentType,
        [Parameter(Mandatory)][hashtable]$ColumnInternalNames,
        [Parameter(Mandatory)]$Connection,
        [switch]$DryRun
    )

    try {
        $existing = Get-PnPContentType -Identity $ContentType.display_name -Connection $Connection -ErrorAction Stop
    } catch {
        if ($_.Exception.Message -notmatch 'does not exist|Cannot find|could not be found|404') {
            $isPermissionError = Test-KbPermissionError -ErrorRecord $_
            return [PSCustomObject]@{
                Key = $ContentType.key
                Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
                Detail = "Lookup failed: $($_.Exception.Message)"; ColumnsAttached = @(); ColumnsFailed = @()
            }
        }
        $existing = $null
    }

    if ($existing) {
        $ctAction = 'AlreadyExists'
    } elseif ($DryRun) {
        return [PSCustomObject]@{ Key = $ContentType.key; Action = 'WouldCreate'; Detail = $null; ColumnsAttached = @(); ColumnsFailed = @() }
    } else {
        try {
            $parent = Get-PnPContentType -Identity $ContentType.parent -Connection $Connection -ErrorAction Stop
            $existing = New-PnPContentType -Name $ContentType.display_name -Group 'Knowledge Base' -ParentContentType $parent -Connection $Connection -ErrorAction Stop
            $ctAction = 'Created'
        } catch {
            $isPermissionError = Test-KbPermissionError -ErrorRecord $_
            return [PSCustomObject]@{
                Key = $ContentType.key
                Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
                Detail = $_.Exception.Message; ColumnsAttached = @(); ColumnsFailed = @()
            }
        }
    }

    $columnsAttached = @()
    $columnsFailed = @()
    foreach ($colKey in $ContentType.columns) {
        $internalName = $ColumnInternalNames[$colKey]
        if (-not $internalName) {
            $columnsFailed += "$colKey (not successfully provisioned as a site column — see New-KbSiteColumn results)"
            continue
        }
        if ($DryRun) { continue }
        try {
            Add-PnPFieldToContentType -Field $internalName -ContentType $existing -Connection $Connection -ErrorAction Stop
            $columnsAttached += $colKey
        } catch {
            if ($_.Exception.Message -match 'already|duplicate|exists') {
                $columnsAttached += $colKey
            } else {
                $columnsFailed += "$colKey ($($_.Exception.Message))"
            }
        }
    }

    return [PSCustomObject]@{ Key = $ContentType.key; Action = $ctAction; Detail = $null; ColumnsAttached = $columnsAttached; ColumnsFailed = $columnsFailed }
}

function Test-KbContentTypeAvailable {
    <#
        Checks whether a hub-published content type has synced down to
        a given SITE yet. Content type syndication from the hub runs
        on a scheduled timer job, not synchronously — this is expected
        to return $false for a while (minutes to hours, tenant-
        dependent) after 09-provision-content-types.ps1 creates it at
        the hub. Callers must treat that as a normal, retryable state,
        not an error — see Add-KbContentTypeToLibrary's 'NotYetSynced'
        outcome.

        Requires an explicit -Connection scoped to the target SITE
        (not the hub).
    #>
    param(
        [Parameter(Mandatory)][string]$ContentTypeName,
        [Parameter(Mandatory)]$Connection
    )

    try {
        Get-PnPContentType -Identity $ContentTypeName -Connection $Connection -ErrorAction Stop | Out-Null
        return $true
    } catch {
        if ($_.Exception.Message -match 'does not exist|Cannot find|could not be found|404') {
            return $false
        }
        throw
    }
}

function Add-KbContentTypeToLibrary {
    <#
        Idempotent: associates an already-synced content type to a
        library. Enables content-type management on the library first
        if not already enabled. Deliberately does NOT remove the
        library's default "Document" content type — narrowing a
        library to only the KB content type wasn't asked for and could
        have side effects on any existing items; this only adds.

        Returns Action = 'NotYetSynced' (not a failure) if the content
        type hasn't propagated from the hub to this site yet — see
        Test-KbContentTypeAvailable.

        Requires an explicit -Connection scoped to the target SITE.
        Get-PnPList's -Includes parameter and the returned object's
        ContentTypes/ContentTypesEnabled properties are the least-
        verified part of this function — confirm they resolve as
        expected against your installed PnP.PowerShell version.
    #>
    param(
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)][string]$ContentTypeName,
        [Parameter(Mandatory)]$Connection,
        [switch]$DryRun
    )

    try {
        $list = Get-PnPList -Identity $InternalName -Includes ContentTypes, ContentTypesEnabled -Connection $Connection -ErrorAction Stop
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{
            Library = $InternalName
            Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
            Detail = "List lookup failed: $($_.Exception.Message)"
        }
    }

    $alreadyAttached = @($list.ContentTypes | Where-Object { $_.Name -eq $ContentTypeName })
    if ($alreadyAttached.Count -gt 0) {
        return [PSCustomObject]@{ Library = $InternalName; Action = 'AlreadyExists'; Detail = $null }
    }

    if (-not (Test-KbContentTypeAvailable -ContentTypeName $ContentTypeName -Connection $Connection)) {
        return [PSCustomObject]@{
            Library = $InternalName; Action = 'NotYetSynced'
            Detail = "Content type '$ContentTypeName' has not synced down from the hub to this site yet — syndication runs on a timer, retry later."
        }
    }

    if ($DryRun) {
        return [PSCustomObject]@{ Library = $InternalName; Action = 'WouldCreate'; Detail = $null }
    }

    try {
        if (-not $list.ContentTypesEnabled) {
            Set-PnPList -Identity $InternalName -EnableContentTypes $true -Connection $Connection -ErrorAction Stop
        }
        Add-PnPContentTypeToList -List $InternalName -ContentType $ContentTypeName -Connection $Connection -ErrorAction Stop
        return [PSCustomObject]@{ Library = $InternalName; Action = 'Created'; Detail = $null }
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{
            Library = $InternalName
            Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }
            Detail = $_.Exception.Message
        }
    }
}

function Get-KbExpectedLibraryPermissions {
    <#
        The expected set of {Role; PermissionLevel} pairs for a single
        lifecycle_libraries entry, derived from ia-config.yaml's
        permission_roles[].applies_to_libraries. Pure function, no
        Graph/PnP dependency. Both 11-assign-library-permissions.ps1
        (which grants this) and 12-verify-library-permissions.ps1
        (which checks it) call this SAME function via
        Resolve-KbExpectedPermissions, so neither script can drift
        from what the other considers correct — that shared-source
        guarantee is the whole point of a verification script.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Library
    )
    $expected = @()
    foreach ($roleName in $Config.permission_roles.PSObject.Properties.Name) {
        $role = $Config.permission_roles.$roleName
        if ($role.applies_to_libraries -contains $Library.key) {
            $expected += [PSCustomObject]@{ Role = $roleName; PermissionLevel = $role.sharepoint_permission_level }
        }
    }
    return $expected
}

function Get-KbExpectedSitePermissions {
    <#
        Site (web)-level expected {Role; PermissionLevel} pairs: any
        role whose applies_to_libraries covers EVERY lifecycle_libraries
        entry gets that permission level at the site level too, so it
        can navigate/manage the site itself, not just specific
        libraries. A role that only covers some libraries (e.g.
        consumer, which excludes pending_approval/archive) gets
        nothing at the site level — SharePoint grants it "Limited
        Access" automatically once it has unique permissions on a
        specific library below, without this script managing that
        state explicitly. Deliberately derived from applies_to_libraries
        rather than hardcoding a role name like 'administrator', so it
        doesn't silently stop working if roles are ever renamed again
        (see sharepoint-ia-design.md's Permissions model for the
        history of that happening once already).
    #>
    param([Parameter(Mandatory)]$Config)

    $allLibraryKeys = @($Config.lifecycle_libraries | ForEach-Object { $_.key })
    $expected = @()
    foreach ($roleName in $Config.permission_roles.PSObject.Properties.Name) {
        $role = $Config.permission_roles.$roleName
        $coversAll = @($allLibraryKeys | Where-Object { $role.applies_to_libraries -notcontains $_ }).Count -eq 0
        if ($coversAll) {
            $expected += [PSCustomObject]@{ Role = $roleName; PermissionLevel = $role.sharepoint_permission_level }
        }
    }
    return $expected
}

function Get-KbExpectedWorkflowListPermissions {
    <#
        Expected {Role; PermissionLevel} pairs for WorkflowSubmissions/
        WorkflowSubmissionHistory — hardcoded to administrator-only
        Full Control, unlike Get-KbExpectedLibraryPermissions which
        derives this from ia-config.yaml's applies_to_libraries.
        Deliberate, not a shortcut: there is exactly one role with any
        legitimate reason to see workflow state at all (rule 5 already
        restricts SharePoint access to Entra groups, and consumer's
        whole purpose is read access to APPROVED content — it has no
        role here), so a per-role config toggle would be a knob with
        only one valid setting. If a second role's access to workflow
        data is ever genuinely needed, that's the point to generalize
        this the way Get-KbExpectedLibraryPermissions already is, not
        before.

        Reused by both the (not-yet-written) grant path and any future
        verification script, same shared-source pattern as
        Get-KbExpectedLibraryPermissions/Get-KbPermissionDiff.
    #>
    param([Parameter(Mandatory)]$Config)

    $adminRole = $Config.permission_roles.administrator
    return @([PSCustomObject]@{ Role = 'administrator'; PermissionLevel = $adminRole.sharepoint_permission_level })
}

function Get-KbExpectedLanguagePreferenceListPermissions {
    <#
        Expected {Role; PermissionLevel} pairs for UserLanguagePreferences
        (ia-config.yaml's agent_preferences.language) — hardcoded to the
        ORG SCOPE's administrator group only, Full Control, same
        reasoning shape as Get-KbExpectedWorkflowListPermissions but a
        narrower population: this list is global (one list, sited in
        the org scope, not per-scope — see the language-preference
        design note), so even department/team administrators have no
        legitimate reason to browse another department's users'
        language choices. Only the org scope's administrator group
        gets access, never every scope's.
    #>
    param([Parameter(Mandatory)]$Config)

    $adminRole = $Config.permission_roles.administrator
    return @([PSCustomObject]@{ Role = 'administrator'; PermissionLevel = $adminRole.sharepoint_permission_level })
}

function Get-KbExpectedContributionFollowUpListPermissions {
    <#
        Expected {Role; PermissionLevel} pairs for BOTH
        ContributionOptOuts and ContributionFollowUps (ia-config.yaml's
        agent_preferences.contribution_opt_outs/contribution_follow_ups)
        — same org-scope-administrator-only, Full Control shape as
        Get-KbExpectedLanguagePreferenceListPermissions, and the same
        reasoning: both lists are global, sited in the org scope, and
        no department/team administrator has a legitimate reason to
        browse another department's users' opt-out status or the free
        text of their unanswered questions (ContributionFollowUps.
        question_text is user free text, same exposure-risk category
        as WorkflowSubmissionHistory.comment).

        One function for both lists, not two, since the expected
        permissions are identical — 20-provision-contribution-followup-
        store.ps1 calls this once per list, same shared-source pattern
        as every other Get-KbExpected*Permissions function.
    #>
    param([Parameter(Mandatory)]$Config)

    $adminRole = $Config.permission_roles.administrator
    return @([PSCustomObject]@{ Role = 'administrator'; PermissionLevel = $adminRole.sharepoint_permission_level })
}

function Get-KbPermissionDiff {
    <#
        Pure diff between a securable object's CURRENT role
        assignments (from Get-KbCurrentListRoleAssignments /
        Get-KbCurrentWebRoleAssignments) and its EXPECTED ones (from
        Resolve-KbExpectedPermissions). No Graph/PnP dependency —
        fully unit-testable, which matters because this is the exact
        comparison the whole "verify permissions match the config"
        requirement rests on.

        Returns:
          ToGrant     — {LoginName; PermissionLevel}[] missing entirely,
                        or present with the wrong permission level
                        (revoked and re-granted, not patched in place).
          ToRevoke    — {LoginName; Levels; Reason}[] present but not
                        expected at all, or present with an extra/wrong
                        level.
          UnexpectedIndividuals — current assignments whose
                        PrincipalType is 'User', always flagged
                        regardless of anything else — a direct
                        violation of CLAUDE.md rule 5 ("no SharePoint
                        permission is ever granted to an individual
                        user"), not just a config mismatch.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][array]$Current,
        [Parameter(Mandatory)][AllowEmptyCollection()][array]$Expected
    )

    $expectedByLogin = @{}
    foreach ($e in $Expected) { $expectedByLogin[$e.LoginName] = $e.PermissionLevel }

    $toGrant = @()
    $toRevoke = @()
    $unexpectedIndividuals = @()

    foreach ($c in $Current) {
        if ($c.PrincipalType -eq 'User') {
            $unexpectedIndividuals += $c
            continue
        }
        if (-not $expectedByLogin.ContainsKey($c.LoginName)) {
            $toRevoke += [PSCustomObject]@{ LoginName = $c.LoginName; Levels = $c.Levels; Reason = 'not expected on this object at all' }
            continue
        }
        $wantLevel = $expectedByLogin[$c.LoginName]
        if ($c.Levels.Count -ne 1 -or $c.Levels[0] -ne $wantLevel) {
            $toRevoke += [PSCustomObject]@{ LoginName = $c.LoginName; Levels = $c.Levels; Reason = "has [$($c.Levels -join ', ')], expected only [$wantLevel]" }
            $toGrant += [PSCustomObject]@{ LoginName = $c.LoginName; PermissionLevel = $wantLevel }
        }
    }

    $currentLogins = @($Current | ForEach-Object { $_.LoginName })
    foreach ($e in $Expected) {
        if ($currentLogins -notcontains $e.LoginName) {
            $toGrant += [PSCustomObject]@{ LoginName = $e.LoginName; PermissionLevel = $e.PermissionLevel }
        }
    }

    return [PSCustomObject]@{ ToGrant = $toGrant; ToRevoke = $toRevoke; UnexpectedIndividuals = $unexpectedIndividuals }
}

function Get-KbClaimsLoginName {
    <#
        Constructs the claims-encoded SharePoint login name for an
        Entra ID security group: "c:0t.c|tenant|<objectId>".

        THIS IS THE SINGLE LEAST-VERIFIED LINE IN THE WHOLE REPO.
        Claims encoding prefixes for Entra groups have more than one
        documented variant depending on claim/group type and tenant
        configuration — c:0t.c is the commonly cited prefix for Azure
        AD *security* groups specifically, but confirm this against a
        real test tenant (e.g. by granting a known group permissions
        through the SharePoint UI and inspecting its login name via
        Get-PnPUser) before trusting 11-assign-library-permissions.ps1
        against anything real. Everywhere this function's output is
        used for a WRITE (Confirm-KbSharePointPrincipal via
        -EnsurePrincipal), a wrong prefix fails loudly (the principal
        can't be resolved/created). Everywhere it's used for a
        read-only comparison (12-verify-library-permissions.ps1
        without -EnsurePrincipal), Resolve-KbExpectedPermissions tries
        a live Get-PnPUser lookup first specifically to reduce (not
        eliminate) the risk of a false drift report from a
        constructed-string mismatch — see its docstring.
    #>
    param([Parameter(Mandatory)][string]$EntraGroupObjectId)
    return "c:0t.c|tenant|$EntraGroupObjectId"
}

function Confirm-KbSharePointPrincipal {
    <# Ensures an Entra group is known to this site as a SharePoint principal (required before granting it permissions on some tenants) — looks it up first, creates it if not found. #>
    param(
        [Parameter(Mandatory)][string]$LoginName,
        [Parameter(Mandatory)]$Connection
    )
    try {
        return Get-PnPUser -Identity $LoginName -Connection $Connection -ErrorAction Stop
    } catch {
        return New-PnPUser -LoginName $LoginName -Connection $Connection -ErrorAction Stop
    }
}

function Resolve-KbExpectedPermissions {
    <#
        Resolves {Role; PermissionLevel} pairs (from
        Get-KbExpectedLibraryPermissions / Get-KbExpectedSitePermissions)
        into {LoginName; PermissionLevel} by looking up each role's
        Entra group object ID in the environment overlay and
        constructing/resolving its SharePoint login name. Shared by
        11 (assign, -EnsurePrincipal) and 12 (verify, no
        -EnsurePrincipal — read-only) so neither script computes
        "expected" differently.

        Without -EnsurePrincipal, this tries a read-only Get-PnPUser
        lookup to get the CANONICAL stored login name (SharePoint may
        normalize the constructed claims string slightly) before
        falling back to the raw constructed string. That fallback is a
        real, accepted residual risk for the verify path: if the group
        was never previously granted anything on this specific site,
        there's nothing to look up yet — but in that case it's also
        correctly absent from current role assignments, so the diff
        still correctly reports it as missing regardless of exact
        string form.

        Throws if a role's group has no resolved object ID in this
        environment's overlay — run 02-provision-entra-groups.ps1
        first.
    #>
    param(
        [Parameter(Mandatory)]$RolePermissions,
        [Parameter(Mandatory)][string]$ScopePath,
        [Parameter(Mandatory)]$Overlay,
        [Parameter(Mandatory)]$Connection,
        [switch]$EnsurePrincipal
    )

    $resolved = @()
    foreach ($rp in $RolePermissions) {
        $roleKey = $rp.Role -replace '_', '-'
        $groupName = "grp-kb-$ScopePath-$roleKey"
        $objectId = $Overlay.entra_group_object_ids[$groupName]
        if (-not $objectId) {
            throw "Group '$groupName' has no resolved object ID in this environment — run 02-provision-entra-groups.ps1 first."
        }
        $claimsLogin = Get-KbClaimsLoginName -EntraGroupObjectId $objectId

        if ($EnsurePrincipal) {
            $principal = Confirm-KbSharePointPrincipal -LoginName $claimsLogin -Connection $Connection
            $loginName = $principal.LoginName
        } else {
            try {
                $principal = Get-PnPUser -Identity $claimsLogin -Connection $Connection -ErrorAction Stop
                $loginName = $principal.LoginName
            } catch {
                $loginName = $claimsLogin
            }
        }

        $resolved += [PSCustomObject]@{ Role = $rp.Role; GroupName = $groupName; LoginName = $loginName; PermissionLevel = $rp.PermissionLevel }
    }
    return $resolved
}

function Get-KbCurrentListRoleAssignments {
    <#
        Reads back a library's CURRENT role assignments via CSOM
        property loading (Get-PnPProperty on RoleAssignments ->
        Member/RoleDefinitionBindings) — PnP.PowerShell has no single
        higher-level cmdlet that returns this shape directly. Filters
        out pure "Limited Access" entries (SharePoint-system-managed,
        auto-appearing wherever a principal has unique permissions
        somewhere below — not something this project ever grants
        directly, so surfacing it would just be noise).

        This CSOM traversal is the second-least-verified read path in
        this repo, after Get-KbClaimsLoginName — confirm the property
        names (RoleAssignments, Member, RoleDefinitionBindings,
        HasUniqueRoleAssignments) resolve as expected against your
        installed PnP.PowerShell version.
    #>
    param(
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)]$Connection
    )

    $list = Get-PnPList -Identity $InternalName -Includes HasUniqueRoleAssignments, RoleAssignments -Connection $Connection -ErrorAction Stop
    $assignments = @()
    foreach ($ra in $list.RoleAssignments) {
        Get-PnPProperty -ClientObject $ra -Property Member, RoleDefinitionBindings -Connection $Connection | Out-Null
        $levels = @($ra.RoleDefinitionBindings | Where-Object { $_.Name -ne 'Limited Access' } | ForEach-Object { $_.Name })
        if ($levels.Count -eq 0) { continue }
        $assignments += [PSCustomObject]@{
            LoginName = $ra.Member.LoginName; Title = $ra.Member.Title
            PrincipalType = $ra.Member.PrincipalType.ToString(); Levels = $levels
        }
    }
    return [PSCustomObject]@{ HasUniqueRoleAssignments = $list.HasUniqueRoleAssignments; Assignments = $assignments }
}

function Get-KbCurrentWebRoleAssignments {
    <# Same as Get-KbCurrentListRoleAssignments, for the site's root web instead of a list. A root web is never "inheriting" from anything (there's nothing above it), so there's no HasUniqueRoleAssignments concept to report here. #>
    param([Parameter(Mandatory)]$Connection)

    $web = Get-PnPWeb -Includes RoleAssignments -Connection $Connection -ErrorAction Stop
    $assignments = @()
    foreach ($ra in $web.RoleAssignments) {
        Get-PnPProperty -ClientObject $ra -Property Member, RoleDefinitionBindings -Connection $Connection | Out-Null
        $levels = @($ra.RoleDefinitionBindings | Where-Object { $_.Name -ne 'Limited Access' } | ForEach-Object { $_.Name })
        if ($levels.Count -eq 0) { continue }
        $assignments += [PSCustomObject]@{
            LoginName = $ra.Member.LoginName; Title = $ra.Member.Title
            PrincipalType = $ra.Member.PrincipalType.ToString(); Levels = $levels
        }
    }
    return $assignments
}

function Set-KbUniqueListPermissions {
    <#
        Idempotent: breaks role inheritance on a library if it isn't
        already broken (HasUniqueRoleAssignments = $false), clearing
        any copied/inherited assignments in the process
        (-CopyRoleAssignments:$false) so the library starts from a
        clean slate that Sync-KbListPermissions then populates
        explicitly — never left relying on whatever the site happened
        to have at the moment of breaking.
    #>
    param(
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)]$Connection,
        [switch]$DryRun
    )

    $current = Get-KbCurrentListRoleAssignments -InternalName $InternalName -Connection $Connection
    if ($current.HasUniqueRoleAssignments) {
        return [PSCustomObject]@{ Action = 'AlreadyUnique'; Detail = $null }
    }
    if ($DryRun) {
        return [PSCustomObject]@{ Action = 'WouldBreakInheritance'; Detail = $null }
    }
    try {
        Set-PnPList -Identity $InternalName -BreakRoleInheritance -CopyRoleAssignments:$false -ClearSubscopes:$true -Connection $Connection -ErrorAction Stop
        return [PSCustomObject]@{ Action = 'BrokeInheritance'; Detail = $null }
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{ Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }; Detail = $_.Exception.Message }
    }
}

function Sync-KbListPermissions {
    <#
        Breaks inheritance (if needed, via Set-KbUniqueListPermissions)
        then declaratively reconciles a library's role assignments to
        exactly $Expected — grants what's missing, revokes what
        shouldn't be there (including fixing a wrong permission level
        by revoking then re-granting, not patching in place). A full
        sync, not additive-only, matching the same posture as
        Sync-KbGroupMembers/Owners elsewhere in this module.

        Individual-user assignments found during the read-back
        (UnexpectedIndividuals in the diff) are reported but NOT
        auto-revoked by this function — removing a human's direct
        access automatically, with no review step, is a different risk
        profile than reconciling group-level grants, and CLAUDE.md
        rule 5 violations found this way deserve a look before
        anything acts on them. See 11-assign-library-permissions.ps1's
        docstring.
    #>
    param(
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Connection,
        [switch]$DryRun
    )

    $breakResult = Set-KbUniqueListPermissions -InternalName $InternalName -Connection $Connection -DryRun:$DryRun
    if ($breakResult.Action -in @('PermissionDenied', 'Failed')) {
        return [PSCustomObject]@{ BreakResult = $breakResult; Diff = $null; Errors = @($breakResult.Detail) }
    }

    $current = Get-KbCurrentListRoleAssignments -InternalName $InternalName -Connection $Connection
    $diff = Get-KbPermissionDiff -Current $current.Assignments -Expected $Expected

    $errors = @()
    if (-not $DryRun -and $breakResult.Action -ne 'WouldBreakInheritance') {
        foreach ($g in $diff.ToGrant) {
            try {
                Set-PnPListPermission -Identity $InternalName -User $g.LoginName -AddRole $g.PermissionLevel -Connection $Connection -ErrorAction Stop
            } catch {
                $errors += "Grant $($g.PermissionLevel) to $($g.LoginName) on $InternalName failed: $($_.Exception.Message)"
            }
        }
        foreach ($r in $diff.ToRevoke) {
            foreach ($level in $r.Levels) {
                try {
                    Set-PnPListPermission -Identity $InternalName -User $r.LoginName -RemoveRole $level -Connection $Connection -ErrorAction Stop
                } catch {
                    $errors += "Revoke $level from $($r.LoginName) on $InternalName failed: $($_.Exception.Message)"
                }
            }
        }
    }

    return [PSCustomObject]@{ BreakResult = $breakResult; Diff = $diff; Errors = $errors }
}

function Sync-KbWebPermissions {
    <# Same as Sync-KbListPermissions but for the site's root web — no break-inheritance step, a root web is already its own unique-permissions root. #>
    param(
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Connection,
        [switch]$DryRun
    )

    $current = Get-KbCurrentWebRoleAssignments -Connection $Connection
    $diff = Get-KbPermissionDiff -Current $current -Expected $Expected

    $errors = @()
    if (-not $DryRun) {
        foreach ($g in $diff.ToGrant) {
            try {
                Set-PnPWebPermission -User $g.LoginName -AddRole $g.PermissionLevel -Connection $Connection -ErrorAction Stop
            } catch {
                $errors += "Grant $($g.PermissionLevel) to $($g.LoginName) on site failed: $($_.Exception.Message)"
            }
        }
        foreach ($r in $diff.ToRevoke) {
            foreach ($level in $r.Levels) {
                try {
                    Set-PnPWebPermission -User $r.LoginName -RemoveRole $level -Connection $Connection -ErrorAction Stop
                } catch {
                    $errors += "Revoke $level from $($r.LoginName) on site failed: $($_.Exception.Message)"
                }
            }
        }
    }

    return [PSCustomObject]@{ Diff = $diff; Errors = $errors }
}

function Connect-KbCompliance {
    <#
        Connects to Security & Compliance PowerShell (Connect-IPPSSession,
        part of the ExchangeOnlineManagement module) for retention label
        / retention policy operations — a THIRD distinct module/auth
        surface in this repo, alongside Microsoft.Graph (Entra) and
        PnP.PowerShell (SharePoint). Cert-based app-only auth, reusing
        the same KB_APP_CLIENT_ID / KB_APP_CERT_THUMBPRINT env vars as
        the PnP connections — see CLAUDE.md rule 8; no credential
        material here, only identifiers.

        Requires the overlay's tenant.onmicrosoft_domain (the
        *.onmicrosoft.com form some Microsoft 365 admin APIs still
        want, distinct from entra_tenant_id).

        THIS MODULE FAMILY IS THE LEAST-VERIFIED SURFACE IN THIS REPO,
        more so than the PnP permission-granting work in
        Get-KbClaimsLoginName. Security & Compliance PowerShell's
        cmdlet set (New-ComplianceTag, New-RetentionCompliancePolicy,
        New-RetentionComplianceRule) is smaller, less commonly
        scripted against, and has had more parameter/behavior changes
        across tenant releases than Graph or PnP. Confirm every
        cmdlet call in this file's retention-label functions against
        the Purview compliance portal UI on a real test tenant before
        trusting 04-apply-archive-retention.ps1 or
        13-verify-archive-retention.ps1 against anything real — see
        docs/adr/0002-archive-deletion-mechanism.md's open items.
    #>
    param([Parameter(Mandatory)]$Overlay)

    $clientId = Get-KbRequiredEnv -Name 'KB_APP_CLIENT_ID'
    $thumbprint = Get-KbRequiredEnv -Name 'KB_APP_CERT_THUMBPRINT'
    if (-not $Overlay.tenant.onmicrosoft_domain) {
        throw "Overlay is missing tenant.onmicrosoft_domain, required for Connect-IPPSSession's -Organization parameter."
    }
    Connect-IPPSSession -AppId $clientId -CertificateThumbprint $thumbprint -Organization $Overlay.tenant.onmicrosoft_domain -ErrorAction Stop
}

function New-KbRetentionLabel {
    <#
        Idempotent create-or-confirm for a retention label (a
        "compliance tag" in the underlying cmdlet API). Used for BOTH
        of this repo's retention labels — archive content deletion
        (ADR 0002, delete_after_days 90, no reviewer) and audit-record
        retention (ADR 0003, delete_after_days 2190, WITH a reviewer)
        — via the same function, since the only real difference
        between them is duration and whether -DispositionReviewerEmail
        is supplied; duplicating this function per label would just be
        two copies of the same unverified cmdlet call.

        Duration comes from the caller (ia-config.yaml's
        lifecycle_libraries.archive.retention.delete_after_days or
        workflow_lists.retention.delete_after_days respectively), timer
        based on when the label was APPLIED — not item creation or
        last-modified date — matching both ADRs' decision on that
        point (they agree on the timer basis even though they disagree
        on duration and review).

        -DispositionReviewerEmail is optional. When supplied,
        New-ComplianceTag is called with -ReviewerEmail, which is this
        repo's best-faith understanding of how Security & Compliance
        PowerShell gates a label's deletion behind a human disposition
        review at the end of the retention period rather than deleting
        unattended — UNVERIFIED, same posture as -RetentionType below.
        When omitted, deletion is unattended (ADR 0002's archive
        content).

        -RetentionType's exact accepted value for "clock starts when
        applied" is the single least-certain parameter in this whole
        repo — written here as 'TaggedAgeInDays' based on best
        available knowledge of the Security & Compliance PowerShell
        API, but this is exactly the kind of detail that varies across
        module/tenant versions and needs direct confirmation (create
        one label by hand in the Purview portal with the settings the
        relevant ADR describes, then inspect it with Get-ComplianceTag
        to see what -RetentionType value — and, for a reviewer-gated
        label, what property actually reports the reviewer — it really
        reports).

        Returns a PSCustomObject: { Name; Action; Detail } where Action
        is one of AlreadyExists / WouldCreate / Created /
        PermissionDenied / Failed. AlreadyExists does NOT check that an
        existing tag's reviewer/duration still match what was asked
        for — same "create-or-confirm, not reconcile" posture as this
        function has always had; drift there is what the matching
        verify script (13/18) exists to catch.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][int]$RetentionDays,
        [string]$DispositionReviewerEmail,
        [switch]$DryRun
    )

    try {
        $existing = Get-ComplianceTag -Identity $Name -ErrorAction Stop
    } catch {
        if ($_.Exception.Message -notmatch 'does not exist|Cannot find|could not be found|404') {
            $isPermissionError = Test-KbPermissionError -ErrorRecord $_
            return [PSCustomObject]@{ Name = $Name; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }; Detail = "Lookup failed: $($_.Exception.Message)" }
        }
        $existing = $null
    }

    if ($existing) {
        return [PSCustomObject]@{ Name = $Name; Action = 'AlreadyExists'; Detail = $null }
    }
    if ($DryRun) {
        return [PSCustomObject]@{ Name = $Name; Action = 'WouldCreate'; Detail = $null }
    }

    try {
        $params = @{
            Name              = $Name
            RetentionAction   = 'Delete'
            RetentionDuration = $RetentionDays
            RetentionType     = 'TaggedAgeInDays'
            ErrorAction       = 'Stop'
        }
        if ($DispositionReviewerEmail) { $params['ReviewerEmail'] = $DispositionReviewerEmail }
        New-ComplianceTag @params | Out-Null
        return [PSCustomObject]@{ Name = $Name; Action = 'Created'; Detail = $null }
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{ Name = $Name; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }; Detail = $_.Exception.Message }
    }
}

function New-KbRetentionLabelPolicy {
    <#
        Idempotent create-or-confirm (and reconcile) for the policy
        that PUBLISHES a retention label to specific sites — a label
        that exists (New-KbRetentionLabel) but isn't published to a
        location can't be applied there yet. Scoped explicitly to
        $SiteUrls (our own site list) rather than tenant-wide "All"
        sites, consistent with this project's "don't create/affect
        anything not described in the config" discipline elsewhere.

        On a second run against an unchanged site list, this is a
        no-op (AlreadyCurrent). If new sites have been added since the
        last run (e.g. a new department/team scope), reconciles by
        adding just the missing ones (-AddSharePointLocation) rather
        than recreating the policy — the cmdlet name/parameter for
        this reconciliation step is UNVERIFIED, flagged same as
        everywhere else in this function family.

        Publishing does not take effect at a site immediately —
        propagation runs on a schedule, same characteristic as content
        type hub syndication (09/10-*.ps1). Test-KbLabelAvailableAtSite
        is how callers detect "not yet published" vs. a real failure.
    #>
    param(
        [Parameter(Mandatory)][string]$PolicyName,
        [Parameter(Mandatory)][string]$LabelName,
        [Parameter(Mandatory)][string[]]$SiteUrls,
        [switch]$DryRun
    )

    try {
        $existing = Get-RetentionCompliancePolicy -Identity $PolicyName -ErrorAction Stop
    } catch {
        if ($_.Exception.Message -notmatch 'does not exist|Cannot find|could not be found|404') {
            $isPermissionError = Test-KbPermissionError -ErrorRecord $_
            return [PSCustomObject]@{ Name = $PolicyName; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }; Detail = "Lookup failed: $($_.Exception.Message)"; SitesAdded = @() }
        }
        $existing = $null
    }

    if (-not $existing) {
        if ($DryRun) {
            return [PSCustomObject]@{ Name = $PolicyName; Action = 'WouldCreate'; Detail = $null; SitesAdded = @() }
        }
        try {
            New-RetentionCompliancePolicy -Name $PolicyName -SharePointLocation $SiteUrls -ErrorAction Stop | Out-Null
            New-RetentionComplianceRule -Policy $PolicyName -PublishComplianceTag $LabelName -ErrorAction Stop | Out-Null
            return [PSCustomObject]@{ Name = $PolicyName; Action = 'Created'; Detail = $null; SitesAdded = $SiteUrls }
        } catch {
            $isPermissionError = Test-KbPermissionError -ErrorRecord $_
            return [PSCustomObject]@{ Name = $PolicyName; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }; Detail = $_.Exception.Message; SitesAdded = @() }
        }
    }

    $currentSites = @($existing.SharePointLocation | ForEach-Object { $_.Name })
    $missingSites = @($SiteUrls | Where-Object { $currentSites -notcontains $_ })
    if ($missingSites.Count -eq 0) {
        return [PSCustomObject]@{ Name = $PolicyName; Action = 'AlreadyCurrent'; Detail = $null; SitesAdded = @() }
    }
    if ($DryRun) {
        return [PSCustomObject]@{ Name = $PolicyName; Action = 'WouldAddSites'; Detail = $null; SitesAdded = $missingSites }
    }
    try {
        Set-RetentionCompliancePolicy -Identity $PolicyName -AddSharePointLocation $missingSites -ErrorAction Stop | Out-Null
        return [PSCustomObject]@{ Name = $PolicyName; Action = 'SitesAdded'; Detail = $null; SitesAdded = $missingSites }
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{ Name = $PolicyName; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }; Detail = $_.Exception.Message; SitesAdded = @() }
    }
}

function Test-KbLabelAvailableAtSite {
    <# Checks whether a published retention label has propagated to a given site yet, via PnP. Mirrors Test-KbContentTypeAvailable's NotYetSynced pattern -- publishing runs on a schedule, not synchronously. #>
    param(
        [Parameter(Mandatory)][string]$LabelName,
        [Parameter(Mandatory)]$Connection
    )
    try {
        $available = Get-PnPAvailableRetentionLabel -Connection $Connection -ErrorAction Stop
        return @($available | Where-Object { $_.Name -eq $LabelName }).Count -gt 0
    } catch {
        return $false
    }
}

function Set-KbLibraryDefaultRetentionLabel {
    <#
        Idempotent: sets a published retention label as the DEFAULT
        label on a library, so every item landing there is auto-labeled
        on arrival with no user action — this is the "trigger:
        label_applied_on_arrival" from ia-config.yaml, implemented as
        a library default rather than a content-matching auto-apply
        policy (simpler, and exactly matches our actual requirement:
        "everything in this specific library," not "anything matching
        some condition").

        Returns Action = 'NotYetPublished' (not a failure) if the
        label hasn't propagated to this site yet — see
        Test-KbLabelAvailableAtSite. Set-PnPLabel's exact behavior
        when the label isn't yet available (whether it throws a
        catchable, recognizable error vs. something else) is itself
        part of the unverified surface here.
    #>
    param(
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)][string]$LabelName,
        [Parameter(Mandatory)]$Connection,
        [switch]$DryRun
    )

    try {
        $current = Get-PnPLabel -List $InternalName -Connection $Connection -ErrorAction Stop
    } catch {
        $current = $null
    }
    if ($current -and $current.TagName -eq $LabelName) {
        return [PSCustomObject]@{ Library = $InternalName; Action = 'AlreadyExists'; Detail = $null }
    }

    if (-not (Test-KbLabelAvailableAtSite -LabelName $LabelName -Connection $Connection)) {
        return [PSCustomObject]@{
            Library = $InternalName; Action = 'NotYetPublished'
            Detail = "Label '$LabelName' has not propagated to this site yet — publishing runs on a schedule, retry later."
        }
    }

    if ($DryRun) {
        return [PSCustomObject]@{ Library = $InternalName; Action = 'WouldCreate'; Detail = $null }
    }

    try {
        Set-PnPLabel -List $InternalName -Label $LabelName -Connection $Connection -ErrorAction Stop
        return [PSCustomObject]@{ Library = $InternalName; Action = 'Created'; Detail = $null }
    } catch {
        $isPermissionError = Test-KbPermissionError -ErrorRecord $_
        return [PSCustomObject]@{ Library = $InternalName; Action = if ($isPermissionError) { 'PermissionDenied' } else { 'Failed' }; Detail = $_.Exception.Message }
    }
}

function Get-KbLibraryRetentionLabelStatus {
    <#
        Read-only: reports the CURRENT default retention label on a
        library (or $null if none) plus, if a label is set, the
        underlying compliance tag's own configured retention action/
        duration/type/reviewer — proving not just "a label is present"
        but "the correct policy is actually what's in effect." Used by
        13-verify-archive-retention.ps1 and 18-verify-audit-
        retention.ps1; deliberately never called by either assign
        script, to keep the read-and-assert path fully independent of
        the write path's assumptions.

        ReviewerEmail is read from $tag.ReviewerEmail — this repo's
        best-faith guess at how Get-ComplianceTag surfaces disposition-
        review configuration, same unverified status as everything
        else New-KbRetentionLabel's docstring already flags. A blank/
        null ReviewerEmail is read as "disposition review is off,"
        which is the correct interpretation IF that guess is right.
    #>
    param(
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)]$Connection
    )

    $empty = [PSCustomObject]@{ LabelName = $null; RetentionAction = $null; RetentionDuration = $null; RetentionType = $null; ReviewerEmail = $null; Error = $null }

    try {
        $current = Get-PnPLabel -List $InternalName -Connection $Connection -ErrorAction Stop
    } catch {
        $empty.Error = $_.Exception.Message
        return $empty
    }
    if (-not $current -or -not $current.TagName) {
        return $empty
    }

    try {
        $tag = Get-ComplianceTag -Identity $current.TagName -ErrorAction Stop
        return [PSCustomObject]@{
            LabelName = $current.TagName; RetentionAction = $tag.RetentionAction
            RetentionDuration = $tag.RetentionDuration; RetentionType = $tag.RetentionType
            ReviewerEmail = $tag.ReviewerEmail; Error = $null
        }
    } catch {
        return [PSCustomObject]@{
            LabelName = $current.TagName; RetentionAction = $null; RetentionDuration = $null; RetentionType = $null
            ReviewerEmail = $null; Error = "Label set but its tag definition could not be read: $($_.Exception.Message)"
        }
    }
}

function ConvertFrom-KbHexSignature {
    <# Converts a hex string like "504B0304" to a byte[] -- shared by the magic-byte checks and their tests. #>
    param([Parameter(Mandatory)][string]$Hex)
    $bytes = New-Object byte[] ($Hex.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $bytes[$i] = [Convert]::ToByte($Hex.Substring($i * 2, 2), 16)
    }
    return $bytes
}

function Test-KbFileExtensionAllowed {
    <#
        Pure function: does a file name's extension appear in
        ia-config.yaml's file_type_policy.allowed_extensions? Case-
        insensitive, compares against the extension only (text after
        the last '.'), so "Notes.TXT" and "notes.txt" both pass and
        "notes.txt.exe" correctly fails (its extension is "exe", not
        "txt.exe" or "txt"). A file with no extension at all is never
        allowed -- there is no "no extension" entry in the allow-list.
    #>
    param(
        [Parameter(Mandatory)][string]$FileName,
        [Parameter(Mandatory)]$Config
    )
    $lastDot = $FileName.LastIndexOf('.')
    if ($lastDot -lt 0 -or $lastDot -eq $FileName.Length - 1) {
        return $false
    }
    $ext = $FileName.Substring($lastDot + 1).ToLowerInvariant()
    return @($Config.file_type_policy.allowed_extensions) -contains $ext
}

function Get-KbFileSignatureMatch {
    <#
        Pure function: checks the leading bytes of a file against
        ia-config.yaml's file_type_policy.magic_byte_denylist. Returns
        the FIRST matching denylist entry ({Label; SignatureHex}), or
        $null if none match.

        This is a DENYLIST of known binary container signatures, not
        an allowlist of "safe" content -- a $null result means "not a
        recognized binary container," not "confirmed well-formed plain
        text." See docs/requirements/file-type-restriction-design-
        note.md for what that gap means in practice.
    #>
    param(
        [Parameter(Mandatory)][byte[]]$Bytes,
        [Parameter(Mandatory)]$Config
    )
    foreach ($entry in @($Config.file_type_policy.magic_byte_denylist)) {
        $sig = ConvertFrom-KbHexSignature -Hex $entry.signature_hex
        if ($Bytes.Length -lt $sig.Length) { continue }
        $isMatch = $true
        for ($i = 0; $i -lt $sig.Length; $i++) {
            if ($Bytes[$i] -ne $sig[$i]) { $isMatch = $false; break }
        }
        if ($isMatch) {
            return [PSCustomObject]@{ Label = $entry.label; SignatureHex = $entry.signature_hex }
        }
    }
    return $null
}

function Test-KbFileConformant {
    <#
        Combines the extension check and the magic-byte check into a
        single pass/fail verdict for one file, with a human-readable
        reason for every failure found -- a file can fail both at once
        (e.g. a .docx renamed to .txt still trips the ZIP signature).
        $Bytes is optional and caller-supplied (pass @() to skip
        signature sniffing, e.g. when only a file name is known) --
        this function has no PnP dependency of its own and is fully
        unit-testable.
    #>
    param(
        [Parameter(Mandatory)][string]$FileName,
        [byte[]]$Bytes = @(),
        [Parameter(Mandatory)]$Config
    )
    $reasons = @()
    if (-not (Test-KbFileExtensionAllowed -FileName $FileName -Config $Config)) {
        $reasons += "extension not in allowed list [$($Config.file_type_policy.allowed_extensions -join ', ')]"
    }
    if ($Bytes.Count -gt 0) {
        $sigMatch = Get-KbFileSignatureMatch -Bytes $Bytes -Config $Config
        if ($sigMatch) {
            $reasons += "leading bytes match a denylisted binary signature: $($sigMatch.Label)"
        }
    }
    return [PSCustomObject]@{ FileName = $FileName; IsConformant = ($reasons.Count -eq 0); Reasons = $reasons }
}

function Get-KbLibraryFileTypeFindings {
    <#
        Read-only sweep of a single library's CURRENT items against
        file_type_policy: lists every file, reads its leading bytes,
        and returns a Test-KbFileConformant verdict per file.

        DETECTIVE, not preventive -- SharePoint Online has no native
        setting that stops a non-conforming file from landing in a
        library in the first place (see 14-verify-library-file-
        types.ps1's docstring). This function is what a periodic sweep
        calls to find files that already got in.

        Reads each file's full content via Get-PnPFile, then only
        inspects the first 16 bytes -- PnP.PowerShell has no ranged/
        partial-download cmdlet, so this is a real performance cost on
        a library with many large files, not just a style choice.
        Unverified against a real tenant, same posture as this repo's
        other PnP-calling glue -- see Get-KbClaimsLoginName's docstring
        for what "unverified" means here.
    #>
    param(
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)]$Config
    )

    $findings = @()
    $items = Get-PnPListItem -List $InternalName -PageSize 500 -Connection $Connection -ErrorAction Stop |
        Where-Object { $_.FileSystemObjectType -eq 'File' }

    foreach ($item in $items) {
        $fileRef = $item.FieldValues['FileRef']
        $fileLeafRef = $item.FieldValues['FileLeafRef']
        try {
            $stream = Get-PnPFile -Url $fileRef -AsMemoryStream -Connection $Connection -ErrorAction Stop
            $readLength = [Math]::Min(16, $stream.Length)
            $bytes = New-Object byte[] $readLength
            if ($readLength -gt 0) { [void]$stream.Read($bytes, 0, $readLength) }
        } catch {
            $findings += [PSCustomObject]@{ FileRef = $fileRef; FileName = $fileLeafRef; IsConformant = $false; Reasons = @("could not read file content to sniff: $($_.Exception.Message)") }
            continue
        }
        $verdict = Test-KbFileConformant -FileName $fileLeafRef -Bytes $bytes -Config $Config
        $findings += [PSCustomObject]@{ FileRef = $fileRef; FileName = $fileLeafRef; IsConformant = $verdict.IsConformant; Reasons = $verdict.Reasons }
    }
    return $findings
}

function Move-KbFileToQuarantine {
    <#
        Moves a single non-conformant file into a "_Rejected" subfolder
        within the SAME library, creating that folder if it doesn't
        exist yet. Deliberately a MOVE, not a delete -- reversible, and
        leaves a visible trail for a human to review, matching this
        repo's existing posture on destructive findings (compare
        11-assign-library-permissions.ps1's UnexpectedIndividuals
        handling: report, don't auto-remove). Only called by
        14-verify-library-file-types.ps1 when -Quarantine is explicitly
        passed; the script's default is report-only.
    #>
    param(
        [Parameter(Mandatory)][string]$FileRef,
        [Parameter(Mandatory)][string]$InternalName,
        [Parameter(Mandatory)]$Connection,
        [string]$QuarantineFolderName = '_Rejected'
    )

    $fileName = Split-Path -Path $FileRef -Leaf
    Resolve-PnPFolder -SiteRelativePath "$InternalName/$QuarantineFolderName" -Connection $Connection -ErrorAction Stop | Out-Null
    $destination = "$InternalName/$QuarantineFolderName/$fileName"
    Move-PnPFile -SourceUrl $FileRef -TargetUrl $destination -Connection $Connection -Force -ErrorAction Stop
    return [PSCustomObject]@{ FileRef = $FileRef; QuarantinedTo = $destination }
}

function Get-KbUnexpectedLibraries {
    <#
        Read-only: lists document libraries that are LIVE in a site
        but that ia-config.yaml's lifecycle_libraries does not
        describe -- e.g. someone created an extra library by hand,
        outside this project's "don't create anything not in the
        config" discipline (CLAUDE.md rule 7). Half of the drift
        picture 15-detect-drift.ps1 needs; the other half (an expected
        library that's MISSING) is already covered by New-
        KbSharePointLibrary's idempotent lookup and doesn't need a
        separate function here.

        Filters to BaseTemplate 101 (Document Library) and excludes a
        hardcoded list of libraries a Communication Site provisions
        automatically (Site Assets, Style Library, Form Templates,
        Site Pages, Preservation Hold Library) -- that exclusion list
        is a heuristic based on current Communication Site behavior,
        not something confirmed against a real tenant. A tenant with
        different default libraries (a different site template, a
        customized site script, a hub-inherited default) could still
        produce a false positive here. Unverified PnP surface, same
        posture as everything else in this file that reads live list
        metadata -- see Get-KbClaimsLoginName's docstring for what
        "unverified" means in this repo.
    #>
    param(
        [Parameter(Mandatory)][string[]]$ExpectedInternalNames,
        [Parameter(Mandatory)]$Connection
    )

    $knownSharePointDefaults = @('Site Assets', 'Style Library', 'Form Templates', 'Site Pages', 'Preservation Hold Library')

    $liveLibraries = @(Get-PnPList -Connection $Connection -ErrorAction Stop | Where-Object {
        $_.BaseTemplate -eq 101 -and -not $_.Hidden
    })

    return @($liveLibraries | Where-Object {
        ($ExpectedInternalNames -notcontains $_.Title) -and
        ($ExpectedInternalNames -notcontains $_.EntityTypeName) -and
        ($knownSharePointDefaults -notcontains $_.Title)
    } | ForEach-Object {
        [PSCustomObject]@{ Title = $_.Title; InternalName = $_.EntityTypeName; Id = $_.Id.ToString() }
    })
}

function Get-KbAdminMembershipDrift {
    <#
        Read-only, per-scope diff between provisioning/environments/
        <Environment>-admins.yaml's declared administrator UPNs and
        the LIVE administrator-group membership + consumer-group
        ownership in the tenant -- "has someone been added or removed
        outside 07-assign-scope-admins.ps1."

        Reuses Get-KbMembershipDiff -- the EXACT SAME pure diff
        function 07's Sync-KbGroupMembers/Sync-KbGroupOwners use to
        decide what to write -- so this function's notion of "matches"
        cannot quietly diverge from what 07 considers correct. Same
        shared-source guarantee 12 already has with 11 for permissions,
        applied here to admin membership.

        A scope whose administrator/consumer group isn't resolved yet
        in the overlay gets Status = 'GroupNotResolved' rather than
        being diffed against nothing -- that's a MissingGroup finding
        for the caller to report, not a membership-drift one; diffing
        an unresolved group against a declared list would misreport
        "everyone is missing" for a scope that hasn't been provisioned
        yet at all.

        Resolve-KbUserId throws on an unresolvable UPN (by design --
        see its own docstring); this function catches that per-UPN so
        one typo'd email in an admin declaration doesn't blank out the
        whole scope's expected set, and instead surfaces as its own
        entry in UnresolvableUpns.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
        [Parameter(Mandatory)]$Overlay
    )

    $declaration = Get-KbAdminDeclaration -Environment $Environment
    $results = @()

    foreach ($scope in $Config.scopes) {
        $scopePath = Get-KbScopePath -Scope $scope
        $adminGroupName = "grp-kb-$scopePath-administrator"
        $consumerGroupName = "grp-kb-$scopePath-consumer"
        $adminGroupId = $Overlay.entra_group_object_ids[$adminGroupName]
        $consumerGroupId = $Overlay.entra_group_object_ids[$consumerGroupName]

        if (-not $adminGroupId -or -not $consumerGroupId) {
            $results += [PSCustomObject]@{ Scope = $scopePath; Status = 'GroupNotResolved'; MemberDiff = $null; OwnerDiff = $null; UnresolvableUpns = @() }
            continue
        }

        $declaredUpns = @($declaration.scope_admins[$scopePath])
        $unresolvable = @()
        $declaredIds = @($declaredUpns | ForEach-Object {
            $upn = $_
            try { Resolve-KbUserId -UserPrincipalName $upn } catch { $unresolvable += $upn; $null }
        } | Where-Object { $_ })

        $currentMembers = @(Get-MgGroupMember -GroupId $adminGroupId -All -ErrorAction Stop | ForEach-Object { $_.Id })
        $currentOwners = @(Get-MgGroupOwner -GroupId $consumerGroupId -All -ErrorAction Stop | ForEach-Object { $_.Id })

        $memberDiff = Get-KbMembershipDiff -Current $currentMembers -Desired $declaredIds
        $ownerDiff = Get-KbMembershipDiff -Current $currentOwners -Desired $declaredIds

        $inSync = ($memberDiff.ToAdd.Count -eq 0 -and $memberDiff.ToRemove.Count -eq 0 -and $ownerDiff.ToAdd.Count -eq 0 -and $ownerDiff.ToRemove.Count -eq 0)
        $status = if ($inSync) { 'InSync' } else { 'Drift' }

        $results += [PSCustomObject]@{ Scope = $scopePath; Status = $status; MemberDiff = $memberDiff; OwnerDiff = $ownerDiff; UnresolvableUpns = $unresolvable }
    }

    return $results
}

function Get-KbScopeSiteConfigJson {
    <#
        Generates the array kb_ScopeSiteConfigJson needs —
        {scopePath, siteUrl, administratorGroupId} per scope — closing
        the Open Item flagged in power-platform/solutions/
        KnowledgeAssistant/README.md ("hand-maintained today... it
        should really be generated from ia-config.yaml + the matching
        environment overlay... everything this JSON needs already
        exists there, just not exported in this shape"). Every value
        this function needs (Get-KbScopePath, Get-KbAbsoluteSiteUrl,
        entra_group_object_ids) is already provisioned/generated by
        earlier scripts — this is pure composition, no new tenant
        calls.

        Fails loudly (throws) if any scope's administrator group ID
        isn't resolved yet in the overlay, rather than silently
        emitting a config with a missing/blank group ID that would
        make kb_SubmissionIntakeOrResubmit's Approvals routing fail
        opaquely at runtime instead of at generation time — same
        "missing beats wrong, but loud beats missing" posture as
        Get-KbGroupIdForScope, which this reuses.

        Returns an array of PSCustomObjects, NOT a JSON string —
        21-generate-scope-site-config.ps1 decides how to serialize
        and where to write it.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Overlay
    )

    $result = @()
    foreach ($scope in $Config.scopes) {
        $scopePath = Get-KbScopePath -Scope $scope
        $sitePath = Get-KbSitePath -Scope $scope -NamingTemplates $Config.naming
        $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $sitePath -Overlay $Overlay
        $adminGroupId = Get-KbGroupIdForScope -Overlay $Overlay -ScopePath $scopePath -Role administrator
        $result += [PSCustomObject]@{
            scopePath            = $scopePath
            siteUrl              = $siteUrl
            administratorGroupId = $adminGroupId
        }
    }
    return $result
}

function Get-KbKnowledgeSourcesToRegister {
    <#
        Pure selection logic for CLAUDE.md rule 3 / the
        library-scoped-registration-only governance rule: which
        (scope, library) pairs actually become Copilot Studio
        knowledge sources, and at what URL granularity. Deliberately
        factored out of 05-register-knowledge-sources.ps1 so the
        selection itself — not just Register-KbKnowledgeSource, which
        stays a stub pending a confirmed provisioning API — can be
        unit-tested without a live tenant. See
        KnowledgeSourceRegistration.Tests.ps1, which is the test that
        actually proves archive (and pending_approval) never appear in
        this list, rather than just trusting agent_reachable's
        declared value in ia-config.yaml.

        Defense in depth beyond Test-KbGovernanceRules's
        archive-never-reachable check: this function independently
        refuses to run at all if archive.agent_reachable is ever true,
        rather than silently reflecting whatever the config says. Rule
        2 says there's no override field for this on purpose — this is
        the second, redundant layer that assumes someone might add one
        anyway.

        Returns one object per (scope, library) pair where
        agent_reachable is true: ScopePath, LibraryKey, LibraryUrl.
        LibraryUrl is always "<siteUrl>/<libraryKey>" — never a
        site-level URL.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Overlay
    )

    $archiveLib = $Config.lifecycle_libraries | Where-Object { $_.key -eq 'archive' }
    if ($archiveLib -and $archiveLib.agent_reachable) {
        throw "Refusing to compute knowledge sources: lifecycle_libraries.archive.agent_reachable is true. Archive must never be an agent-reachable knowledge source (CLAUDE.md rule 2)."
    }

    $result = @()
    foreach ($s in (Get-KbExpectedSitePaths -Config $Config)) {
        $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $s.Path -Overlay $Overlay
        foreach ($lib in $Config.lifecycle_libraries) {
            if ($lib.agent_reachable) {
                $result += [PSCustomObject]@{
                    ScopePath  = $s.Path
                    LibraryKey = $lib.key
                    LibraryUrl = "$siteUrl/$($lib.key)"
                }
            }
        }
    }
    return $result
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
    <#
        The live-tenant half of environment validation for a single
        resolved site ID: does it still exist? Wraps Get-PnPTenantSite
        -Identity (SharePoint's SiteId GUID, as recorded in
        resolved_sites by New-KbSharePointSite/03-provision-sites-
        and-libraries.ps1). Returns $false on a clean not-found rather
        than propagating it — a deleted site is a checkable state, not
        an exceptional one. Re-throws anything else, matching
        Test-KbLiveGroupExists's contract exactly, so 06-validate-
        environment.ps1's existing try/catch handles both uniformly.

        Requires an explicit -Connection (see Connect-KbPnPAdmin) —
        site lookups by ID are a tenant-level (admin center)
        operation.
    #>
    param(
        [Parameter(Mandatory)][string]$SiteId,
        [Parameter(Mandatory)]$Connection
    )

    try {
        Get-PnPTenantSite -Identity $SiteId -Connection $Connection -ErrorAction Stop | Out-Null
        return $true
    } catch {
        if ($_.Exception.Message -match 'does not exist|Cannot find|could not be found|404') {
            return $false
        }
        throw
    }
}

Export-ModuleMember -Function `
    Import-KbDotEnv, `
    Get-KbRequiredEnv, `
    Get-KbSecret, `
    Get-KbConfig, `
    Test-KbGovernanceRules, `
    Get-KbScopePath, `
    Get-KbSitePath, `
    ConvertTo-KbPascalCase, `
    Get-KbLibraryInternalName, `
    Get-KbExpectedGroupNames, `
    Get-KbGroupIdForScope, `
    Get-KbExpectedSitePaths, `
    Get-KbEnvironmentOverlay, `
    Save-KbEnvironmentOverlay, `
    Get-KbAbsoluteSiteUrl, `
    Test-KbEnvironmentReferences, `
    Test-KbPermissionError, `
    Assert-KbGraphScopes, `
    Get-KbMembershipDiff, `
    Get-KbAdminDeclaration, `
    Resolve-KbUserId, `
    Sync-KbGroupMembers, `
    Sync-KbGroupOwners, `
    New-KbEntraGroup, `
    Connect-KbPnPAdmin, `
    Connect-KbPnPSite, `
    New-KbSharePointSite, `
    New-KbSharePointLibrary, `
    Get-KbPnPFieldType, `
    New-KbSiteColumn, `
    New-KbContentType, `
    Test-KbContentTypeAvailable, `
    Add-KbContentTypeToLibrary, `
    Get-KbExpectedLibraryPermissions, `
    Get-KbExpectedSitePermissions, `
    Get-KbPermissionDiff, `
    Get-KbClaimsLoginName, `
    Confirm-KbSharePointPrincipal, `
    Resolve-KbExpectedPermissions, `
    Get-KbCurrentListRoleAssignments, `
    Get-KbCurrentWebRoleAssignments, `
    Set-KbUniqueListPermissions, `
    Sync-KbListPermissions, `
    Sync-KbWebPermissions, `
    Connect-KbCompliance, `
    New-KbRetentionLabel, `
    New-KbRetentionLabelPolicy, `
    Test-KbLabelAvailableAtSite, `
    Set-KbLibraryDefaultRetentionLabel, `
    Get-KbLibraryRetentionLabelStatus, `
    Get-KbKnowledgeSourcesToRegister, `
    Register-KbKnowledgeSource, `
    Test-KbLiveGroupExists, `
    Test-KbLiveSiteExists, `
    ConvertFrom-KbHexSignature, `
    Test-KbFileExtensionAllowed, `
    Get-KbFileSignatureMatch, `
    Test-KbFileConformant, `
    Get-KbLibraryFileTypeFindings, `
    Move-KbFileToQuarantine, `
    Get-KbUnexpectedLibraries, `
    Get-KbAdminMembershipDrift, `
    New-KbListField, `
    Get-KbExpectedWorkflowListPermissions, `
    Get-KbExpectedLanguagePreferenceListPermissions, `
    Get-KbExpectedContributionFollowUpListPermissions, `
    Get-KbScopeSiteConfigJson

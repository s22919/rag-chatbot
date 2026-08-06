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

function New-KbEntraGroup {
    <#
        NOT IMPLEMENTED — tenant-specific. Verify the current
        Microsoft.Graph.Groups cmdlet surface (New-MgGroup and its
        parameter set for security-enabled, non-mail-enabled groups)
        against your installed module version before wiring this up;
        it has changed across module versions. Intentionally left
        unimplemented rather than shipping something unverified
        against a real directory.
    #>
    param(
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$MailNickname
    )
    throw "New-KbEntraGroup is a stub. Implement against your verified Microsoft.Graph.Groups module version before use."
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
        NOT IMPLEMENTED — the live-tenant half of environment
        validation for a single resolved group object ID. Expected to
        wrap Get-MgGroup -GroupId $ObjectId and return $false on a
        not-found rather than letting the error propagate uncaught.
        Verify against your installed Microsoft.Graph.Groups module
        version before wiring in — left as a stub rather than an
        unverified implementation, same reasoning as New-KbEntraGroup.
    #>
    param([Parameter(Mandatory)][string]$ObjectId)
    throw "Test-KbLiveGroupExists is a stub. Implement against your verified Microsoft.Graph.Groups module version before use."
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
    New-KbEntraGroup, `
    New-KbSharePointSite, `
    New-KbSharePointLibrary, `
    Register-KbKnowledgeSource, `
    Test-KbLiveGroupExists, `
    Test-KbLiveSiteExists

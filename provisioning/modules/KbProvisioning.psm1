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

Export-ModuleMember -Function `
    Import-KbDotEnv, `
    Get-KbRequiredEnv, `
    Get-KbSecret, `
    Get-KbConfig, `
    Test-KbGovernanceRules, `
    New-KbEntraGroup, `
    New-KbSharePointSite, `
    New-KbSharePointLibrary, `
    Register-KbKnowledgeSource

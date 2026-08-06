<#
    Creates the 4 Entra ID security groups (admins/contributors/
    readers/archive_readers) for every scope in ia-config.yaml,
    following the naming template in docs/information-architecture/
    naming-conventions.md. Idempotent by design intent — check for an
    existing group by name before creating, so this is safe to re-run
    after a scopes-list change.

    Requires -Environment so newly-created object IDs get recorded
    into the right overlay's entra_group_object_ids cache — see
    provisioning/environments/README.md. Run 06-validate-environment.ps1
    afterward to confirm everything expected actually got resolved.

    Depends on New-KbEntraGroup (provisioning/modules/
    KbProvisioning.psm1), which is currently a stub — see that
    module's docstring before running this for real.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

$config = Get-KbConfig
$failures = Test-KbGovernanceRules -Config $config
if ($failures.Count -gt 0) {
    throw "Refusing to provision: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details."
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$changed = $false

foreach ($g in (Get-KbExpectedGroupNames -Config $config)) {
    if ($overlay.entra_group_object_ids[$g.Name]) {
        Write-Host "Already resolved in '$Environment': $($g.Name) -> $($overlay.entra_group_object_ids[$g.Name])"
        continue
    }
    Write-Host "Would create Entra group: $($g.Name) (scope: $($g.Scope), role: $($g.Role))"
    # $newId = (New-KbEntraGroup -DisplayName $g.Name -MailNickname $g.Name).Id
    # $overlay.entra_group_object_ids[$g.Name] = $newId
    # $changed = $true
}

if ($changed) {
    Save-KbEnvironmentOverlay -Environment $Environment -Overlay $overlay
    Write-Host "Recorded newly-created group object IDs into provisioning/environments/$Environment.yaml"
} else {
    Write-Host "Dry-run complete (no groups actually created — New-KbEntraGroup is still a stub). Uncomment the block above once it's implemented against your verified Microsoft.Graph module version, then re-run to populate provisioning/environments/$Environment.yaml."
}

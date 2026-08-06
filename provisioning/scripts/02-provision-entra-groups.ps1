<#
    Creates the 4 Entra ID security groups (admins/contributors/
    readers/archive_readers) for every scope in ia-config.yaml,
    following the naming template in docs/information-architecture/
    naming-conventions.md. Idempotent by design intent — check for an
    existing group by name before creating, so this is safe to re-run
    after a scopes-list change.

    Depends on New-KbEntraGroup (provisioning/modules/
    KbProvisioning.psm1), which is currently a stub — see that
    module's docstring before running this for real.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

$config = Get-KbConfig
$failures = Test-KbGovernanceRules -Config $config
if ($failures.Count -gt 0) {
    throw "Refusing to provision: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details."
}

function Get-KbScopePath {
    param($Scope)
    switch ($Scope.type) {
        'org'        { return 'org' }
        'department' { return "dept-$($Scope.code)" }
        'team'       { return "team-$($Scope.dept_code)-$($Scope.code)" }
    }
}

foreach ($scope in $config.scopes) {
    $scopePath = Get-KbScopePath -Scope $scope
    foreach ($role in $config.permission_roles.PSObject.Properties.Name) {
        $roleKey = $role -replace '_', '-'
        $groupName = "grp-kb-$scopePath-$roleKey"
        Write-Host "Would create Entra group: $groupName (scope: $($scope.display_name), role: $role)"
        # New-KbEntraGroup -DisplayName $groupName -MailNickname $groupName
    }
}

Write-Host "Dry-run complete. Uncomment the New-KbEntraGroup call once that function is implemented against your verified Microsoft.Graph module version."

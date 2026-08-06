<#
    Pester tests for Test-KbGovernanceRules. Run with:
        Invoke-Pester provisioning/tests/ValidateConfig.Tests.ps1

    Requires the Pester module (Install-Module Pester -Scope
    CurrentUser) and powershell-yaml. No tenant access required.
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
}

Describe 'Test-KbGovernanceRules' {

    It 'passes against the real repo ia-config.yaml' {
        $config = Get-KbConfig
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -BeNullOrEmpty
    }

    It 'fails when archive.agent_reachable is true' {
        $config = Get-KbConfig
        ($config.lifecycle_libraries | Where-Object { $_.key -eq 'archive' }).agent_reachable = $true
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -Contain "lifecycle_libraries.archive.agent_reachable must be false — found 'True'."
    }

    It 'fails when a team references a nonexistent department' {
        $config = Get-KbConfig
        $config.scopes += [PSCustomObject]@{
            type         = 'team'
            code         = 'ghost'
            dept_code    = 'doesnotexist'
            display_name = 'Ghost Team'
        }
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -Contain "Team 'ghost' references dept_code 'doesnotexist', which has no matching department scope."
    }
}

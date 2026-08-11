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

    It 'fails when audit retention (workflow_lists.retention) would not outlive content retention (ADR 0003)' {
        $config = Get-KbConfig
        $archiveDays = ($config.lifecycle_libraries | Where-Object { $_.key -eq 'archive' }).retention.delete_after_days
        $config.workflow_lists.retention.delete_after_days = $archiveDays   # equal, not greater -- should fail
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -Contain "workflow_lists.retention.delete_after_days ($archiveDays) must be strictly greater than lifecycle_libraries.archive.retention.delete_after_days ($archiveDays) — see ADR 0003."
    }

    It 'fails when agent_preferences.language.fields is emptied out' {
        $config = Get-KbConfig
        $config.agent_preferences.language.fields = @()
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -Contain "agent_preferences.language.fields must not be empty."
    }

    It 'fails when an agent_preferences.language field key is duplicated' {
        $config = Get-KbConfig
        $dupe = $config.agent_preferences.language.fields[0]
        $config.agent_preferences.language.fields += $dupe
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -Contain "agent_preferences.language.fields key '$($dupe.key)' is listed more than once."
    }

    It 'fails when agent_preferences.contribution_follow_ups.fields is emptied out' {
        $config = Get-KbConfig
        $config.agent_preferences.contribution_follow_ups.fields = @()
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -Contain "agent_preferences.contribution_follow_ups.fields must not be empty."
    }

    It 'fails when an agent_preferences.contribution_opt_outs field key is duplicated' {
        $config = Get-KbConfig
        $dupe = $config.agent_preferences.contribution_opt_outs.fields[0]
        $config.agent_preferences.contribution_opt_outs.fields += $dupe
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -Contain "agent_preferences.contribution_opt_outs.fields key '$($dupe.key)' is listed more than once."
    }

    It 'fails when contribution_followup_policy.ask_cooldown_days is zero or negative' {
        $config = Get-KbConfig
        $config.contribution_followup_policy.ask_cooldown_days = 0
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -Contain "contribution_followup_policy.ask_cooldown_days (0) must be a positive integer."
    }

    It 'fails when contribution_followup_policy.reminder_delay_days is zero or negative' {
        $config = Get-KbConfig
        $config.contribution_followup_policy.reminder_delay_days = -1
        $failures = Test-KbGovernanceRules -Config $config
        $failures | Should -Contain "contribution_followup_policy.reminder_delay_days (-1) must be a positive integer."
    }
}

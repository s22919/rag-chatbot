<#
    Pester tests for the contribution follow-up store provisioning
    logic backing 20-provision-contribution-followup-store.ps1: the
    new Get-KbExpectedContributionFollowUpListPermissions function and
    ia-config.yaml's agent_preferences.contribution_opt_outs/
    contribution_follow_ups blocks. Reuses New-KbSharePointLibrary/
    New-KbListField as-is (already covered by
    WorkflowListProvisioning.Tests.ps1) rather than re-testing them
    here — same posture as LanguagePreferenceStore.Tests.ps1.

    NOTE: written carefully against documented Pester 5 Mock semantics
    but not executed in the environment this repo was scaffolded in
    (no PSGallery access there — see provisioning/README.md), EXCEPT
    for the config-shape assertions and Get-KbExpectedContributionFollowUpListPermissions
    itself, which were also verified by hand outside Pester (module
    loaded via an explicit UTF-8 scriptblock) against a hand-built
    config object — see that verification's notes in the commit this
    file shipped with. Run the rest before trusting 20 against a real
    tenant.

    Run with:
        Invoke-Pester provisioning/tests/ContributionFollowUpStore.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
    $script:Config = Get-KbConfig
}

Describe 'Get-KbExpectedContributionFollowUpListPermissions' {
    It 'returns administrator-only Full Control, and nothing for consumer' {
        $expected = Get-KbExpectedContributionFollowUpListPermissions -Config $script:Config
        $expected.Count | Should -Be 1
        $expected[0].Role | Should -Be 'administrator'
        $expected[0].PermissionLevel | Should -Be 'Full Control'
        $expected.Role | Should -Not -Contain 'consumer'
    }
}

Describe 'ia-config.yaml agent_preferences.contribution_opt_outs / contribution_follow_ups' {
    It 'are both sited in the org scope, not per-scope' {
        $script:Config.agent_preferences.contribution_opt_outs.site_scope | Should -Be 'org'
        $script:Config.agent_preferences.contribution_follow_ups.site_scope | Should -Be 'org'
    }

    It 'declares user_upn as Text on both lists -- exact-match filter key, same reasoning as agent_preferences.language' {
        foreach ($listKey in @('contribution_opt_outs', 'contribution_follow_ups')) {
            $userUpnField = $script:Config.agent_preferences.$listKey.fields | Where-Object { $_.key -eq 'user_upn' }
            $userUpnField | Should -Not -BeNullOrEmpty -Because "$listKey should declare a user_upn field"
            $userUpnField.type | Should -Be 'Text'
        }
    }

    It 'declares contribution_follow_ups.status as a Choice including Declined -- the cooldown-tracking status for a declined offer' {
        $statusField = $script:Config.agent_preferences.contribution_follow_ups.fields | Where-Object { $_.key -eq 'status' }
        $statusField.type | Should -Be 'Choice'
        $statusField.choices | Should -Contain 'Pending'
        $statusField.choices | Should -Contain 'Declined'
        $statusField.choices | Should -Contain 'Reminded'
        $statusField.choices | Should -Contain 'Fulfilled'
        $statusField.choices | Should -Contain 'Cancelled'
    }

    It 'requires requested_date but not remind_after_date -- Declined rows have no reminder scheduled' {
        $requestedDateField = $script:Config.agent_preferences.contribution_follow_ups.fields | Where-Object { $_.key -eq 'requested_date' }
        $remindAfterDateField = $script:Config.agent_preferences.contribution_follow_ups.fields | Where-Object { $_.key -eq 'remind_after_date' }
        $requestedDateField.required | Should -Be $true
        $remindAfterDateField.required | Should -Not -Be $true
    }

    It 'declares at least one field on each list with no duplicate keys' {
        foreach ($listKey in @('contribution_opt_outs', 'contribution_follow_ups')) {
            $keys = @($script:Config.agent_preferences.$listKey.fields | ForEach-Object { $_.key })
            $keys.Count | Should -BeGreaterThan 0
            ($keys | Select-Object -Unique).Count | Should -Be $keys.Count
        }
    }
}

Describe 'ia-config.yaml contribution_followup_policy' {
    It 'declares both cooldown/delay values as positive integers' {
        $script:Config.contribution_followup_policy.ask_cooldown_days | Should -BeGreaterThan 0
        $script:Config.contribution_followup_policy.reminder_delay_days | Should -BeGreaterThan 0
    }
}

# The contribution-followup-lists-have-fields and
# contribution-followup-policy-sane governance rules are tested in
# ValidateConfig.Tests.ps1, alongside every other rule in
# ia-config.yaml's governance_rules block, not duplicated here.

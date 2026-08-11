<#
    Pester tests for the language-preference store provisioning logic
    backing 19-provision-language-preference-store.ps1: the new
    Get-KbExpectedLanguagePreferenceListPermissions function and
    ia-config.yaml's agent_preferences.language block. Reuses
    New-KbSharePointLibrary/New-KbListField as-is (already covered by
    WorkflowListProvisioning.Tests.ps1) rather than re-testing them
    here.

    NOTE: written carefully against documented Pester 5 Mock semantics
    but not executed in the environment this repo was scaffolded in
    (no PSGallery access there — see provisioning/README.md). Run this
    before trusting 19 against a real tenant.

    Run with:
        Invoke-Pester provisioning/tests/LanguagePreferenceStore.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
    $script:Config = Get-KbConfig
}

Describe 'Get-KbExpectedLanguagePreferenceListPermissions' {
    It 'returns administrator-only Full Control, and nothing for consumer' {
        $expected = Get-KbExpectedLanguagePreferenceListPermissions -Config $script:Config
        $expected.Count | Should -Be 1
        $expected[0].Role | Should -Be 'administrator'
        $expected[0].PermissionLevel | Should -Be 'Full Control'
        $expected.Role | Should -Not -Contain 'consumer'
    }
}

Describe 'ia-config.yaml agent_preferences.language' {
    It 'is sited in the org scope, not a per-scope list' {
        $script:Config.agent_preferences.language.site_scope | Should -Be 'org'
    }

    It 'declares user_upn as Text, not PersonOrGroup -- exact-match filter key, see the design note' {
        $userUpnField = $script:Config.agent_preferences.language.fields | Where-Object { $_.key -eq 'user_upn' }
        $userUpnField | Should -Not -BeNullOrEmpty
        $userUpnField.type | Should -Be 'Text'
    }

    It 'declares preferred_language as a pl/en Choice, matching metadata_columns.language' {
        $langField = $script:Config.agent_preferences.language.fields | Where-Object { $_.key -eq 'preferred_language' }
        $langField.type | Should -Be 'Choice'
        $langField.choices | Should -Contain 'pl'
        $langField.choices | Should -Contain 'en'
    }

    It 'declares at least one field with no duplicate keys' {
        $keys = @($script:Config.agent_preferences.language.fields | ForEach-Object { $_.key })
        $keys.Count | Should -BeGreaterThan 0
        ($keys | Select-Object -Unique).Count | Should -Be $keys.Count
    }
}

# The agent-preference-list-has-fields governance rule itself is
# tested in ValidateConfig.Tests.ps1, alongside every other rule in
# ia-config.yaml's governance_rules block, not duplicated here.

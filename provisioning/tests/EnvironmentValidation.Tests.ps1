<#
    Pester tests for the environment-overlay model: Get-KbEnvironmentOverlay,
    Get-KbExpectedGroupNames/SitePaths, and Test-KbEnvironmentReferences.
    Run with:
        Invoke-Pester provisioning/tests/EnvironmentValidation.Tests.ps1

    No tenant access required — these exercise only the local
    cross-referencing logic, not the live Test-KbLiveGroupExists /
    Test-KbLiveSiteExists stubs.
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
    $script:Config = Get-KbConfig
}

Describe 'Get-KbEnvironmentOverlay' {

    It 'loads each of dev/test/prod without error' {
        foreach ($env in @('dev', 'test', 'prod')) {
            { Get-KbEnvironmentOverlay -Environment $env } | Should -Not -Throw
        }
    }

    It 'exposes the expected top-level sections' {
        $overlay = Get-KbEnvironmentOverlay -Environment 'dev'
        $overlay.tenant | Should -Not -BeNullOrEmpty
        $overlay.power_platform | Should -Not -BeNullOrEmpty
        $overlay.key_vault | Should -Not -BeNullOrEmpty
    }
}

Describe 'Get-KbExpectedGroupNames / Get-KbExpectedSitePaths' {

    It 'produces 2 groups and 1 site per scope (21 scopes -> 42 groups, 21 sites)' {
        $groups = Get-KbExpectedGroupNames -Config $script:Config
        $sites = Get-KbExpectedSitePaths -Config $script:Config
        $groups.Count | Should -Be ($script:Config.scopes.Count * 2)
        $sites.Count | Should -Be $script:Config.scopes.Count
    }

    It 'matches the naming convention for a known department scope' {
        $groups = Get-KbExpectedGroupNames -Config $script:Config
        $groups.Name | Should -Contain 'grp-kb-dept-fin-consumer'
        $groups.Name | Should -Contain 'grp-kb-dept-fin-administrator'
    }

    It 'matches the naming convention for a known team scope' {
        $sites = Get-KbExpectedSitePaths -Config $script:Config
        $sites.Path | Should -Contain '/sites/kb-team-fin-ap'
    }
}

Describe 'Test-KbEnvironmentReferences' {

    It 'reports every expected group/site as an error against a freshly-loaded (unresolved) overlay' {
        $overlay = Get-KbEnvironmentOverlay -Environment 'dev'
        $result = Test-KbEnvironmentReferences -Config $script:Config -Overlay $overlay
        $expectedGroupCount = (Get-KbExpectedGroupNames -Config $script:Config).Count
        $expectedSiteCount = (Get-KbExpectedSitePaths -Config $script:Config).Count
        $result.Errors.Count | Should -Be ($expectedGroupCount + $expectedSiteCount)
        $result.Warnings.Count | Should -Be 0
    }

    It 'reports zero errors once every expected group/site is resolved' {
        $overlay = Get-KbEnvironmentOverlay -Environment 'dev'
        foreach ($g in (Get-KbExpectedGroupNames -Config $script:Config)) {
            $overlay.entra_group_object_ids[$g.Name] = [guid]::NewGuid().ToString()
        }
        foreach ($s in (Get-KbExpectedSitePaths -Config $script:Config)) {
            $overlay.resolved_sites[$s.Path] = [guid]::NewGuid().ToString()
        }
        $result = Test-KbEnvironmentReferences -Config $script:Config -Overlay $overlay
        $result.Errors | Should -BeNullOrEmpty
    }

    It 'flags an orphaned group entry that ia-config.yaml no longer references' {
        $overlay = Get-KbEnvironmentOverlay -Environment 'dev'
        $overlay.entra_group_object_ids['grp-kb-team-doesnotexist-consumer'] = [guid]::NewGuid().ToString()
        $result = Test-KbEnvironmentReferences -Config $script:Config -Overlay $overlay
        $result.Warnings | Should -Contain "Group 'grp-kb-team-doesnotexist-consumer' has a cached object ID but is no longer referenced by ia-config.yaml — confirm it was deliberately deprovisioned, then remove this entry."
    }
}

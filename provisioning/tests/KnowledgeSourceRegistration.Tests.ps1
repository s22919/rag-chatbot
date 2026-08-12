<#
    Pester tests for Get-KbKnowledgeSourcesToRegister, the pure
    selection logic behind 05-register-knowledge-sources.ps1 and the
    library-scoped-registration-only / archive-never-reachable
    governance rules (CLAUDE.md rules 1-3).

    This file exists specifically because "archive is never registered
    as a knowledge source" had previously only ever been asserted by
    inspecting ia-config.yaml (Test-KbGovernanceRules's
    archive-never-reachable check, ValidateConfig.Tests.ps1) — a
    config-shape claim, not a claim about what the registration code
    actually produces. These tests instead run the real selection
    function and inspect its output, so a future change to the
    function's loop logic (e.g. an accidental `-ne $false` flipped to
    `-eq $false`, or a site-level URL slipping in) would fail a test
    even if ia-config.yaml itself stayed perfectly correct.

    NOTE: written against documented Pester 5 semantics but not
    executed in the environment this repo was scaffolded in (no
    PSGallery access, and Get-KbConfig needs powershell-yaml — see
    provisioning/README.md), EXCEPT for
    'refuses outright if archive.agent_reachable is tampered to true'
    and the URL-shape assertions, which were also verified by hand
    outside Pester (module loaded via an explicit UTF-8 scriptblock)
    against hand-built fake config objects, confirming both the throw
    and the non-throw paths actually execute as written. Run the rest
    before trusting 05 against a real tenant.

    Run with:
        Invoke-Pester provisioning/tests/KnowledgeSourceRegistration.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
    $script:Config = Get-KbConfig
    $script:Overlay = [PSCustomObject]@{
        tenant = [PSCustomObject]@{ hostname = 'contoso.sharepoint.com' }
    }
}

Describe 'Get-KbKnowledgeSourcesToRegister against real ia-config.yaml' {
    BeforeAll {
        $script:Result = Get-KbKnowledgeSourcesToRegister -Config $script:Config -Overlay $script:Overlay
    }

    It 'never includes the archive library, for any scope -- this is the test that proves it, not an assumption' {
        $script:Result | Where-Object { $_.LibraryKey -eq 'archive' } | Should -BeNullOrEmpty
    }

    It 'never includes the pending_approval library -- FR-8b, it is a metadata-lookup Action, not a knowledge source' {
        $script:Result | Where-Object { $_.LibraryKey -eq 'pending_approval' } | Should -BeNullOrEmpty
    }

    It 'includes exactly the libraries ia-config.yaml marks agent_reachable: true, per scope' {
        $expectedReachableKeys = @($script:Config.lifecycle_libraries | Where-Object { $_.agent_reachable } | ForEach-Object { $_.key } | Sort-Object)
        $expectedScopeCount = @($script:Config.scopes).Count

        $script:Result.Count | Should -Be ($expectedReachableKeys.Count * $expectedScopeCount)

        foreach ($scopeGroup in ($script:Result | Group-Object ScopePath)) {
            $actualKeys = @($scopeGroup.Group | ForEach-Object { $_.LibraryKey } | Sort-Object)
            $actualKeys | Should -Be $expectedReachableKeys
        }
    }

    It 'never returns a site-level URL -- every LibraryUrl ends in its own LibraryKey segment' {
        foreach ($entry in $script:Result) {
            $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $entry.ScopePath -Overlay $script:Overlay
            $entry.LibraryUrl | Should -Be "$siteUrl/$($entry.LibraryKey)"
            $entry.LibraryUrl | Should -Not -Be $siteUrl
        }
    }
}

Describe 'Get-KbKnowledgeSourcesToRegister defense-in-depth guard' {
    It 'refuses outright if archive.agent_reachable is tampered to true, even though ia-config.yaml has no field for this' {
        $tamperedConfig = [PSCustomObject]@{
            lifecycle_libraries = @(
                [PSCustomObject]@{ key = 'approved_static'; agent_reachable = $true }
                [PSCustomObject]@{ key = 'archive'; agent_reachable = $true }
            )
        }
        { Get-KbKnowledgeSourcesToRegister -Config $tamperedConfig -Overlay $script:Overlay } | Should -Throw
    }

    It 'does not throw when archive.agent_reachable is false, as ia-config.yaml actually declares it' {
        $sanConfig = [PSCustomObject]@{
            lifecycle_libraries = @(
                [PSCustomObject]@{ key = 'approved_static'; agent_reachable = $true }
                [PSCustomObject]@{ key = 'archive'; agent_reachable = $false }
            )
            scopes = @([PSCustomObject]@{ type = 'org'; code = 'org' })
            naming = [PSCustomObject]@{ site_url_template = [PSCustomObject]@{ org = '/sites/kb-org' } }
        }
        { Get-KbKnowledgeSourcesToRegister -Config $sanConfig -Overlay $script:Overlay } | Should -Not -Throw
    }
}

Describe 'Register-KbKnowledgeSource guard (existing, exercised here for completeness)' {
    It 'refuses to register a library where AgentReachable is false' {
        { Register-KbKnowledgeSource -LibraryUrl 'https://contoso.sharepoint.com/sites/kb-org/archive' -AgentReachable $false } |
            Should -Throw '*agent_reachable is false*'
    }
}

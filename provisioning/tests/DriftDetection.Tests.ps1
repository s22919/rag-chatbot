<#
    Pester tests for the two new functions 15-detect-drift.ps1 is built
    on: Get-KbUnexpectedLibraries (extra-library detection) and
    Get-KbAdminMembershipDrift (admin membership/ownership drift,
    reusing the exact same Get-KbMembershipDiff function 07's sync
    logic uses, so this can't quietly define "in sync" differently
    than 07 does).

    Both are PnP/Graph-calling glue, so this is mocked-cmdlet coverage
    for control flow, not a real-tenant verification — see
    Get-KbUnexpectedLibraries's and Get-KbAdminMembershipDrift's own
    docstrings for exactly what's unverified.

    NOTE: written against documented Pester 5 Mock semantics but not
    executed in the environment this repo was scaffolded in (no
    PSGallery access there — see provisioning/README.md).

    Run with:
        Invoke-Pester provisioning/tests/DriftDetection.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
}

Describe 'Get-KbUnexpectedLibraries' {
    It 'flags a document library not in the expected set' {
        Mock -CommandName Get-PnPList -MockWith {
            @(
                [PSCustomObject]@{ Title = 'ApprovedStatic'; EntityTypeName = 'ApprovedStatic'; BaseTemplate = 101; Hidden = $false; Id = [guid]::NewGuid() }
                [PSCustomObject]@{ Title = 'Someone Made This'; EntityTypeName = 'SomeoneMadeThis'; BaseTemplate = 101; Hidden = $false; Id = [guid]::NewGuid() }
            )
        }

        $result = Get-KbUnexpectedLibraries -ExpectedInternalNames @('ApprovedStatic', 'ApprovedDynamic', 'PendingApproval', 'Archive') -Connection 'fake-connection'

        $result.Count | Should -Be 1
        $result[0].Title | Should -Be 'Someone Made This'
    }

    It 'excludes known SharePoint default libraries' {
        Mock -CommandName Get-PnPList -MockWith {
            @([PSCustomObject]@{ Title = 'Site Assets'; EntityTypeName = 'SiteAssets'; BaseTemplate = 101; Hidden = $false; Id = [guid]::NewGuid() })
        }

        $result = Get-KbUnexpectedLibraries -ExpectedInternalNames @('ApprovedStatic') -Connection 'fake-connection'
        $result | Should -BeNullOrEmpty
    }

    It 'ignores non-document-library lists (BaseTemplate other than 101) and hidden lists' {
        Mock -CommandName Get-PnPList -MockWith {
            @(
                [PSCustomObject]@{ Title = 'Some Custom List'; EntityTypeName = 'SomeCustomList'; BaseTemplate = 100; Hidden = $false; Id = [guid]::NewGuid() }
                [PSCustomObject]@{ Title = 'Hidden Extra Library'; EntityTypeName = 'HiddenExtraLibrary'; BaseTemplate = 101; Hidden = $true; Id = [guid]::NewGuid() }
            )
        }

        $result = Get-KbUnexpectedLibraries -ExpectedInternalNames @('ApprovedStatic') -Connection 'fake-connection'
        $result | Should -BeNullOrEmpty
    }

    It 'returns nothing when live libraries exactly match the expected set' {
        Mock -CommandName Get-PnPList -MockWith {
            @([PSCustomObject]@{ Title = 'ApprovedStatic'; EntityTypeName = 'ApprovedStatic'; BaseTemplate = 101; Hidden = $false; Id = [guid]::NewGuid() })
        }

        Get-KbUnexpectedLibraries -ExpectedInternalNames @('ApprovedStatic') -Connection 'fake-connection' | Should -BeNullOrEmpty
    }
}

Describe 'Get-KbAdminMembershipDrift' {
    BeforeEach {
        $script:Config = [PSCustomObject]@{
            scopes = @(
                [PSCustomObject]@{ type = 'org'; code = 'org' }
                [PSCustomObject]@{ type = 'department'; code = 'fin' }
            )
        }
    }

    It 'reports GroupNotResolved for a scope with no resolved group IDs, without calling Graph for it' {
        Mock -CommandName Get-KbAdminDeclaration -MockWith { [PSCustomObject]@{ scope_admins = @{} } }
        Mock -CommandName Get-MgGroupMember -MockWith { throw 'should not be called for an unresolved scope' }

        $overlay = [PSCustomObject]@{ entra_group_object_ids = @{} }
        $result = Get-KbAdminMembershipDrift -Config $script:Config -Environment 'dev' -Overlay $overlay

        ($result | Where-Object Scope -eq 'org').Status | Should -Be 'GroupNotResolved'
        Should -Invoke -CommandName Get-MgGroupMember -Times 0
    }

    It 'reports InSync when live membership/ownership exactly matches the declaration' {
        Mock -CommandName Get-KbAdminDeclaration -MockWith {
            [PSCustomObject]@{ scope_admins = @{ 'org' = @('alice@contoso.com') } }
        }
        Mock -CommandName Get-MgUser -MockWith { [PSCustomObject]@{ Id = 'alice-id' } }
        Mock -CommandName Get-MgGroupMember -MockWith { @([PSCustomObject]@{ Id = 'alice-id' }) }
        Mock -CommandName Get-MgGroupOwner -MockWith { @([PSCustomObject]@{ Id = 'alice-id' }) }

        $overlay = [PSCustomObject]@{ entra_group_object_ids = @{ 'grp-kb-org-administrator' = 'admin-grp-id'; 'grp-kb-org-consumer' = 'consumer-grp-id' } }
        $result = Get-KbAdminMembershipDrift -Config ([PSCustomObject]@{ scopes = @([PSCustomObject]@{ type = 'org'; code = 'org' }) }) -Environment 'dev' -Overlay $overlay

        $result[0].Status | Should -Be 'InSync'
    }

    It 'reports Drift with the specific undeclared member when live membership has someone not in the declaration' {
        Mock -CommandName Get-KbAdminDeclaration -MockWith {
            [PSCustomObject]@{ scope_admins = @{ 'org' = @('alice@contoso.com') } }
        }
        Mock -CommandName Get-MgUser -MockWith { [PSCustomObject]@{ Id = 'alice-id' } }
        Mock -CommandName Get-MgGroupMember -MockWith { @([PSCustomObject]@{ Id = 'alice-id' }, [PSCustomObject]@{ Id = 'mystery-id' }) }
        Mock -CommandName Get-MgGroupOwner -MockWith { @([PSCustomObject]@{ Id = 'alice-id' }) }

        $overlay = [PSCustomObject]@{ entra_group_object_ids = @{ 'grp-kb-org-administrator' = 'admin-grp-id'; 'grp-kb-org-consumer' = 'consumer-grp-id' } }
        $result = Get-KbAdminMembershipDrift -Config ([PSCustomObject]@{ scopes = @([PSCustomObject]@{ type = 'org'; code = 'org' }) }) -Environment 'dev' -Overlay $overlay

        $result[0].Status | Should -Be 'Drift'
        $result[0].MemberDiff.ToRemove | Should -Contain 'mystery-id'
    }

    It 'surfaces an unresolvable UPN without blanking out the rest of the scope''s expected set' {
        Mock -CommandName Get-KbAdminDeclaration -MockWith {
            [PSCustomObject]@{ scope_admins = @{ 'org' = @('alice@contoso.com', 'typo@contoso.com') } }
        }
        Mock -CommandName Get-MgUser -MockWith {
            param($UserId)
            if ($UserId -eq 'typo@contoso.com') { throw 'not found' }
            [PSCustomObject]@{ Id = 'alice-id' }
        }
        Mock -CommandName Get-MgGroupMember -MockWith { @([PSCustomObject]@{ Id = 'alice-id' }) }
        Mock -CommandName Get-MgGroupOwner -MockWith { @([PSCustomObject]@{ Id = 'alice-id' }) }

        $overlay = [PSCustomObject]@{ entra_group_object_ids = @{ 'grp-kb-org-administrator' = 'admin-grp-id'; 'grp-kb-org-consumer' = 'consumer-grp-id' } }
        $result = Get-KbAdminMembershipDrift -Config ([PSCustomObject]@{ scopes = @([PSCustomObject]@{ type = 'org'; code = 'org' }) }) -Environment 'dev' -Overlay $overlay

        $result[0].UnresolvableUpns | Should -Contain 'typo@contoso.com'
        $result[0].Status | Should -Be 'InSync'   # alice alone still matches live state
    }
}

<#
    Pester tests for the site/library permission provisioning and
    verification logic. Priority order matches risk: the PURE
    functions (Get-KbExpectedLibraryPermissions,
    Get-KbExpectedSitePermissions, Get-KbPermissionDiff) get full
    coverage with no mocking needed, since they're the exact
    comparison "does this match ia-config.yaml" rests on — get these
    wrong and both 11 and 12 are wrong the same way, silently. The
    PnP-calling glue (Confirm-KbSharePointPrincipal,
    Set-KbUniqueListPermissions, Sync-KbListPermissions) gets
    mocked-cmdlet coverage for the reconciliation logic, but cannot
    verify the claims-login-name format or CSOM property names
    actually match your installed PnP.PowerShell version — see
    Get-KbClaimsLoginName's docstring.

    Run with:
        Invoke-Pester provisioning/tests/PermissionProvisioning.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
    $script:Config = Get-KbConfig
}

Describe 'Get-KbExpectedLibraryPermissions' {
    It 'gives approved_static both administrator (Full Control) and consumer (Read)' {
        $lib = $script:Config.lifecycle_libraries | Where-Object { $_.key -eq 'approved_static' }
        $expected = Get-KbExpectedLibraryPermissions -Config $script:Config -Library $lib
        ($expected | Where-Object Role -eq 'administrator').PermissionLevel | Should -Be 'Full Control'
        ($expected | Where-Object Role -eq 'consumer').PermissionLevel | Should -Be 'Read'
        $expected.Count | Should -Be 2
    }

    It 'gives pending_approval ONLY administrator -- consumer must never appear here' {
        $lib = $script:Config.lifecycle_libraries | Where-Object { $_.key -eq 'pending_approval' }
        $expected = Get-KbExpectedLibraryPermissions -Config $script:Config -Library $lib
        $expected.Role | Should -Be @('administrator')
        $expected.Role | Should -Not -Contain 'consumer'
    }

    It 'gives archive ONLY administrator -- consumer must never appear here either' {
        $lib = $script:Config.lifecycle_libraries | Where-Object { $_.key -eq 'archive' }
        $expected = Get-KbExpectedLibraryPermissions -Config $script:Config -Library $lib
        $expected.Role | Should -Be @('administrator')
    }
}

Describe 'Get-KbExpectedSitePermissions' {
    It 'includes administrator (covers all 4 libraries) and excludes consumer (covers only 2)' {
        $expected = Get-KbExpectedSitePermissions -Config $script:Config
        $expected.Role | Should -Contain 'administrator'
        $expected.Role | Should -Not -Contain 'consumer'
    }
}

Describe 'Get-KbPermissionDiff' {
    It 'grants everything expected when current is empty' {
        $expected = @([PSCustomObject]@{ LoginName = 'grp-a'; PermissionLevel = 'Read' })
        $diff = Get-KbPermissionDiff -Current @() -Expected $expected
        $diff.ToGrant.Count | Should -Be 1
        $diff.ToGrant[0].LoginName | Should -Be 'grp-a'
        $diff.ToRevoke | Should -BeNullOrEmpty
        $diff.UnexpectedIndividuals | Should -BeNullOrEmpty
    }

    It 'revokes a principal that is present but not expected at all' {
        $current = @([PSCustomObject]@{ LoginName = 'grp-x'; Title = 'Group X'; PrincipalType = 'SecurityGroup'; Levels = @('Edit') })
        $diff = Get-KbPermissionDiff -Current $current -Expected @()
        $diff.ToRevoke.Count | Should -Be 1
        $diff.ToRevoke[0].LoginName | Should -Be 'grp-x'
    }

    It 'is a no-op when current already exactly matches expected' {
        $current = @([PSCustomObject]@{ LoginName = 'grp-a'; Title = 'Group A'; PrincipalType = 'SecurityGroup'; Levels = @('Read') })
        $expected = @([PSCustomObject]@{ LoginName = 'grp-a'; PermissionLevel = 'Read' })
        $diff = Get-KbPermissionDiff -Current $current -Expected $expected
        $diff.ToGrant | Should -BeNullOrEmpty
        $diff.ToRevoke | Should -BeNullOrEmpty
    }

    It 'fixes a wrong permission level by revoking the wrong one and granting the right one' {
        $current = @([PSCustomObject]@{ LoginName = 'grp-a'; Title = 'Group A'; PrincipalType = 'SecurityGroup'; Levels = @('Edit') })
        $expected = @([PSCustomObject]@{ LoginName = 'grp-a'; PermissionLevel = 'Read' })
        $diff = Get-KbPermissionDiff -Current $current -Expected $expected
        $diff.ToRevoke.Count | Should -Be 1
        $diff.ToRevoke[0].Levels | Should -Contain 'Edit'
        $diff.ToGrant.Count | Should -Be 1
        $diff.ToGrant[0].PermissionLevel | Should -Be 'Read'
    }

    It 'ALWAYS flags an individual user, even one that happens to have the "right" permission level' {
        $current = @([PSCustomObject]@{ LoginName = 'i:0#.f|membership|alice@contoso.com'; Title = 'Alice'; PrincipalType = 'User'; Levels = @('Read') })
        $expected = @()
        $diff = Get-KbPermissionDiff -Current $current -Expected $expected
        $diff.UnexpectedIndividuals.Count | Should -Be 1
        $diff.UnexpectedIndividuals[0].Title | Should -Be 'Alice'
        # An individual is never folded into ToRevoke -- it's its own, more severe finding category.
        $diff.ToRevoke | Should -BeNullOrEmpty
    }
}

Describe 'Confirm-KbSharePointPrincipal' {
    It 'returns the existing principal without calling New-PnPUser when found' {
        Mock -CommandName Get-PnPUser -MockWith { [PSCustomObject]@{ LoginName = 'c:0t.c|tenant|abc' } }
        Mock -CommandName New-PnPUser -MockWith { throw 'should not have been called' }

        $result = Confirm-KbSharePointPrincipal -LoginName 'c:0t.c|tenant|abc' -Connection 'fake-connection'

        $result.LoginName | Should -Be 'c:0t.c|tenant|abc'
        Should -Invoke -CommandName New-PnPUser -Times 0
    }

    It 'creates the principal when not found' {
        Mock -CommandName Get-PnPUser -MockWith { throw 'User does not exist.' }
        Mock -CommandName New-PnPUser -MockWith { [PSCustomObject]@{ LoginName = 'c:0t.c|tenant|abc' } }

        $result = Confirm-KbSharePointPrincipal -LoginName 'c:0t.c|tenant|abc' -Connection 'fake-connection'

        $result.LoginName | Should -Be 'c:0t.c|tenant|abc'
        Should -Invoke -CommandName New-PnPUser -Times 1
    }
}

Describe 'Set-KbUniqueListPermissions' {
    It 'returns AlreadyUnique (and does not call Set-PnPList) when already broken' {
        Mock -CommandName Get-PnPList -MockWith { [PSCustomObject]@{ HasUniqueRoleAssignments = $true; RoleAssignments = @() } }
        Mock -CommandName Set-PnPList -MockWith { throw 'should not have been called' }

        $result = Set-KbUniqueListPermissions -InternalName 'PendingApproval' -Connection 'fake-connection'

        $result.Action | Should -Be 'AlreadyUnique'
        Should -Invoke -CommandName Set-PnPList -Times 0
    }

    It 'breaks inheritance when not already unique' {
        Mock -CommandName Get-PnPList -MockWith { [PSCustomObject]@{ HasUniqueRoleAssignments = $false; RoleAssignments = @() } }
        Mock -CommandName Set-PnPList -MockWith { }

        $result = Set-KbUniqueListPermissions -InternalName 'PendingApproval' -Connection 'fake-connection'

        $result.Action | Should -Be 'BrokeInheritance'
        Should -Invoke -CommandName Set-PnPList -Times 1 -ParameterFilter { $BreakRoleInheritance -eq $true }
    }

    It 'does not call Set-PnPList in dry-run even when inheritance is not yet broken' {
        Mock -CommandName Get-PnPList -MockWith { [PSCustomObject]@{ HasUniqueRoleAssignments = $false; RoleAssignments = @() } }
        Mock -CommandName Set-PnPList -MockWith { throw 'should not have been called' }

        $result = Set-KbUniqueListPermissions -InternalName 'PendingApproval' -Connection 'fake-connection' -DryRun

        $result.Action | Should -Be 'WouldBreakInheritance'
        Should -Invoke -CommandName Set-PnPList -Times 0
    }
}

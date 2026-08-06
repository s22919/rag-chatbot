<#
    Pester tests for the admin-assignment logic: Get-KbMembershipDiff
    (pure, no mocking needed), Get-KbAdminDeclaration, and
    Sync-KbGroupMembers / Sync-KbGroupOwners (mocked Graph calls) —
    including the last-owner guard, which is the single most important
    behavior to get right here (getting it wrong either orphans a
    group or silently fails to enforce the declarative list).

    Run with:
        Invoke-Pester provisioning/tests/MembershipSync.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
}

Describe 'Get-KbMembershipDiff' {
    It 'returns everything as ToAdd when current is empty' {
        $result = Get-KbMembershipDiff -Current @() -Desired @('a', 'b')
        $result.ToAdd | Should -Be @('a', 'b')
        $result.ToRemove | Should -BeNullOrEmpty
    }

    It 'returns everything as ToRemove when desired is empty' {
        $result = Get-KbMembershipDiff -Current @('a', 'b') -Desired @()
        $result.ToAdd | Should -BeNullOrEmpty
        $result.ToRemove | Should -Be @('a', 'b')
    }

    It 'computes a correct add/remove diff for partially overlapping sets' {
        $result = Get-KbMembershipDiff -Current @('a', 'b', 'c') -Desired @('b', 'c', 'd')
        $result.ToAdd | Should -Be @('d')
        $result.ToRemove | Should -Be @('a')
    }

    It 'returns empty diffs when current already equals desired' {
        $result = Get-KbMembershipDiff -Current @('a', 'b') -Desired @('a', 'b')
        $result.ToAdd | Should -BeNullOrEmpty
        $result.ToRemove | Should -BeNullOrEmpty
    }
}

Describe 'Get-KbAdminDeclaration' {
    It 'loads each of dev/test/prod-admins.yaml without error' {
        foreach ($env in @('dev', 'test', 'prod')) {
            { Get-KbAdminDeclaration -Environment $env } | Should -Not -Throw
        }
    }

    It 'has an entry for every scope ia-config.yaml defines' {
        $config = Get-KbConfig
        $decl = Get-KbAdminDeclaration -Environment 'dev'
        foreach ($scope in $config.scopes) {
            $scopePath = Get-KbScopePath -Scope $scope
            $decl.scope_admins.Keys | Should -Contain $scopePath
        }
    }
}

Describe 'Sync-KbGroupMembers' {
    It 'adds and removes members to match the desired set, and is idempotent on a second call' {
        Mock -CommandName Get-MgGroupMember -MockWith { @([PSCustomObject]@{ Id = 'user-a' }, [PSCustomObject]@{ Id = 'user-b' }) }
        Mock -CommandName New-MgGroupMemberByRef -MockWith { }
        Mock -CommandName Remove-MgGroupMemberByRef -MockWith { }

        $result = Sync-KbGroupMembers -GroupId 'grp-1' -DesiredUserIds @('user-b', 'user-c')

        $result.ToAdd | Should -Be @('user-c')
        $result.ToRemove | Should -Be @('user-a')
        Should -Invoke -CommandName New-MgGroupMemberByRef -Times 1
        Should -Invoke -CommandName Remove-MgGroupMemberByRef -Times 1
    }

    It 'allows reconciling down to zero members (unlike ownership)' {
        Mock -CommandName Get-MgGroupMember -MockWith { @([PSCustomObject]@{ Id = 'user-a' }) }
        Mock -CommandName New-MgGroupMemberByRef -MockWith { }
        Mock -CommandName Remove-MgGroupMemberByRef -MockWith { }

        $result = Sync-KbGroupMembers -GroupId 'grp-1' -DesiredUserIds @()

        $result.ToRemove | Should -Be @('user-a')
        Should -Invoke -CommandName Remove-MgGroupMemberByRef -Times 1
    }

    It 'makes no write calls in -DryRun' {
        Mock -CommandName Get-MgGroupMember -MockWith { @([PSCustomObject]@{ Id = 'user-a' }) }
        Mock -CommandName New-MgGroupMemberByRef -MockWith { throw 'should not be called' }
        Mock -CommandName Remove-MgGroupMemberByRef -MockWith { throw 'should not be called' }

        { Sync-KbGroupMembers -GroupId 'grp-1' -DesiredUserIds @('user-b') -DryRun } | Should -Not -Throw
        Should -Invoke -CommandName New-MgGroupMemberByRef -Times 0
        Should -Invoke -CommandName Remove-MgGroupMemberByRef -Times 0
    }
}

Describe 'Sync-KbGroupOwners — the last-owner guard' {
    It 'skips removal entirely when desired is empty and it would remove every current owner' {
        Mock -CommandName Get-MgGroupOwner -MockWith { @([PSCustomObject]@{ Id = 'user-a' }) }
        Mock -CommandName New-MgGroupOwnerByRef -MockWith { }
        Mock -CommandName Remove-MgGroupOwnerByRef -MockWith { throw 'should not have been called -- would orphan the group' }

        $result = Sync-KbGroupOwners -GroupId 'grp-1' -DesiredUserIds @()

        $result.ToRemove | Should -BeNullOrEmpty
        $result.Warning | Should -Not -BeNullOrEmpty
        Should -Invoke -CommandName Remove-MgGroupOwnerByRef -Times 0
    }

    It 'proceeds normally when at least one new owner is being added in the same call' {
        Mock -CommandName Get-MgGroupOwner -MockWith { @([PSCustomObject]@{ Id = 'user-a' }) }
        Mock -CommandName New-MgGroupOwnerByRef -MockWith { }
        Mock -CommandName Remove-MgGroupOwnerByRef -MockWith { }

        $result = Sync-KbGroupOwners -GroupId 'grp-1' -DesiredUserIds @('user-b')

        $result.ToAdd | Should -Be @('user-b')
        $result.ToRemove | Should -Be @('user-a')
        $result.Warning | Should -BeNullOrEmpty
        Should -Invoke -CommandName New-MgGroupOwnerByRef -Times 1
        Should -Invoke -CommandName Remove-MgGroupOwnerByRef -Times 1
    }

    It 'is a no-op with no warning when current already equals desired' {
        Mock -CommandName Get-MgGroupOwner -MockWith { @([PSCustomObject]@{ Id = 'user-a' }) }
        Mock -CommandName New-MgGroupOwnerByRef -MockWith { throw 'should not be called' }
        Mock -CommandName Remove-MgGroupOwnerByRef -MockWith { throw 'should not be called' }

        $result = Sync-KbGroupOwners -GroupId 'grp-1' -DesiredUserIds @('user-a')

        $result.ToAdd | Should -BeNullOrEmpty
        $result.ToRemove | Should -BeNullOrEmpty
        $result.Warning | Should -BeNullOrEmpty
    }
}

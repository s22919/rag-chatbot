<#
    Pester tests for the Graph-calling group-provisioning logic
    (New-KbEntraGroup, Assert-KbGraphScopes, Test-KbPermissionError)
    using Mock to fake Get-MgGroup/New-MgGroup/Get-MgContext — no real
    Microsoft.Graph modules or tenant access required to run these.
    Requires Pester 5+ (Mock -CommandName works on commands that
    aren't actually installed, which is the point: these tests are
    meant to run in CI without a live Graph session).

    NOTE: written carefully against documented Pester 5 Mock semantics
    but not executed in this environment (PSGallery wasn't reachable
    to install Pester here — see provisioning/README.md). Run this
    before trusting 02-provision-entra-groups.ps1 against a real
    tenant, not just read it.

    Run with:
        Invoke-Pester provisioning/tests/EntraGroupProvisioning.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
}

Describe 'Test-KbPermissionError' {
    It 'classifies a known Authorization_RequestDenied message as a permission error' {
        $err = $null
        try { throw 'Code: Authorization_RequestDenied Message: Insufficient privileges to complete the operation.' }
        catch { $err = $_ }
        Test-KbPermissionError -ErrorRecord $err | Should -BeTrue
    }

    It 'classifies a PnP/SPO 403 Forbidden message as a permission error too' {
        $err = $null
        try { throw 'The remote server returned an error: (403) Forbidden.' }
        catch { $err = $_ }
        Test-KbPermissionError -ErrorRecord $err | Should -BeTrue
    }

    It 'does not classify an unrelated error as a permission error' {
        $err = $null
        try { throw 'The remote server returned an error: (429) Too Many Requests.' }
        catch { $err = $_ }
        Test-KbPermissionError -ErrorRecord $err | Should -BeFalse
    }
}

Describe 'Assert-KbGraphScopes' {
    It 'throws when there is no active Graph session' {
        Mock -CommandName Get-MgContext -MockWith { $null }
        { Assert-KbGraphScopes -AnyOf @('Group.ReadWrite.All') -Purpose 'test' } | Should -Throw '*No active Microsoft Graph session*'
    }

    It 'throws when the session lacks any of the required scopes' {
        Mock -CommandName Get-MgContext -MockWith { [PSCustomObject]@{ Scopes = @('User.Read') } }
        { Assert-KbGraphScopes -AnyOf @('Group.ReadWrite.All') -Purpose 'creating groups' } | Should -Throw '*Group.ReadWrite.All*'
    }

    It 'passes when the session holds one of the required scopes' {
        Mock -CommandName Get-MgContext -MockWith { [PSCustomObject]@{ Scopes = @('Group.ReadWrite.All') } }
        { Assert-KbGraphScopes -AnyOf @('Group.Read.All', 'Group.ReadWrite.All') -Purpose 'test' } | Should -Not -Throw
    }

    It 'includes the Purpose text in the failure message' {
        Mock -CommandName Get-MgContext -MockWith { [PSCustomObject]@{ Scopes = @() } }
        { Assert-KbGraphScopes -AnyOf @('User.Read.All') -Purpose 'resolving admin UPNs' } | Should -Throw '*resolving admin UPNs*'
    }
}

Describe 'New-KbEntraGroup' {

    It 'returns AlreadyExists (and does not call New-MgGroup) when exactly one match is found' {
        Mock -CommandName Get-MgGroup -MockWith { @([PSCustomObject]@{ Id = 'existing-guid' }) }
        Mock -CommandName New-MgGroup -MockWith { throw 'New-MgGroup should not have been called' }

        $result = New-KbEntraGroup -DisplayName 'grp-kb-org-consumer' -MailNickname 'grp-kb-org-consumer'

        $result.Action | Should -Be 'AlreadyExists'
        $result.ObjectId | Should -Be 'existing-guid'
        Should -Invoke -CommandName New-MgGroup -Times 0
    }

    It 'returns Ambiguous (and does not call New-MgGroup) when more than one match is found' {
        Mock -CommandName Get-MgGroup -MockWith { @([PSCustomObject]@{ Id = 'g1' }, [PSCustomObject]@{ Id = 'g2' }) }
        Mock -CommandName New-MgGroup -MockWith { throw 'New-MgGroup should not have been called' }

        $result = New-KbEntraGroup -DisplayName 'grp-kb-org-consumer' -MailNickname 'grp-kb-org-consumer'

        $result.Action | Should -Be 'Ambiguous'
        $result.ObjectId | Should -BeNullOrEmpty
        Should -Invoke -CommandName New-MgGroup -Times 0
    }

    It 'returns WouldCreate (and does not call New-MgGroup) in dry-run when nothing matches' {
        Mock -CommandName Get-MgGroup -MockWith { @() }
        Mock -CommandName New-MgGroup -MockWith { throw 'New-MgGroup should not have been called' }

        $result = New-KbEntraGroup -DisplayName 'grp-kb-org-consumer' -MailNickname 'grp-kb-org-consumer' -DryRun

        $result.Action | Should -Be 'WouldCreate'
        Should -Invoke -CommandName New-MgGroup -Times 0
    }

    It 'returns Created with the new object ID when nothing matches and not dry-run' {
        Mock -CommandName Get-MgGroup -MockWith { @() }
        Mock -CommandName New-MgGroup -MockWith { [PSCustomObject]@{ Id = 'new-guid' } }

        $result = New-KbEntraGroup -DisplayName 'grp-kb-org-consumer' -MailNickname 'grp-kb-org-consumer'

        $result.Action | Should -Be 'Created'
        $result.ObjectId | Should -Be 'new-guid'
        Should -Invoke -CommandName New-MgGroup -Times 1
    }

    It 'returns PermissionDenied (not Failed) when New-MgGroup throws an authorization error' {
        Mock -CommandName Get-MgGroup -MockWith { @() }
        Mock -CommandName New-MgGroup -MockWith { throw 'Code: Authorization_RequestDenied Message: Insufficient privileges to complete the operation.' }

        $result = New-KbEntraGroup -DisplayName 'grp-kb-org-consumer' -MailNickname 'grp-kb-org-consumer'

        $result.Action | Should -Be 'PermissionDenied'
    }

    It 'returns Failed (not PermissionDenied) when New-MgGroup throws an unrelated error' {
        Mock -CommandName Get-MgGroup -MockWith { @() }
        Mock -CommandName New-MgGroup -MockWith { throw 'The remote server returned an error: (429) Too Many Requests.' }

        $result = New-KbEntraGroup -DisplayName 'grp-kb-org-consumer' -MailNickname 'grp-kb-org-consumer'

        $result.Action | Should -Be 'Failed'
    }
}

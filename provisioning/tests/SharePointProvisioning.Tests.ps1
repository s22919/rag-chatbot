<#
    Pester tests for the PnP-calling site/library provisioning logic
    (New-KbSharePointSite, New-KbSharePointLibrary, Test-KbLiveSiteExists)
    using Mock to fake Get-PnPTenantSite/New-PnPTenantSite/Get-PnPList/
    New-PnPList — no real PnP.PowerShell module or tenant access
    required to run these. Plus ConvertTo-KbPascalCase /
    Get-KbLibraryInternalName, which are pure and need no mocking at
    all.

    NOTE: written carefully against documented Pester 5 Mock semantics
    but not executed in the environment this repo was scaffolded in
    (no PSGallery access there — see provisioning/README.md). Run this
    before trusting 03-provision-sites-and-libraries.ps1 against a
    real tenant.

    Run with:
        Invoke-Pester provisioning/tests/SharePointProvisioning.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
}

Describe 'ConvertTo-KbPascalCase' {
    It 'converts snake_case to PascalCase' {
        ConvertTo-KbPascalCase -SnakeCase 'approved_static' | Should -Be 'ApprovedStatic'
        ConvertTo-KbPascalCase -SnakeCase 'pending_approval' | Should -Be 'PendingApproval'
        ConvertTo-KbPascalCase -SnakeCase 'approved_dynamic' | Should -Be 'ApprovedDynamic'
    }

    It 'passes a single-word key through capitalized' {
        ConvertTo-KbPascalCase -SnakeCase 'archive' | Should -Be 'Archive'
    }
}

Describe 'Get-KbLibraryInternalName' {
    It 'matches the internal names documented in naming-conventions.md for all 4 lifecycle states' {
        $config = Get-KbConfig
        $expected = @{
            approved_static  = 'ApprovedStatic'
            approved_dynamic = 'ApprovedDynamic'
            pending_approval = 'PendingApproval'
            archive          = 'Archive'
        }
        foreach ($lib in $config.lifecycle_libraries) {
            Get-KbLibraryInternalName -Library $lib | Should -Be $expected[$lib.key]
        }
    }
}

Describe 'New-KbSharePointSite' {
    It 'returns AlreadyExists (and does not call New-PnPTenantSite) when the site is found' {
        Mock -CommandName Get-PnPTenantSite -MockWith { [PSCustomObject]@{ SiteId = 'existing-guid' } }
        Mock -CommandName New-PnPTenantSite -MockWith { throw 'should not have been called' }

        $result = New-KbSharePointSite -Url 'https://contoso.sharepoint.com/sites/kb-org' -Title 'KB Org' -OwnerUpn 'admin@contoso.com' -Connection 'fake-connection'

        $result.Action | Should -Be 'AlreadyExists'
        $result.SiteId | Should -Be 'existing-guid'
        Should -Invoke -CommandName New-PnPTenantSite -Times 0
    }

    It 'returns WouldCreate (and does not call New-PnPTenantSite) in dry-run when not found' {
        Mock -CommandName Get-PnPTenantSite -MockWith { throw 'Site could not be found.' }
        Mock -CommandName New-PnPTenantSite -MockWith { throw 'should not have been called' }

        $result = New-KbSharePointSite -Url 'https://contoso.sharepoint.com/sites/kb-org' -Title 'KB Org' -OwnerUpn 'admin@contoso.com' -Connection 'fake-connection' -DryRun

        $result.Action | Should -Be 'WouldCreate'
        Should -Invoke -CommandName New-PnPTenantSite -Times 0
    }

    It 'returns Created with the new site ID when not found and not dry-run' {
        $script:callCount = 0
        Mock -CommandName Get-PnPTenantSite -MockWith {
            $script:callCount++
            if ($script:callCount -eq 1) { throw 'Site could not be found.' }
            return [PSCustomObject]@{ SiteId = 'new-guid' }
        }
        Mock -CommandName New-PnPTenantSite -MockWith { }

        $result = New-KbSharePointSite -Url 'https://contoso.sharepoint.com/sites/kb-org' -Title 'KB Org' -OwnerUpn 'admin@contoso.com' -Connection 'fake-connection'

        $result.Action | Should -Be 'Created'
        $result.SiteId | Should -Be 'new-guid'
        Should -Invoke -CommandName New-PnPTenantSite -Times 1
    }

    It 'classifies a 403 during creation as PermissionDenied' {
        Mock -CommandName Get-PnPTenantSite -MockWith { throw 'Site could not be found.' }
        Mock -CommandName New-PnPTenantSite -MockWith { throw 'The remote server returned an error: (403) Forbidden.' }

        $result = New-KbSharePointSite -Url 'https://contoso.sharepoint.com/sites/kb-org' -Title 'KB Org' -OwnerUpn 'admin@contoso.com' -Connection 'fake-connection'

        $result.Action | Should -Be 'PermissionDenied'
    }
}

Describe 'New-KbSharePointLibrary' {
    It 'returns AlreadyExists (and does not call New-PnPList) when the library is found' {
        Mock -CommandName Get-PnPList -MockWith { [PSCustomObject]@{ Id = [guid]::Parse('11111111-1111-1111-1111-111111111111') } }
        Mock -CommandName New-PnPList -MockWith { throw 'should not have been called' }

        $result = New-KbSharePointLibrary -InternalName 'ApprovedStatic' -DisplayName 'Approved - Static' -Connection 'fake-connection'

        $result.Action | Should -Be 'AlreadyExists'
        Should -Invoke -CommandName New-PnPList -Times 0
    }

    It 'returns WouldCreate in dry-run when not found' {
        Mock -CommandName Get-PnPList -MockWith { throw 'List does not exist.' }
        Mock -CommandName New-PnPList -MockWith { throw 'should not have been called' }

        $result = New-KbSharePointLibrary -InternalName 'ApprovedStatic' -DisplayName 'Approved - Static' -Connection 'fake-connection' -DryRun

        $result.Action | Should -Be 'WouldCreate'
        Should -Invoke -CommandName New-PnPList -Times 0
    }

    It 'returns Created with the new list ID when not found and not dry-run' {
        Mock -CommandName Get-PnPList -MockWith { throw 'List does not exist.' }
        Mock -CommandName New-PnPList -MockWith { [PSCustomObject]@{ Id = [guid]::Parse('22222222-2222-2222-2222-222222222222') } }

        $result = New-KbSharePointLibrary -InternalName 'ApprovedStatic' -DisplayName 'Approved - Static' -Connection 'fake-connection'

        $result.Action | Should -Be 'Created'
        Should -Invoke -CommandName New-PnPList -Times 1
    }
}

Describe 'Test-KbLiveSiteExists' {
    It 'returns $true when the site is found' {
        Mock -CommandName Get-PnPTenantSite -MockWith { [PSCustomObject]@{ SiteId = 'some-guid' } }
        Test-KbLiveSiteExists -SiteId 'some-guid' -Connection 'fake-connection' | Should -BeTrue
    }

    It 'returns $false on a clean not-found rather than throwing' {
        Mock -CommandName Get-PnPTenantSite -MockWith { throw 'Site could not be found.' }
        Test-KbLiveSiteExists -SiteId 'missing-guid' -Connection 'fake-connection' | Should -BeFalse
    }

    It 'rethrows an unrelated error rather than treating it as not-found' {
        Mock -CommandName Get-PnPTenantSite -MockWith { throw 'The remote server returned an error: (429) Too Many Requests.' }
        { Test-KbLiveSiteExists -SiteId 'some-guid' -Connection 'fake-connection' } | Should -Throw '*429*'
    }
}

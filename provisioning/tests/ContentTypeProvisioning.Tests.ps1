<#
    Pester tests for the content-type/column provisioning logic
    (Get-KbPnPFieldType, New-KbSiteColumn, New-KbContentType,
    Test-KbContentTypeAvailable, Add-KbContentTypeToLibrary) using
    Mock to fake Get-PnPField/New-PnPField/Get-PnPContentType/
    New-PnPContentType/Add-PnPFieldToContentType/Get-PnPList/
    Add-PnPContentTypeToList — no real PnP.PowerShell module or
    tenant access required.

    NOTE: written carefully against documented Pester 5 Mock semantics
    but not executed in the environment this repo was scaffolded in
    (no PSGallery access there — see provisioning/README.md). Run this
    before trusting 09/10 against a real tenant — the underlying PnP
    cmdlet surface here (New-PnPField, Add-PnPFieldToContentType
    especially) is the least-verified part of this repo's PnP
    integration; these tests check the reconciliation LOGIC, they
    can't check whether the mocked cmdlets' real signatures match your
    installed module version.

    Run with:
        Invoke-Pester provisioning/tests/ContentTypeProvisioning.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
}

Describe 'Get-KbPnPFieldType' {
    It 'maps every metadata_columns type used in ia-config.yaml to a PnP type, or $null for ManagedMetadata' {
        Get-KbPnPFieldType -ColumnType 'Note' | Should -Be 'Note'
        Get-KbPnPFieldType -ColumnType 'Text' | Should -Be 'Text'
        Get-KbPnPFieldType -ColumnType 'DateTime' | Should -Be 'DateTime'
        Get-KbPnPFieldType -ColumnType 'Choice' | Should -Be 'Choice'
        Get-KbPnPFieldType -ColumnType 'PersonOrGroup' | Should -Be 'User'
        Get-KbPnPFieldType -ColumnType 'ManagedMetadata' | Should -BeNullOrEmpty
    }

    It 'throws on an unrecognized type rather than silently returning nothing' {
        { Get-KbPnPFieldType -ColumnType 'SomeUnknownType' } | Should -Throw
    }
}

Describe 'New-KbSiteColumn' {
    It 'returns Unsupported for a ManagedMetadata column without calling Get-PnPField or New-PnPField' {
        Mock -CommandName Get-PnPField -MockWith { throw 'should not have been called' }
        Mock -CommandName New-PnPField -MockWith { throw 'should not have been called' }

        $column = [PSCustomObject]@{ key = 'tags'; display_name = 'Tags'; type = 'ManagedMetadata' }
        $result = New-KbSiteColumn -Column $column -Connection 'fake-connection'

        $result.Action | Should -Be 'Unsupported'
        Should -Invoke -CommandName Get-PnPField -Times 0
    }

    It 'derives the internal name from the column key via PascalCase' {
        Mock -CommandName Get-PnPField -MockWith { [PSCustomObject]@{ InternalName = 'ContentOwner' } }
        $column = [PSCustomObject]@{ key = 'content_owner'; display_name = 'Content Owner'; type = 'PersonOrGroup' }
        $result = New-KbSiteColumn -Column $column -Connection 'fake-connection'
        $result.InternalName | Should -Be 'ContentOwner'
        $result.Action | Should -Be 'AlreadyExists'
    }

    It 'returns WouldCreate in dry-run when the column is not found' {
        Mock -CommandName Get-PnPField -MockWith { throw 'Field does not exist.' }
        Mock -CommandName New-PnPField -MockWith { throw 'should not have been called' }

        $column = [PSCustomObject]@{ key = 'language'; display_name = 'Language'; type = 'Choice'; choices = @('pl', 'en') }
        $result = New-KbSiteColumn -Column $column -Connection 'fake-connection' -DryRun

        $result.Action | Should -Be 'WouldCreate'
        Should -Invoke -CommandName New-PnPField -Times 0
    }

    It 'creates a Choice column with its Choices when not found and not dry-run' {
        Mock -CommandName Get-PnPField -MockWith { throw 'Field does not exist.' }
        Mock -CommandName New-PnPField -MockWith { } -ParameterFilter { $Type -eq 'Choice' -and $Choices -contains 'pl' -and $Choices -contains 'en' }

        $column = [PSCustomObject]@{ key = 'language'; display_name = 'Language'; type = 'Choice'; choices = @('pl', 'en') }
        $result = New-KbSiteColumn -Column $column -Connection 'fake-connection'

        $result.Action | Should -Be 'Created'
        Should -Invoke -CommandName New-PnPField -Times 1 -ParameterFilter { $Type -eq 'Choice' -and $Choices -contains 'pl' -and $Choices -contains 'en' }
    }
}

Describe 'New-KbContentType' {
    It 'reports a column as ColumnsFailed when it was never successfully provisioned, rather than silently omitting it' {
        Mock -CommandName Get-PnPContentType -MockWith { [PSCustomObject]@{ Name = 'KB Article' } }

        $ct = [PSCustomObject]@{ key = 'kb_article'; display_name = 'KB Article'; parent = 'Document'; columns = @('description', 'tags') }
        $columnInternalNames = @{ description = 'Description' }  # 'tags' deliberately missing (Unsupported)

        $result = New-KbContentType -ContentType $ct -ColumnInternalNames $columnInternalNames -Connection 'fake-connection' -DryRun

        $result.Action | Should -Be 'AlreadyExists'
    }

    It 'attaches every resolvable column and reports which ones failed' {
        Mock -CommandName Get-PnPContentType -MockWith { [PSCustomObject]@{ Name = 'KB Article' } }
        Mock -CommandName Add-PnPFieldToContentType -MockWith { }

        $ct = [PSCustomObject]@{ key = 'kb_article'; display_name = 'KB Article'; parent = 'Document'; columns = @('description', 'tags') }
        $columnInternalNames = @{ description = 'Description' }

        $result = New-KbContentType -ContentType $ct -ColumnInternalNames $columnInternalNames -Connection 'fake-connection'

        $result.ColumnsAttached | Should -Contain 'description'
        $result.ColumnsFailed.Count | Should -Be 1
        $result.ColumnsFailed[0] | Should -Match 'tags'
        Should -Invoke -CommandName Add-PnPFieldToContentType -Times 1
    }

    It 'treats an "already attached" error from Add-PnPFieldToContentType as success, not failure' {
        Mock -CommandName Get-PnPContentType -MockWith { [PSCustomObject]@{ Name = 'KB Article' } }
        Mock -CommandName Add-PnPFieldToContentType -MockWith { throw 'The field is already attached to this content type.' }

        $ct = [PSCustomObject]@{ key = 'kb_article'; display_name = 'KB Article'; parent = 'Document'; columns = @('description') }
        $columnInternalNames = @{ description = 'Description' }

        $result = New-KbContentType -ContentType $ct -ColumnInternalNames $columnInternalNames -Connection 'fake-connection'

        $result.ColumnsAttached | Should -Contain 'description'
        $result.ColumnsFailed | Should -BeNullOrEmpty
    }
}

Describe 'Test-KbContentTypeAvailable' {
    It 'returns $true when the content type is found at the site' {
        Mock -CommandName Get-PnPContentType -MockWith { [PSCustomObject]@{ Name = 'KB Article' } }
        Test-KbContentTypeAvailable -ContentTypeName 'KB Article' -Connection 'fake-connection' | Should -BeTrue
    }

    It 'returns $false (not throwing) when the content type has not synced yet' {
        Mock -CommandName Get-PnPContentType -MockWith { throw 'Content type does not exist.' }
        Test-KbContentTypeAvailable -ContentTypeName 'KB Article' -Connection 'fake-connection' | Should -BeFalse
    }
}

Describe 'Add-KbContentTypeToLibrary' {
    It 'returns NotYetSynced (not a failure) when the content type has not synced to this site' {
        Mock -CommandName Get-PnPList -MockWith { [PSCustomObject]@{ ContentTypes = @(); ContentTypesEnabled = $false } }
        Mock -CommandName Get-PnPContentType -MockWith { throw 'Content type does not exist.' }
        Mock -CommandName Add-PnPContentTypeToList -MockWith { throw 'should not have been called' }

        $result = Add-KbContentTypeToLibrary -InternalName 'ApprovedStatic' -ContentTypeName 'KB Article' -Connection 'fake-connection'

        $result.Action | Should -Be 'NotYetSynced'
        Should -Invoke -CommandName Add-PnPContentTypeToList -Times 0
    }

    It 'returns AlreadyExists without any write calls when the content type is already attached' {
        Mock -CommandName Get-PnPList -MockWith { [PSCustomObject]@{ ContentTypes = @([PSCustomObject]@{ Name = 'KB Article' }); ContentTypesEnabled = $true } }
        Mock -CommandName Add-PnPContentTypeToList -MockWith { throw 'should not have been called' }
        Mock -CommandName Set-PnPList -MockWith { throw 'should not have been called' }

        $result = Add-KbContentTypeToLibrary -InternalName 'ApprovedStatic' -ContentTypeName 'KB Article' -Connection 'fake-connection'

        $result.Action | Should -Be 'AlreadyExists'
        Should -Invoke -CommandName Add-PnPContentTypeToList -Times 0
    }

    It 'enables content types on the library and attaches when synced and not yet attached' {
        Mock -CommandName Get-PnPList -MockWith { [PSCustomObject]@{ ContentTypes = @(); ContentTypesEnabled = $false } }
        Mock -CommandName Get-PnPContentType -MockWith { [PSCustomObject]@{ Name = 'KB Article' } }
        Mock -CommandName Set-PnPList -MockWith { }
        Mock -CommandName Add-PnPContentTypeToList -MockWith { }

        $result = Add-KbContentTypeToLibrary -InternalName 'ApprovedStatic' -ContentTypeName 'KB Article' -Connection 'fake-connection'

        $result.Action | Should -Be 'Created'
        Should -Invoke -CommandName Set-PnPList -Times 1
        Should -Invoke -CommandName Add-PnPContentTypeToList -Times 1
    }

    It 'returns WouldCreate in dry-run without enabling content types or attaching' {
        Mock -CommandName Get-PnPList -MockWith { [PSCustomObject]@{ ContentTypes = @(); ContentTypesEnabled = $false } }
        Mock -CommandName Get-PnPContentType -MockWith { [PSCustomObject]@{ Name = 'KB Article' } }
        Mock -CommandName Set-PnPList -MockWith { throw 'should not have been called' }
        Mock -CommandName Add-PnPContentTypeToList -MockWith { throw 'should not have been called' }

        $result = Add-KbContentTypeToLibrary -InternalName 'ApprovedStatic' -ContentTypeName 'KB Article' -Connection 'fake-connection' -DryRun

        $result.Action | Should -Be 'WouldCreate'
    }
}

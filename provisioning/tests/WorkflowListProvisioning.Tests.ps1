<#
    Pester tests for the workflow-list provisioning logic backing
    16-provision-workflow-lists.ps1: the extended Get-KbPnPFieldType
    mappings (YesNo, Number), New-KbListField (list-scoped field
    creation, distinct from New-KbSiteColumn's hub-syndicated one),
    Get-KbExpectedWorkflowListPermissions (hardcoded administrator-
    only), and New-KbSharePointLibrary's new -Template parameter.

    NOTE: written carefully against documented Pester 5 Mock semantics
    but not executed in the environment this repo was scaffolded in
    (no PSGallery access there — see provisioning/README.md). Run this
    before trusting 16 against a real tenant.

    Run with:
        Invoke-Pester provisioning/tests/WorkflowListProvisioning.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
    $script:Config = Get-KbConfig
}

Describe 'Get-KbPnPFieldType (workflow-list additions)' {
    It 'maps YesNo to Boolean and Number to Number' {
        Get-KbPnPFieldType -ColumnType 'YesNo' | Should -Be 'Boolean'
        Get-KbPnPFieldType -ColumnType 'Number' | Should -Be 'Number'
    }
}

Describe 'New-KbSharePointLibrary -Template' {
    It 'defaults to DocumentLibrary when -Template is omitted (unchanged behavior for lifecycle libraries)' {
        Mock -CommandName Get-PnPList -MockWith { throw 'does not exist' }
        Mock -CommandName New-PnPList -MockWith {
            param($Title, $Url, $Template, $Connection)
            $Template | Should -Be 'DocumentLibrary'
            [PSCustomObject]@{ Id = [guid]::NewGuid() }
        }
        New-KbSharePointLibrary -InternalName 'ApprovedStatic' -DisplayName 'Approved - Static' -Connection 'fake-connection' | Out-Null
        Should -Invoke -CommandName New-PnPList -Times 1
    }

    It 'passes -Template GenericList through for workflow lists' {
        Mock -CommandName Get-PnPList -MockWith { throw 'does not exist' }
        Mock -CommandName New-PnPList -MockWith {
            param($Title, $Url, $Template, $Connection)
            $Template | Should -Be 'GenericList'
            [PSCustomObject]@{ Id = [guid]::NewGuid() }
        }
        $result = New-KbSharePointLibrary -InternalName 'WorkflowSubmissions' -DisplayName 'Workflow Submissions' -Connection 'fake-connection' -Template GenericList
        $result.Action | Should -Be 'Created'
    }
}

Describe 'New-KbListField' {
    It 'returns Unsupported for a ManagedMetadata column without calling Get-PnPField or New-PnPField' {
        Mock -CommandName Get-PnPField -MockWith { throw 'should not have been called' }
        Mock -CommandName New-PnPField -MockWith { throw 'should not have been called' }

        $column = [PSCustomObject]@{ key = 'some_tags'; display_name = 'Some Tags'; type = 'ManagedMetadata' }
        $result = New-KbListField -Column $column -List 'WorkflowSubmissions' -Connection 'fake-connection'

        $result.Action | Should -Be 'Unsupported'
        Should -Invoke -CommandName Get-PnPField -Times 0
    }

    It 'looks the field up scoped to the given list (passes -List through)' {
        Mock -CommandName Get-PnPField -MockWith {
            param($List, $Identity, $Connection)
            $List | Should -Be 'WorkflowSubmissions'
            [PSCustomObject]@{ InternalName = 'Status' }
        }
        $column = [PSCustomObject]@{ key = 'status'; display_name = 'Status'; type = 'Choice'; choices = @('PendingApproval', 'Approved') }
        $result = New-KbListField -Column $column -List 'WorkflowSubmissions' -Connection 'fake-connection'
        $result.Action | Should -Be 'AlreadyExists'
        $result.InternalName | Should -Be 'Status'
    }

    It 'creates a new field with Choices and Required when not found' {
        Mock -CommandName Get-PnPField -MockWith { throw 'does not exist' }
        Mock -CommandName New-PnPField -MockWith {
            param($List, $DisplayName, $InternalName, $Type, $Choices, $Required, $Connection)
            $Type | Should -Be 'Choice'
            $Choices | Should -Contain 'PendingApproval'
            $Required | Should -Be $true
            [PSCustomObject]@{ InternalName = $InternalName }
        }
        $column = [PSCustomObject]@{ key = 'status'; display_name = 'Status'; type = 'Choice'; choices = @('PendingApproval', 'Approved'); required = $true }
        $result = New-KbListField -Column $column -List 'WorkflowSubmissions' -Connection 'fake-connection'
        $result.Action | Should -Be 'Created'
    }
}

Describe 'Get-KbExpectedWorkflowListPermissions' {
    It 'returns administrator-only Full Control, and nothing for consumer' {
        $expected = Get-KbExpectedWorkflowListPermissions -Config $script:Config
        $expected.Count | Should -Be 1
        $expected[0].Role | Should -Be 'administrator'
        $expected[0].PermissionLevel | Should -Be 'Full Control'
        $expected.Role | Should -Not -Contain 'consumer'
    }
}

Describe 'ia-config.yaml workflow_lists / workflow_policy' {
    It 'declares fr8b_readable_fields as a strict subset of submissions field keys plus Title' {
        $fieldKeys = @($script:Config.workflow_lists.submissions.fields | ForEach-Object { $_.key }) + @('title')
        foreach ($readable in $script:Config.workflow_lists.submissions.fr8b_readable_fields) {
            $fieldKeys | Should -Contain $readable
        }
    }

    It 'never lists latest_correction_comment as FR-8b readable -- the whole point of the restriction' {
        $script:Config.workflow_lists.submissions.fr8b_readable_fields | Should -Not -Contain 'latest_correction_comment'
    }

    It 'keeps every SLA reminder threshold strictly below its deadline' {
        $wp = $script:Config.workflow_policy
        $wp.admin_sla_reminder_at_days | Should -BeLessThan $wp.admin_sla_days
        $wp.submitter_sla_reminder_at_days | Should -BeLessThan $wp.submitter_correction_sla_days
    }
}

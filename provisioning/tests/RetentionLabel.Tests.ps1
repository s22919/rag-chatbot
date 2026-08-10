<#
    Pester tests for the retention-label provisioning and verification
    logic (New-KbRetentionLabel, New-KbRetentionLabelPolicy,
    Set-KbLibraryDefaultRetentionLabel, Get-KbLibraryRetentionLabelStatus)
    using Mock to fake Get-ComplianceTag/New-ComplianceTag/
    Get-RetentionCompliancePolicy/New-RetentionCompliancePolicy/
    New-RetentionComplianceRule/Set-RetentionCompliancePolicy/
    Get-PnPLabel/Set-PnPLabel/Get-PnPAvailableRetentionLabel — no real
    ExchangeOnlineManagement/PnP.PowerShell modules or tenant access
    required.

    Renamed from ArchiveRetention.Tests.ps1 (2026-08-07): these
    functions are no longer archive-specific — they're shared, unchanged,
    between 04/13-*-archive-retention.ps1 (ADR 0002, no disposition
    reviewer) and 17/18-*-audit-retention.ps1 (ADR 0003, WITH a
    disposition reviewer). Testing them under an "Archive"-named file
    once a second, differently-configured caller existed would have
    been misleading about what these tests actually cover.

    NOTE: this is this repo's least-verified PnP/Purview surface (see
    Connect-KbCompliance's docstring) — these tests check the
    reconciliation LOGIC, they cannot confirm the mocked cmdlets'
    real parameter names/behavior match your installed module
    versions. Manually verify a single label's real settings (for BOTH
    a no-reviewer and a with-reviewer label) in the Purview compliance
    portal before trusting 04/13/17/18 against a real tenant.

    Run with:
        Invoke-Pester provisioning/tests/RetentionLabel.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
}

Describe 'New-KbRetentionLabel' {
    It 'returns AlreadyExists without calling New-ComplianceTag when found' {
        Mock -CommandName Get-ComplianceTag -MockWith { [PSCustomObject]@{ Name = 'KB-Archive-Delete-90' } }
        Mock -CommandName New-ComplianceTag -MockWith { throw 'should not have been called' }

        $result = New-KbRetentionLabel -Name 'KB-Archive-Delete-90' -RetentionDays 90

        $result.Action | Should -Be 'AlreadyExists'
        Should -Invoke -CommandName New-ComplianceTag -Times 0
    }

    It 'creates the tag with Delete action, the right duration, and TaggedAgeInDays when not found' {
        Mock -CommandName Get-ComplianceTag -MockWith { throw 'Tag does not exist.' }
        Mock -CommandName New-ComplianceTag -MockWith { } -ParameterFilter {
            $RetentionAction -eq 'Delete' -and $RetentionDuration -eq 90 -and $RetentionType -eq 'TaggedAgeInDays'
        }

        $result = New-KbRetentionLabel -Name 'KB-Archive-Delete-90' -RetentionDays 90

        $result.Action | Should -Be 'Created'
        Should -Invoke -CommandName New-ComplianceTag -Times 1 -ParameterFilter {
            $RetentionAction -eq 'Delete' -and $RetentionDuration -eq 90 -and $RetentionType -eq 'TaggedAgeInDays'
        }
    }

    It 'does not call New-ComplianceTag in dry-run' {
        Mock -CommandName Get-ComplianceTag -MockWith { throw 'Tag does not exist.' }
        Mock -CommandName New-ComplianceTag -MockWith { throw 'should not have been called' }

        $result = New-KbRetentionLabel -Name 'KB-Archive-Delete-90' -RetentionDays 90 -DryRun

        $result.Action | Should -Be 'WouldCreate'
        Should -Invoke -CommandName New-ComplianceTag -Times 0
    }

    It 'does NOT pass -ReviewerEmail when DispositionReviewerEmail is omitted (ADR 0002: archive content, unattended)' {
        Mock -CommandName Get-ComplianceTag -MockWith { throw 'Tag does not exist.' }
        Mock -CommandName New-ComplianceTag -MockWith { $PSBoundParameters.ContainsKey('ReviewerEmail') | Should -Be $false }

        New-KbRetentionLabel -Name 'KB-Archive-Delete-90' -RetentionDays 90 | Out-Null

        Should -Invoke -CommandName New-ComplianceTag -Times 1
    }

    It 'passes -ReviewerEmail when DispositionReviewerEmail is supplied (ADR 0003: audit records, reviewed)' {
        Mock -CommandName Get-ComplianceTag -MockWith { throw 'Tag does not exist.' }
        Mock -CommandName New-ComplianceTag -MockWith { } -ParameterFilter { $ReviewerEmail -eq 'compliance-reviewer@contoso.com' }

        $result = New-KbRetentionLabel -Name 'KB-Audit-Delete-2190' -RetentionDays 2190 -DispositionReviewerEmail 'compliance-reviewer@contoso.com'

        $result.Action | Should -Be 'Created'
        Should -Invoke -CommandName New-ComplianceTag -Times 1 -ParameterFilter { $ReviewerEmail -eq 'compliance-reviewer@contoso.com' }
    }
}

Describe 'New-KbRetentionLabelPolicy' {
    It 'creates the policy and publishes the label when the policy does not exist' {
        Mock -CommandName Get-RetentionCompliancePolicy -MockWith { throw 'Policy does not exist.' }
        Mock -CommandName New-RetentionCompliancePolicy -MockWith { }
        Mock -CommandName New-RetentionComplianceRule -MockWith { } -ParameterFilter { $PublishComplianceTag -eq 'KB-Archive-Delete-90' }

        $result = New-KbRetentionLabelPolicy -PolicyName 'KB-Archive-Retention-Policy' -LabelName 'KB-Archive-Delete-90' -SiteUrls @('https://contoso.sharepoint.com/sites/kb-org')

        $result.Action | Should -Be 'Created'
        Should -Invoke -CommandName New-RetentionComplianceRule -Times 1
    }

    It 'reconciles by adding only the missing sites when the policy already exists' {
        Mock -CommandName Get-RetentionCompliancePolicy -MockWith {
            [PSCustomObject]@{ SharePointLocation = @([PSCustomObject]@{ Name = 'https://contoso.sharepoint.com/sites/kb-org' }) }
        }
        Mock -CommandName Set-RetentionCompliancePolicy -MockWith { }

        $result = New-KbRetentionLabelPolicy -PolicyName 'KB-Archive-Retention-Policy' -LabelName 'KB-Archive-Delete-90' `
            -SiteUrls @('https://contoso.sharepoint.com/sites/kb-org', 'https://contoso.sharepoint.com/sites/kb-dept-fin')

        $result.Action | Should -Be 'SitesAdded'
        $result.SitesAdded | Should -Be @('https://contoso.sharepoint.com/sites/kb-dept-fin')
        Should -Invoke -CommandName Set-RetentionCompliancePolicy -Times 1 -ParameterFilter {
            $AddSharePointLocation -contains 'https://contoso.sharepoint.com/sites/kb-dept-fin'
        }
    }

    It 'is a no-op when every expected site is already present' {
        Mock -CommandName Get-RetentionCompliancePolicy -MockWith {
            [PSCustomObject]@{ SharePointLocation = @([PSCustomObject]@{ Name = 'https://contoso.sharepoint.com/sites/kb-org' }) }
        }
        Mock -CommandName Set-RetentionCompliancePolicy -MockWith { throw 'should not have been called' }

        $result = New-KbRetentionLabelPolicy -PolicyName 'KB-Archive-Retention-Policy' -LabelName 'KB-Archive-Delete-90' `
            -SiteUrls @('https://contoso.sharepoint.com/sites/kb-org')

        $result.Action | Should -Be 'AlreadyCurrent'
        Should -Invoke -CommandName Set-RetentionCompliancePolicy -Times 0
    }
}

Describe 'Set-KbLibraryDefaultRetentionLabel' {
    It 'returns NotYetPublished (not a failure) when the label has not propagated to this site' {
        Mock -CommandName Get-PnPLabel -MockWith { $null }
        Mock -CommandName Get-PnPAvailableRetentionLabel -MockWith { @() }
        Mock -CommandName Set-PnPLabel -MockWith { throw 'should not have been called' }

        $result = Set-KbLibraryDefaultRetentionLabel -InternalName 'Archive' -LabelName 'KB-Archive-Delete-90' -Connection 'fake-connection'

        $result.Action | Should -Be 'NotYetPublished'
        Should -Invoke -CommandName Set-PnPLabel -Times 0
    }

    It 'returns AlreadyExists without calling Set-PnPLabel when the correct label is already the default' {
        Mock -CommandName Get-PnPLabel -MockWith { [PSCustomObject]@{ TagName = 'KB-Archive-Delete-90' } }
        Mock -CommandName Get-PnPAvailableRetentionLabel -MockWith { @([PSCustomObject]@{ Name = 'KB-Archive-Delete-90' }) }
        Mock -CommandName Set-PnPLabel -MockWith { throw 'should not have been called' }

        $result = Set-KbLibraryDefaultRetentionLabel -InternalName 'Archive' -LabelName 'KB-Archive-Delete-90' -Connection 'fake-connection'

        $result.Action | Should -Be 'AlreadyExists'
        Should -Invoke -CommandName Set-PnPLabel -Times 0
    }

    It 'sets the label when published and not yet applied' {
        Mock -CommandName Get-PnPLabel -MockWith { $null }
        Mock -CommandName Get-PnPAvailableRetentionLabel -MockWith { @([PSCustomObject]@{ Name = 'KB-Archive-Delete-90' }) }
        Mock -CommandName Set-PnPLabel -MockWith { }

        $result = Set-KbLibraryDefaultRetentionLabel -InternalName 'Archive' -LabelName 'KB-Archive-Delete-90' -Connection 'fake-connection'

        $result.Action | Should -Be 'Created'
        Should -Invoke -CommandName Set-PnPLabel -Times 1
    }

    It 'also works for a workflow list (not just Archive) -- InternalName is a plain parameter, not archive-specific' {
        Mock -CommandName Get-PnPLabel -MockWith { $null }
        Mock -CommandName Get-PnPAvailableRetentionLabel -MockWith { @([PSCustomObject]@{ Name = 'KB-Audit-Delete-2190' }) }
        Mock -CommandName Set-PnPLabel -MockWith { } -ParameterFilter { $List -eq 'WorkflowSubmissionHistory' }

        $result = Set-KbLibraryDefaultRetentionLabel -InternalName 'WorkflowSubmissionHistory' -LabelName 'KB-Audit-Delete-2190' -Connection 'fake-connection'

        $result.Action | Should -Be 'Created'
    }
}

Describe 'Get-KbLibraryRetentionLabelStatus' {
    It 'reports no label when none is set' {
        Mock -CommandName Get-PnPLabel -MockWith { $null }

        $status = Get-KbLibraryRetentionLabelStatus -InternalName 'Archive' -Connection 'fake-connection'

        $status.LabelName | Should -BeNullOrEmpty
        $status.Error | Should -BeNullOrEmpty
    }

    It 'reports the label AND its underlying tag configuration when set' {
        Mock -CommandName Get-PnPLabel -MockWith { [PSCustomObject]@{ TagName = 'KB-Archive-Delete-90' } }
        Mock -CommandName Get-ComplianceTag -MockWith { [PSCustomObject]@{ RetentionAction = 'Delete'; RetentionDuration = 90; RetentionType = 'TaggedAgeInDays'; ReviewerEmail = $null } }

        $status = Get-KbLibraryRetentionLabelStatus -InternalName 'Archive' -Connection 'fake-connection'

        $status.LabelName | Should -Be 'KB-Archive-Delete-90'
        $status.RetentionAction | Should -Be 'Delete'
        $status.RetentionDuration | Should -Be 90
        $status.RetentionType | Should -Be 'TaggedAgeInDays'
        $status.ReviewerEmail | Should -BeNullOrEmpty
    }

    It 'surfaces ReviewerEmail when the tag has a disposition reviewer configured' {
        Mock -CommandName Get-PnPLabel -MockWith { [PSCustomObject]@{ TagName = 'KB-Audit-Delete-2190' } }
        Mock -CommandName Get-ComplianceTag -MockWith { [PSCustomObject]@{ RetentionAction = 'Delete'; RetentionDuration = 2190; RetentionType = 'TaggedAgeInDays'; ReviewerEmail = 'compliance-reviewer@contoso.com' } }

        $status = Get-KbLibraryRetentionLabelStatus -InternalName 'WorkflowSubmissionHistory' -Connection 'fake-connection'

        $status.ReviewerEmail | Should -Be 'compliance-reviewer@contoso.com'
    }

    It 'surfaces an error rather than a false pass when the tag definition cannot be read' {
        Mock -CommandName Get-PnPLabel -MockWith { [PSCustomObject]@{ TagName = 'KB-Archive-Delete-90' } }
        Mock -CommandName Get-ComplianceTag -MockWith { throw 'Access denied.' }

        $status = Get-KbLibraryRetentionLabelStatus -InternalName 'Archive' -Connection 'fake-connection'

        $status.LabelName | Should -Be 'KB-Archive-Delete-90'
        $status.RetentionAction | Should -BeNullOrEmpty
        $status.Error | Should -Not -BeNullOrEmpty
    }
}

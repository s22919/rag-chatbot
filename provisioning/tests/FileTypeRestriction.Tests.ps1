<#
    Pester tests for the file-type restriction logic behind
    14-verify-library-file-types.ps1. Priority order matches this
    repo's stated convention: the PURE functions
    (Test-KbFileExtensionAllowed, Get-KbFileSignatureMatch,
    Test-KbFileConformant, ConvertFrom-KbHexSignature) get full
    coverage with no mocking, since they're the exact logic the
    allow-list AND the docx-is-a-zip-container claim both rest on.
    The PnP-calling glue (Get-KbLibraryFileTypeFindings,
    Move-KbFileToQuarantine) gets mocked-cmdlet coverage for control
    flow only — it cannot verify Get-PnPFile's -AsMemoryStream
    behavior or Move-PnPFile's exact parameter contract against a real
    installed PnP.PowerShell version. See docs/requirements/
    file-type-restriction-design-note.md.

    NOTE: written against documented Pester 5 Mock semantics but not
    executed in the environment this repo was scaffolded in (no
    PSGallery access there — see provisioning/README.md).

    Run with:
        Invoke-Pester provisioning/tests/FileTypeRestriction.Tests.ps1
#>

BeforeAll {
    Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
    $script:Config = Get-KbConfig

    # Known byte prefixes, reused across tests.
    $script:ZipBytes = [byte[]](0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x06, 0x00)   # docx/xlsx/pptx/zip
    $script:ExeBytes = [byte[]](0x4D, 0x5A, 0x90, 0x00, 0x03, 0x00)               # .exe/.dll
    $script:PdfBytes = [byte[]]([System.Text.Encoding]::ASCII.GetBytes('%PDF-1.7 rest of file'))
    $script:PlainTextBytes = [byte[]]([System.Text.Encoding]::ASCII.GetBytes('Just a plain text file.'))
}

Describe 'Test-KbFileExtensionAllowed' {
    It 'allows every extension in file_type_policy.allowed_extensions' {
        Test-KbFileExtensionAllowed -FileName 'notes.txt' -Config $script:Config | Should -Be $true
        Test-KbFileExtensionAllowed -FileName 'readme.md' -Config $script:Config | Should -Be $true
        Test-KbFileExtensionAllowed -FileName 'export.csv' -Config $script:Config | Should -Be $true
    }

    It 'is case-insensitive on the extension' {
        Test-KbFileExtensionAllowed -FileName 'Notes.TXT' -Config $script:Config | Should -Be $true
    }

    It 'rejects .docx -- OOXML is a ZIP binary container, not a text format' {
        Test-KbFileExtensionAllowed -FileName 'report.docx' -Config $script:Config | Should -Be $false
    }

    It 'rejects legacy .doc, .pdf, and .rtf' {
        Test-KbFileExtensionAllowed -FileName 'old.doc' -Config $script:Config | Should -Be $false
        Test-KbFileExtensionAllowed -FileName 'scan.pdf' -Config $script:Config | Should -Be $false
        Test-KbFileExtensionAllowed -FileName 'note.rtf' -Config $script:Config | Should -Be $false
    }

    It 'compares only the text after the LAST dot, not a suffix match' {
        Test-KbFileExtensionAllowed -FileName 'archive.tar.gz' -Config $script:Config | Should -Be $false
        Test-KbFileExtensionAllowed -FileName 'notes.txt.exe' -Config $script:Config | Should -Be $false
    }

    It 'rejects a file with no extension at all' {
        Test-KbFileExtensionAllowed -FileName 'README' -Config $script:Config | Should -Be $false
        Test-KbFileExtensionAllowed -FileName 'trailing.' -Config $script:Config | Should -Be $false
    }
}

Describe 'ConvertFrom-KbHexSignature' {
    It 'decodes a hex string to the matching byte array' {
        $bytes = ConvertFrom-KbHexSignature -Hex '504B0304'
        $bytes | Should -Be @(0x50, 0x4B, 0x03, 0x04)
    }
}

Describe 'Get-KbFileSignatureMatch' {
    It 'flags ZIP/OOXML magic bytes even though the file has no extension info here' {
        $match = Get-KbFileSignatureMatch -Bytes $script:ZipBytes -Config $script:Config
        $match | Should -Not -BeNullOrEmpty
        $match.Label | Should -Match 'ZIP'
    }

    It 'flags a Windows executable signature' {
        $match = Get-KbFileSignatureMatch -Bytes $script:ExeBytes -Config $script:Config
        $match.Label | Should -Match 'executable'
    }

    It 'flags a PDF signature' {
        $match = Get-KbFileSignatureMatch -Bytes $script:PdfBytes -Config $script:Config
        $match.Label | Should -Match 'PDF'
    }

    It 'returns $null for ordinary plain-text bytes' {
        Get-KbFileSignatureMatch -Bytes $script:PlainTextBytes -Config $script:Config | Should -BeNullOrEmpty
    }

    It 'returns $null (not an error) when given fewer bytes than the shortest signature' {
        Get-KbFileSignatureMatch -Bytes ([byte[]](0x50)) -Config $script:Config | Should -BeNullOrEmpty
    }
}

Describe 'Test-KbFileConformant' {
    It 'passes a .txt file with plain-text bytes' {
        $verdict = Test-KbFileConformant -FileName 'notes.txt' -Bytes $script:PlainTextBytes -Config $script:Config
        $verdict.IsConformant | Should -Be $true
        $verdict.Reasons | Should -BeNullOrEmpty
    }

    It 'fails a .docx outright on extension, without needing byte content' {
        $verdict = Test-KbFileConformant -FileName 'report.docx' -Config $script:Config
        $verdict.IsConformant | Should -Be $false
        $verdict.Reasons.Count | Should -Be 1
    }

    It 'catches a binary file RENAMED to an allowed extension -- the case an extension-only check would miss' {
        $verdict = Test-KbFileConformant -FileName 'sneaky.txt' -Bytes $script:ZipBytes -Config $script:Config
        $verdict.IsConformant | Should -Be $false
        $verdict.Reasons | Should -Contain "leading bytes match a denylisted binary signature: ZIP / OOXML container (docx, xlsx, pptx, zip)"
    }

    It 'reports BOTH failures when extension and signature are both wrong' {
        $verdict = Test-KbFileConformant -FileName 'malware.exe' -Bytes $script:ExeBytes -Config $script:Config
        $verdict.IsConformant | Should -Be $false
        $verdict.Reasons.Count | Should -Be 2
    }

    It 'skips signature sniffing when no bytes are supplied (extension-only verdict)' {
        $verdict = Test-KbFileConformant -FileName 'notes.txt' -Config $script:Config
        $verdict.IsConformant | Should -Be $true
    }
}

Describe 'Get-KbLibraryFileTypeFindings' {
    It 'flags a renamed ZIP as non-conformant and leaves a genuine text file alone' {
        Mock -CommandName Get-PnPListItem -MockWith {
            @(
                [PSCustomObject]@{ FileSystemObjectType = 'File'; FieldValues = @{ FileRef = '/sites/kb-org/ApprovedStatic/good.txt'; FileLeafRef = 'good.txt' } }
                [PSCustomObject]@{ FileSystemObjectType = 'File'; FieldValues = @{ FileRef = '/sites/kb-org/ApprovedStatic/sneaky.txt'; FileLeafRef = 'sneaky.txt' } }
                [PSCustomObject]@{ FileSystemObjectType = 'Folder'; FieldValues = @{ FileRef = '/sites/kb-org/ApprovedStatic/_Rejected'; FileLeafRef = '_Rejected' } }
            )
        }
        Mock -CommandName Get-PnPFile -MockWith {
            param($Url)
            if ($Url -match 'sneaky') {
                return [System.IO.MemoryStream]::new($script:ZipBytes)
            }
            return [System.IO.MemoryStream]::new($script:PlainTextBytes)
        }

        $findings = Get-KbLibraryFileTypeFindings -InternalName 'ApprovedStatic' -Connection 'fake-connection' -Config $script:Config

        $findings.Count | Should -Be 2   # the Folder row is filtered out
        ($findings | Where-Object FileName -eq 'good.txt').IsConformant | Should -Be $true
        ($findings | Where-Object FileName -eq 'sneaky.txt').IsConformant | Should -Be $false
    }
}

Describe 'Move-KbFileToQuarantine' {
    It 'creates the _Rejected folder and moves the file into it, never deletes' {
        Mock -CommandName Resolve-PnPFolder -MockWith { }
        Mock -CommandName Move-PnPFile -MockWith { }
        Mock -CommandName Remove-PnPFile -MockWith { throw 'should never be called -- quarantine is a move, not a delete' }

        $result = Move-KbFileToQuarantine -FileRef '/sites/kb-org/ApprovedStatic/sneaky.txt' -InternalName 'ApprovedStatic' -Connection 'fake-connection'

        $result.QuarantinedTo | Should -Be 'ApprovedStatic/_Rejected/sneaky.txt'
        Should -Invoke -CommandName Resolve-PnPFolder -Times 1
        Should -Invoke -CommandName Move-PnPFile -Times 1
        Should -Invoke -CommandName Remove-PnPFile -Times 0
    }
}

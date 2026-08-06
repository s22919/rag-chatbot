<#
    Sweeps every lifecycle library in every scope for files that don't
    conform to ia-config.yaml's file_type_policy (docs/information-
    architecture/ia-config.yaml), and reports every finding.

    WHY THIS SCRIPT EXISTS, AND WHY IT'S A SWEEP, NOT A GATE:
    SharePoint Online has no native, per-library, admin-configurable
    "allowed file extensions" upload gate — confirmed against current
    Microsoft documentation and community guidance while building this,
    not assumed. The only extension-based control SharePoint Online
    enforces natively is a fixed, non-configurable, tenant-wide
    blocklist of a handful of dangerous types (.exe, .dll, etc.) that
    cannot be extended to an admin-chosen allow-list like "text formats
    only." Set-SPOTenantSyncClientRestriction looked like a candidate
    but only restricts the OneDrive SYNC client — it does nothing to a
    browser, Teams, or API upload, which are exactly the paths this
    requirement cares about. See docs/requirements/file-type-
    restriction-design-note.md for the full research trail.

    Given that, this script is a DETECTIVE control: it finds
    non-conforming files that already landed in a library, from ANY
    path in (browser upload, Teams file browser, PnP/Graph script,
    Power Automate flow) — a scheduled sweep is upload-path-agnostic in
    a way a UI-level control could never be, which is a genuine
    strength, but it is reactive, not preventive. A non-conforming file
    is live in the library for the window between its upload and the
    next time this script runs. See the design note for the full list
    of what this control does and does not cover — this is NOT a
    substitute for reading that before treating "file type restriction"
    as solved.

    Checks BOTH:
      - File extension against file_type_policy.allowed_extensions.
      - The file's leading bytes against file_type_policy.
        magic_byte_denylist — catches a binary file (e.g. a .docx,
        which is a ZIP container) renamed to an allowed extension,
        which an extension-only check cannot.

    Default mode is REPORT-ONLY, matching this repo's established
    posture on destructive findings (compare 11-assign-library-
    permissions.ps1's UnexpectedIndividuals: reported, never
    auto-revoked). Pass -Quarantine to additionally MOVE (never delete)
    each non-conforming file into a "_Rejected" subfolder within the
    same library — reversible, and leaves a visible trail for a human
    to decide whether to actually delete it. This script never deletes
    anything.

    Read access equivalent to 12-verify-library-permissions.ps1.
    Requires PnP.PowerShell. Unverified against a real tenant — see
    Get-KbLibraryFileTypeFindings's and Move-KbFileToQuarantine's
    docstrings.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [switch]$Quarantine,
    [string]$OutputJson
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

if (-not (Get-Module -ListAvailable -Name PnP.PowerShell)) {
    Write-Host "Required module 'PnP.PowerShell' is not installed. Run: Install-Module PnP.PowerShell -Scope CurrentUser" -ForegroundColor Red
    exit 2
}

$config = Get-KbConfig
$configFailures = Test-KbGovernanceRules -Config $config
if ($configFailures.Count -gt 0) {
    Write-Host "Refusing to scan: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details." -ForegroundColor Red
    exit 2
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$envCheck = Test-KbEnvironmentReferences -Config $config -Overlay $overlay
if ($envCheck.Errors.Count -gt 0) {
    Write-Host "Refusing to scan: '$Environment' has $($envCheck.Errors.Count) unresolved group(s)/site(s). Run 02/03 first." -ForegroundColor Red
    exit 2
}

$allFindings = @()
$scopesScanned = 0
$quarantined = @()

Write-Host "=== Scanning library file types: $Environment$(if ($Quarantine) { ' (quarantine mode)' }) ===" -ForegroundColor Cyan
Write-Host "Allowed extensions: $($config.file_type_policy.allowed_extensions -join ', ')" -ForegroundColor DarkGray
Write-Host ""

foreach ($scope in $config.scopes) {
    $scopePath = Get-KbScopePath -Scope $scope
    $sitePath = Get-KbSitePath -Scope $scope -NamingTemplates $config.naming
    $siteUrl = Get-KbAbsoluteSiteUrl -SitePath $sitePath -Overlay $overlay

    try {
        $siteConnection = Connect-KbPnPSite -Url $siteUrl -Overlay $overlay
    } catch {
        $allFindings += [PSCustomObject]@{ Scope = $scopePath; Library = $null; FileName = $null; Reasons = @("Could not connect to $siteUrl : $($_.Exception.Message)") }
        Write-Host "  $scopePath : CONNECTION FAILED — $($_.Exception.Message)" -ForegroundColor Red
        continue
    }
    $scopesScanned++

    foreach ($lib in $config.lifecycle_libraries) {
        $internalName = Get-KbLibraryInternalName -Library $lib

        try {
            $libFindings = Get-KbLibraryFileTypeFindings -InternalName $internalName -Connection $siteConnection -Config $config
        } catch {
            $allFindings += [PSCustomObject]@{ Scope = $scopePath; Library = $internalName; FileName = $null; Reasons = @("Could not scan library: $($_.Exception.Message)") }
            Write-Host "  $internalName : SCAN FAILED — $($_.Exception.Message)" -ForegroundColor Red
            continue
        }

        $violations = @($libFindings | Where-Object { -not $_.IsConformant })
        foreach ($v in $violations) {
            $allFindings += [PSCustomObject]@{ Scope = $scopePath; Library = $internalName; FileName = $v.FileName; FileRef = $v.FileRef; Reasons = $v.Reasons }

            if ($Quarantine -and $v.FileRef) {
                try {
                    $result = Move-KbFileToQuarantine -FileRef $v.FileRef -InternalName $internalName -Connection $siteConnection
                    $quarantined += [PSCustomObject]@{ Scope = $scopePath; Library = $internalName; FileName = $v.FileName; QuarantinedTo = $result.QuarantinedTo }
                    Write-Host "    QUARANTINED: $($v.FileName) -> $($result.QuarantinedTo)" -ForegroundColor Yellow
                } catch {
                    Write-Host "    QUARANTINE FAILED for $($v.FileName): $($_.Exception.Message)" -ForegroundColor Red
                }
            }
        }

        $status = if ($violations.Count -eq 0) { 'OK' } else { 'VIOLATIONS' }
        Write-Host "  $internalName : $status ($($libFindings.Count) file(s) scanned, $($violations.Count) non-conforming)" -ForegroundColor $(if ($status -eq 'OK') { 'DarkGray' } else { 'Red' })
    }
}

$summary = [PSCustomObject]@{
    Environment    = $Environment
    Quarantine     = [bool]$Quarantine
    ScopesScanned  = $scopesScanned
    FindingsCount  = $allFindings.Count
    Findings       = $allFindings
    Quarantined    = $quarantined
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
if ($allFindings.Count -eq 0) {
    Write-Host "PASSED: no non-conforming files found across $scopesScanned scope(s)." -ForegroundColor Green
} else {
    Write-Host "FAILED: $($allFindings.Count) finding(s) across $scopesScanned scope(s):" -ForegroundColor Red
    $allFindings | ForEach-Object { Write-Host "  - [$($_.Scope)/$($_.Library)] $($_.FileName): $($_.Reasons -join '; ')" -ForegroundColor Red }
    if (-not $Quarantine) {
        Write-Host "Re-run with -Quarantine to move these files into each library's _Rejected folder (report-only by default; nothing is ever deleted automatically)." -ForegroundColor Yellow
    }
}

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

Write-Output $summary
exit $(if ($allFindings.Count -gt 0) { 1 } else { 0 })

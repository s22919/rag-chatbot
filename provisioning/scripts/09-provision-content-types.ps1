<#
    Idempotent, re-runnable script that provisions ia-config.yaml's
    metadata_columns as site columns, and content_types as content
    types referencing them, at the tenant's Content Type Hub. This is
    the "columns and content types" half of content-type provisioning
    — see 10-associate-content-types.ps1 for attaching them to the
    libraries 03-provision-sites-and-libraries.ps1 already created.

    WHY THERE IS NO LIFECYCLE-STATE COLUMN AMONG WHAT THIS SCRIPT
    CREATES: every column here is governance/reporting metadata
    (content owner, language, source, submission/approval dates,
    approving admin, review-due date) — none of it is used to decide
    what the agent can see. That's handled entirely by which LIBRARY a
    document sits in (docs/information-architecture/
    sharepoint-ia-design.md; CLAUDE.md rules 1 and 6). Two reasons a
    "Status: Approved/Pending/Archived" column doesn't exist here,
    on purpose:
      1. It couldn't enforce anything even if it existed. Copilot
         Studio's knowledge sources are scoped by library URL, not by
         a metadata value on the documents inside it — a "Status"
         column claiming something doesn't change what an indexed
         library actually exposes to the agent.
      2. It would be a second source of truth for the same fact the
         library location already states, with no mechanism keeping
         the two in sync — exactly the drift risk CLAUDE.md rule 6
         calls out. A document's column could say "Approved" while the
         file is still physically sitting in Pending-Approval (or vice
         versa) the moment someone edits metadata without moving the
         file, or moves the file without updating metadata.
    See docs/information-architecture/ia-config.yaml's metadata_columns
    block comment for the same reasoning in the config file itself.

    NOT PROVISIONED: the 'tags' column (ManagedMetadata) — Managed
    Metadata fields need an existing Term Store term set
    (New-PnPTaxonomyField, a different prerequisite), which doesn't
    exist anywhere in this repo yet. New-KbSiteColumn returns
    'Unsupported' for it rather than failing or silently skipping —
    this script reports that explicitly, it doesn't hide it.

    Requires PnP.PowerShell and the tenant's Content Type Hub to
    already exist and be reachable at
    <environment>.tenant.content_type_hub_url. This script does NOT
    create or designate the hub itself — which site is the tenant's
    hub is a tenant-wide SharePoint Admin Center decision, made once,
    independent of this project (see that overlay field's comment).

    -DryRun computes the diff (AlreadyExists / WouldCreate per column
    and content type) without writing — still needs a live read-only
    connection to know current state.

    The PnP cmdlet surface used here (New-PnPField, New-PnPContentType,
    Add-PnPFieldToContentType) is the LEAST verified part of this
    repo's PnP integration — more version-sensitive than site/library
    provisioning. See the docstrings on New-KbSiteColumn/
    New-KbContentType in KbProvisioning.psm1. Run the mocked Pester
    tests, then a real dry-run, then a real run against a test
    environment before trusting this against prod.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [switch]$DryRun,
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
    Write-Host "Refusing to provision: ia-config.yaml failed governance validation. Run 01-validate-config.ps1 for details." -ForegroundColor Red
    exit 2
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
if (-not $overlay.tenant.content_type_hub_url) {
    Write-Host "Refusing to proceed: provisioning/environments/$Environment.yaml has no tenant.content_type_hub_url set." -ForegroundColor Red
    exit 2
}

try {
    $hubConnection = Connect-KbPnPSite -Url $overlay.tenant.content_type_hub_url -Overlay $overlay
} catch {
    Write-Host "PERMISSION/CONNECTION PREFLIGHT FAILED: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

Write-Host "=== Provisioning content types at hub: $($overlay.tenant.content_type_hub_url)$(if ($DryRun) { ' (dry-run)' }) ===" -ForegroundColor Cyan
Write-Host ""

# --- Columns first -- content types below reference them. ---
$columnResults = @()
$columnInternalNames = @{}
$abortedOnPermissionError = $false

foreach ($column in $config.metadata_columns) {
    $outcome = New-KbSiteColumn -Column $column -Connection $hubConnection -DryRun:$DryRun
    $columnResults += $outcome
    if ($outcome.Action -in @('Created', 'AlreadyExists', 'WouldCreate')) {
        $columnInternalNames[$column.key] = $outcome.InternalName
    }

    switch ($outcome.Action) {
        'Created'          { Write-Host "COLUMN CREATED       $($outcome.InternalName)" -ForegroundColor Green }
        'AlreadyExists'    { Write-Host "COLUMN OK            $($outcome.InternalName) already exists" -ForegroundColor DarkGray }
        'WouldCreate'      { Write-Host "COLUMN WOULD CREATE  $($outcome.InternalName)" -ForegroundColor Yellow }
        'Unsupported'      { Write-Host "COLUMN UNSUPPORTED   $($outcome.InternalName): $($outcome.Detail)" -ForegroundColor Yellow }
        'PermissionDenied' {
            Write-Host "COLUMN PERMISSION DENIED  $($outcome.InternalName): $($outcome.Detail)" -ForegroundColor Red
            $abortedOnPermissionError = $true
        }
        'Failed'           { Write-Host "COLUMN FAILED        $($outcome.InternalName): $($outcome.Detail)" -ForegroundColor Red }
    }
    if ($abortedOnPermissionError) { break }
}

# --- Content types, referencing whatever columns above resolved. ---
$contentTypeResults = @()
if (-not $abortedOnPermissionError) {
    foreach ($ct in $config.content_types) {
        $outcome = New-KbContentType -ContentType $ct -ColumnInternalNames $columnInternalNames -Connection $hubConnection -DryRun:$DryRun
        $contentTypeResults += $outcome

        switch ($outcome.Action) {
            'Created'       { Write-Host "CONTENT TYPE CREATED       $($ct.display_name)" -ForegroundColor Green }
            'AlreadyExists' { Write-Host "CONTENT TYPE OK            $($ct.display_name) already exists" -ForegroundColor DarkGray }
            'WouldCreate'   { Write-Host "CONTENT TYPE WOULD CREATE  $($ct.display_name)" -ForegroundColor Yellow }
            'PermissionDenied' {
                Write-Host "CONTENT TYPE PERMISSION DENIED  $($ct.display_name): $($outcome.Detail)" -ForegroundColor Red
                $abortedOnPermissionError = $true
            }
            'Failed'        { Write-Host "CONTENT TYPE FAILED        $($ct.display_name): $($outcome.Detail)" -ForegroundColor Red }
        }
        if ($outcome.ColumnsAttached.Count -gt 0) {
            Write-Host "  columns attached: $($outcome.ColumnsAttached -join ', ')" -ForegroundColor DarkGray
        }
        if ($outcome.ColumnsFailed.Count -gt 0) {
            Write-Host "  columns NOT attached: $($outcome.ColumnsFailed -join '; ')" -ForegroundColor Red
        }
        if ($abortedOnPermissionError) { break }
    }
}

$summary = [PSCustomObject]@{
    Environment       = $Environment
    DryRun            = [bool]$DryRun
    ColumnsExpected   = $config.metadata_columns.Count
    ColumnsCreated    = @($columnResults | Where-Object Action -eq 'Created').Count
    ColumnsAlreadyExisted = @($columnResults | Where-Object Action -eq 'AlreadyExists').Count
    ColumnsUnsupported = @($columnResults | Where-Object Action -eq 'Unsupported').Count
    ColumnsFailed     = @($columnResults | Where-Object { $_.Action -in @('Failed', 'PermissionDenied') }).Count
    ContentTypesExpected = $config.content_types.Count
    ContentTypesCreated  = @($contentTypeResults | Where-Object Action -eq 'Created').Count
    ContentTypesAlreadyExisted = @($contentTypeResults | Where-Object Action -eq 'AlreadyExists').Count
    ContentTypesFailed   = @($contentTypeResults | Where-Object { $_.Action -in @('Failed', 'PermissionDenied') -or $_.ColumnsFailed.Count -gt 0 }).Count
    ColumnResults     = $columnResults
    ContentTypeResults = $contentTypeResults
}

Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
$summary | Select-Object Environment, DryRun, ColumnsExpected, ColumnsCreated, ColumnsAlreadyExisted, ColumnsUnsupported, ColumnsFailed, ContentTypesExpected, ContentTypesCreated, ContentTypesAlreadyExisted, ContentTypesFailed |
    Format-List | Out-Host

if ($summary.ColumnsUnsupported -gt 0) {
    Write-Host "$($summary.ColumnsUnsupported) column(s) unsupported (Managed Metadata — needs a Term Store term set first, not built here)." -ForegroundColor Yellow
}
Write-Host "Content type syndication to individual sites runs on a timer, not synchronously — don't run 10-associate-content-types.ps1 immediately expecting it to succeed everywhere yet." -ForegroundColor Cyan

if ($OutputJson) {
    $summary | ConvertTo-Json -Depth 10 | Set-Content -Path $OutputJson -Encoding utf8
    Write-Host "Structured output written to $OutputJson" -ForegroundColor Cyan
}

$exitCode = 0
if ($abortedOnPermissionError) {
    $exitCode = 2
} elseif ($summary.ColumnsFailed -gt 0 -or $summary.ContentTypesFailed -gt 0) {
    $exitCode = 1
}

Write-Output $summary
exit $exitCode

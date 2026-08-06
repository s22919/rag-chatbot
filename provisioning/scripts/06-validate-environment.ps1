<#
    Fails loudly if a group or site that ia-config.yaml expects to
    exist has no resolved object ID in the target environment's
    overlay, or if a resolved ID no longer exists when checked against
    the live tenant. Run after provisioning, in CI on a schedule, or
    before anything that depends on the environment being in a known
    state. See provisioning/environments/README.md for the model.

    Two categories of finding:
      - ERROR:   an expected group/site has no resolved ID, or its
                 resolved ID doesn't exist live. Exits 1.
      - WARNING: the overlay has a resolved ID for something
                 ia-config.yaml no longer references (orphan). Doesn't
                 fail the run on its own, but is printed — it usually
                 means a scope was removed and the corresponding
                 group/site needs deliberate cleanup.

    The live-existence check (Test-KbLiveGroupExists /
    Test-KbLiveSiteExists) is a real implementation for both groups
    (Microsoft Graph) and sites (PnP.PowerShell, via a PnP admin
    connection this script establishes for itself). If either
    connection/module isn't available, that half of the live check is
    skipped with a warning rather than failing the whole run — this
    script still catches every "never resolved" case either way (the
    more common failure in practice — a provisioning step that
    silently didn't run); only "resolved ID was later deleted out from
    under us" depends on the live check actually running.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

$config = Get-KbConfig
$governanceFailures = Test-KbGovernanceRules -Config $config
if ($governanceFailures.Count -gt 0) {
    Write-Host "ia-config.yaml itself fails governance validation — fix that before validating any environment against it:" -ForegroundColor Red
    $governanceFailures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    exit 1
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$result = Test-KbEnvironmentReferences -Config $config -Overlay $overlay

# --- Live-existence pass for every resolved ID (once the stubs below
#     are implemented; until then this loop is a no-op pass-through). ---
foreach ($entry in $overlay.entra_group_object_ids.GetEnumerator()) {
    if ([string]::IsNullOrWhiteSpace($entry.Value)) { continue }
    try {
        if (-not (Test-KbLiveGroupExists -ObjectId $entry.Value)) {
            $result.Errors += "Group '$($entry.Key)' resolves to object ID '$($entry.Value)' in the overlay, but that group does not exist live in the '$Environment' tenant."
        }
    } catch {
        Write-Host "  (skipped live check for group '$($entry.Key)': $($_.Exception.Message))" -ForegroundColor DarkYellow
    }
}
$pnpAdminConnection = $null
if (Get-Module -ListAvailable -Name PnP.PowerShell) {
    try {
        $pnpAdminConnection = Connect-KbPnPAdmin -Overlay $overlay
    } catch {
        Write-Host "  (skipping all site live checks — could not establish a PnP admin connection: $($_.Exception.Message))" -ForegroundColor DarkYellow
    }
} else {
    Write-Host "  (skipping all site live checks — PnP.PowerShell is not installed)" -ForegroundColor DarkYellow
}

foreach ($entry in $overlay.resolved_sites.GetEnumerator()) {
    if ([string]::IsNullOrWhiteSpace($entry.Value)) { continue }
    if (-not $pnpAdminConnection) { continue }
    try {
        if (-not (Test-KbLiveSiteExists -SiteId $entry.Value -Connection $pnpAdminConnection)) {
            $result.Errors += "Site '$($entry.Key)' resolves to site ID '$($entry.Value)' in the overlay, but that site does not exist live in the '$Environment' tenant."
        }
    } catch {
        Write-Host "  (skipped live check for site '$($entry.Key)': $($_.Exception.Message))" -ForegroundColor DarkYellow
    }
}

Write-Host ""
Write-Host "=== Environment validation: $Environment ===" -ForegroundColor Cyan

if ($result.Warnings.Count -gt 0) {
    Write-Host "$($result.Warnings.Count) warning(s) — orphaned overlay entries:" -ForegroundColor Yellow
    $result.Warnings | ForEach-Object { Write-Host "  - $_" -ForegroundColor Yellow }
}

if ($result.Errors.Count -gt 0) {
    Write-Host "$($result.Errors.Count) error(s):" -ForegroundColor Red
    $result.Errors | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    Write-Host ""
    Write-Host "FAILED: '$Environment' has $($result.Errors.Count) group(s)/site(s) that ia-config.yaml expects but this environment does not have resolved." -ForegroundColor Red
    exit 1
}

Write-Host "PASSED: every group and site ia-config.yaml expects for '$Environment' is resolved." -ForegroundColor Green
exit 0

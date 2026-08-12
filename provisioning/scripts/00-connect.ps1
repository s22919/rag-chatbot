<#
    Establishes the ONE ambient authenticated session this repo's
    scripts actually need established up front: Microsoft.Graph
    (Connect-MgGraph), for 02-provision-entra-groups.ps1/
    07-assign-scope-admins.ps1/08-report-admin-access.ps1 — Assert-
    KbGraphScopes throws "no active Graph session" if this hasn't run.
    PnP.PowerShell and Security & Compliance PowerShell are
    deliberately NOT connected here: Connect-KbPnPAdmin/
    Connect-KbPnPSite/Connect-KbCompliance in KbProvisioning.psm1 are
    self-contained, called by each script that needs them, and return
    an explicit -Connection object rather than relying on an ambient
    session — see Connect-KbPnPAdmin's docstring for why (a script
    juggling an admin connection and many per-site connections can't
    accidentally run a call against the wrong site if nothing is
    ambient). Graph's PowerShell SDK doesn't have an equivalent
    per-call connection-object pattern — Connect-MgGraph really is one
    ambient session per process — hence this script exists at all.

    Cert-based app-only auth, the SAME KB_APP_CLIENT_ID /
    KB_APP_CERT_THUMBPRINT identity Connect-KbPnPAdmin/
    Connect-KbCompliance already use — deliberately not a second,
    parallel auth mechanism. KB_APP_CREDENTIAL_SECRET_NAME / Get-
    KbSecret (a client-secret path) is documented in .env.example as
    an alternative deployment decision but not what this script
    implements; adapt it if your environment specifically needs
    client-secret auth instead of a certificate.

    In CI, install a certificate with the matching private key into
    the runner before this executes (e.g. an Azure Key Vault-backed
    certificate action, or a short-lived cert issued by your pipeline)
    — KB_APP_CERT_THUMBPRINT then just needs to match whatever
    thumbprint that step installed. This script does not install a
    certificate itself; it only connects with one already present in
    the local machine/user certificate store, exactly like
    Connect-KbPnPAdmin already assumes.

    Does NOT run `pac auth create` — the GitHub Actions workflows
    under .github/workflows/ authenticate `pac`/`microsoft/
    powerplatform-actions` themselves, per-job, via their own action
    inputs (see docs/adr/0004-deployment-pipeline.md), not via an
    ambient session this script would leave behind. For local
    interactive use, this script best-effort runs `pac auth create`
    too (skipped, not fatal, if the `pac` CLI isn't installed) purely
    as a convenience for a developer who also wants to run `pac`
    commands by hand.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

$tenantId = Get-KbRequiredEnv -Name 'KB_TENANT_ID'
$clientId = Get-KbRequiredEnv -Name 'KB_APP_CLIENT_ID'
$thumbprint = Get-KbRequiredEnv -Name 'KB_APP_CERT_THUMBPRINT'

if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
    throw "Microsoft.Graph.Authentication module not installed. Run: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser"
}
Import-Module Microsoft.Graph.Authentication -ErrorAction Stop

Write-Host "Connecting to Microsoft Graph (tenant '$tenantId', client '$clientId', cert-based app-only)..."
Connect-MgGraph -ClientId $clientId -TenantId $tenantId -CertificateThumbprint $thumbprint -NoWelcome -ErrorAction Stop
$context = Get-MgContext
Write-Host "Connected to Microsoft Graph as app '$($context.ClientId)' in tenant '$($context.TenantId)'."

$pacCommand = Get-Command -Name pac -ErrorAction SilentlyContinue
if ($pacCommand) {
    Write-Host "pac CLI found -- attempting local interactive 'pac auth create' as a convenience (best-effort, not required by CI; CI authenticates via microsoft/powerplatform-actions' own inputs instead)."
    try {
        pac auth create --applicationId $clientId --tenant $tenantId --certificateThumbprint $thumbprint
    } catch {
        Write-Warning "pac auth create failed (non-fatal -- this script's own job, connecting Microsoft Graph, already succeeded above): $($_.Exception.Message)"
    }
} else {
    Write-Host "pac CLI not found on PATH -- skipping local 'pac auth create' (not needed for provisioning scripts; only relevant if you also plan to run 'pac' commands by hand)."
}

Write-Host ""
Write-Host "Done. PnP.PowerShell and Security & Compliance PowerShell sessions are established per-script (Connect-KbPnPAdmin / Connect-KbPnPSite / Connect-KbCompliance), not here -- nothing further to connect ambiently."

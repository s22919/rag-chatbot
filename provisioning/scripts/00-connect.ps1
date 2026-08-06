<#
    Establishes authenticated sessions for the modules downstream
    scripts rely on. No secret value is ever passed on the command
    line or read from an env var here — Get-KbSecret pulls credential
    material from Key Vault at the moment it's needed.

    Interactive dev: run Connect-AzAccount / Connect-MgGraph
    interactively yourself before running downstream scripts — this
    script targets unattended/CI auth via an app registration whose
    credential lives in Key Vault.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

$tenantId = Get-KbRequiredEnv -Name 'KB_TENANT_ID'
$clientId = Get-KbRequiredEnv -Name 'KB_APP_CLIENT_ID'
$credentialSecretName = Get-KbRequiredEnv -Name 'KB_APP_CREDENTIAL_SECRET_NAME'

# NOTE: Get-KbSecret itself requires an authenticated Az context to
# reach Key Vault in the first place — in CI this should be a
# federated workload identity / managed identity, not a secret stored
# anywhere in this repo or its pipeline variables. Wire that
# bootstrap auth up per your CI platform's OIDC federation docs before
# relying on this script unattended.
$appCredential = Get-KbSecret -SecretName $credentialSecretName

Write-Host "Stub: authenticate Microsoft.Graph, PnP.PowerShell, and Power Platform CLI sessions here using tenant '$tenantId', client '$clientId', and the credential fetched from Key Vault. Not implemented — verify current auth cmdlet signatures for your installed module versions before wiring this in."

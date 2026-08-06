# Provisioning

PowerShell scripts that provision this project's Entra ID groups, SharePoint sites/libraries, retention policy, and Copilot Studio knowledge-source registration — all generated from [`docs/information-architecture/ia-config.yaml`](../docs/information-architecture/ia-config.yaml), never hand-duplicated per department or team.

## Prerequisites

- PowerShell 7+
- `Install-Module powershell-yaml -Scope CurrentUser` (parses `ia-config.yaml`)
- `Install-Module Az.KeyVault -Scope CurrentUser` (secret resolution — see `Get-KbSecret`)
- `Install-Module Pester -Scope CurrentUser` (to run `tests/`)
- For real (non-dry-run) execution, the tenant-calling functions in `modules/KbProvisioning.psm1` are currently stubs pending confirmation of your installed module versions' current cmdlet signatures: `Microsoft.Graph.Groups` (groups), `PnP.PowerShell` (sites/libraries/retention), and the Copilot Studio provisioning surface (`pac` CLI or Power Platform API — not settled as of writing). Implement each stub against your verified module versions before running anything beyond a dry run.

## Config and secrets

Copy `config/.env.example` to `config/.env` for local dev (gitignored, never commit it). Every value in that file is either non-secret configuration or a Key Vault *reference* (URI, secret name) — never a credential. `Get-KbSecret` in the shared module is the only sanctioned path to actual credential material, and it always reads from Key Vault. See CLAUDE.md rule 8.

## Scripts (run in order)

| Script | Tenant access needed? | What it does |
|---|---|---|
| `00-connect.ps1` | Yes | Establishes authenticated sessions using a Key Vault-resolved credential. Stub — see its docstring |
| `01-validate-config.ps1` | No | Validates `ia-config.yaml` against its own `governance_rules`. Run this first, and in CI on every PR touching that file |
| `02-provision-entra-groups.ps1` | Dry-run only until `New-KbEntraGroup` is implemented | Creates the 4 security groups per scope |
| `03-provision-sites-and-libraries.ps1` | Dry-run only until `New-KbSharePoint*` is implemented | Creates 1 site + 4 libraries per scope |
| `04-apply-archive-retention.ps1` | Dry-run only | Binds each scope's Archive library to the 90-day-delete retention label |
| `05-register-knowledge-sources.ps1` | Dry-run only until `Register-KbKnowledgeSource` is implemented | Registers library-level (never site-level, never archive) knowledge sources |

Everything except `01-validate-config.ps1` currently prints a dry-run listing of what it *would* do rather than calling a live tenant — the tenant-calling functions are intentionally left unimplemented (see `modules/KbProvisioning.psm1`) rather than shipping something unverified against a real directory. Implement each stub, verify it against a test environment, then remove the corresponding `Write-Host "Would..."` line.

## Tests

```powershell
Invoke-Pester provisioning/tests/ValidateConfig.Tests.ps1
```

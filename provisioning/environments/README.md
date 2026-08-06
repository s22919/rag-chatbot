# Environment overlays

[`docs/information-architecture/ia-config.yaml`](../../docs/information-architecture/ia-config.yaml) stays environment-agnostic on purpose — it defines *what* should exist (scopes, the 4-library lifecycle template, naming rules), never *where*. The three files here (`dev.yaml`, `test.yaml`, `prod.yaml`) supply the per-environment coordinates that turn that template into something you can actually provision against: tenant hostname, Power Platform environment ID, Key Vault URI, and a resolved map of Entra group / SharePoint site object IDs.

## Why a separate file per environment, not fields in ia-config.yaml

Mixing environment coordinates into `ia-config.yaml` would mean every dev/test/prod difference has to be threaded through the same file that's supposed to be the scope-and-template source of truth — and it would make "which environment am I looking at" a property of a diff instead of a filename. Keeping them separate means:

- `ia-config.yaml` changes → the same review applies to dev/test/prod alike (it's the same *what*).
- An overlay file changes → the blast radius is obviously scoped to one environment.
- Adding environment #4 is a new file, not a schema change to the SSOT.

## What's in an overlay, and where each part comes from

| Section | Set by | Notes |
|---|---|---|
| `environment` | Hand-authored, once | Must match the filename — `Get-KbEnvironmentOverlay` throws if it doesn't |
| `tenant` | Hand-authored, once | Hostname/admin URL/tenant ID for that environment's M365 tenant |
| `power_platform` | Hand-authored, once | Which Power Platform environment hosts the Copilot Studio agent + flows for this tier |
| `key_vault` | Hand-authored, once | URI only — never a credential (see CLAUDE.md rule 8) |
| `entra_group_object_ids` | **Generated** — sparse, filled in by provisioning | Key = deterministic group name from `ia-config.yaml` + naming convention. Value = the real Entra object ID once that group exists in this environment's tenant |
| `resolved_sites` | **Generated** — sparse, filled in by provisioning | Key = tenant-relative site path. Value = the real SharePoint site ID once that site exists in this environment |

**Don't hand-type GUIDs into the generated sections.** They're a cache of what provisioning has confirmed exists, not a wishlist — a hand-typed ID that doesn't match reality is worse than a missing one, because a missing one fails loudly and a wrong one doesn't.

## Are these values secret?

No. Tenant IDs, Power Platform environment IDs, and group/site object IDs are identifiers, not credentials — they're safe to commit, same as a client ID. Only actual credential material (client secrets, certificates, connection strings) is subject to CLAUDE.md rule 8, and none of that belongs in an overlay file — it goes through `Get-KbSecret` against the Key Vault named here.

## Lifecycle

1. **Author the overlay's identity fields once** per environment (`tenant`, `power_platform`, `key_vault`) — this repo ships placeholder values in all three files; replace them with real coordinates before provisioning against a real tenant.
2. **Run provisioning with `-Environment <dev|test|prod>`.** `02-provision-entra-groups.ps1` and `03-provision-sites-and-libraries.ps1` create-or-confirm each group/site and are expected to write the resulting object ID back into the overlay's generated sections via `Save-KbEnvironmentOverlay` (wire this in once their currently-stubbed `New-KbEntraGroup`/`New-KbSharePointSite` calls are implemented — see `provisioning/README.md`).
3. **Run `06-validate-environment.ps1 -Environment <env>`** any time — after provisioning, in CI on a schedule, or before a change that depends on the environment being in a known state. It fails loudly (non-zero exit) if anything `ia-config.yaml` expects to exist has no resolved ID in the overlay, or if a resolved ID no longer exists when checked live. See its own docstring for the exact rules.

## Adding an environment

Add `<name>.yaml` here following the same shape, using `dev`/`test`/`prod` as the templates. `Get-KbEnvironmentOverlay`'s `-Environment` parameter is currently constrained to those three (`ValidateSet('dev','test','prod')` in `KbProvisioning.psm1`) — widen that if a fourth tier is genuinely needed, rather than repurposing one of the three names for something it doesn't mean.

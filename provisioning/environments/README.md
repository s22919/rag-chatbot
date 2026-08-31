# Environment overlays

[`docs/information-architecture/ia-config.yaml`](../../docs/information-architecture/ia-config.yaml) stays environment-agnostic on purpose — it defines *what* should exist (scopes, the 4-library lifecycle template, naming rules), never *where*. The three coordinate files here (`dev.yaml`, `test.yaml`, `prod.yaml`) supply the per-environment coordinates that turn that template into something you can actually provision against: tenant hostname, Power Platform environment ID, Key Vault URI, and a resolved map of Entra group / SharePoint site object IDs.

There's a second, separate set of per-environment files — `dev-admins.yaml`, `test-admins.yaml`, `prod-admins.yaml` — that declare *who* is an administrator of each audience scope. These are kept apart from the coordinate files because they're a genuinely different kind of change: an access-control decision that deserves its own PR scrutiny, not infrastructure config. See "Admin declarations" below.

## Why a separate file per environment, not fields in ia-config.yaml

Mixing environment coordinates into `ia-config.yaml` would mean every dev/test/prod difference has to be threaded through the same file that's supposed to be the scope-and-template source of truth — and it would make "which environment am I looking at" a property of a diff instead of a filename. Keeping them separate means:

- `ia-config.yaml` changes → the same review applies to dev/test/prod alike (it's the same *what*).
- An overlay file changes → the blast radius is obviously scoped to one environment.
- Adding environment #4 is a new file, not a schema change to the SSOT.

## What's in an overlay, and where each part comes from

| Section | Set by | Notes |
|---|---|---|
| `environment` | Hand-authored, once | Must match the filename — `Get-KbEnvironmentOverlay` throws if it doesn't |
| `tenant` | Hand-authored, once | Hostname/admin URL/tenant ID for that environment's M365 tenant, plus `content_type_hub_url` (see `09-provision-content-types.ps1`), `onmicrosoft_domain` — the `*.onmicrosoft.com` form required by `Connect-IPPSSession` (Security & Compliance PowerShell, used by `04-apply-archive-retention.ps1`/`13-verify-archive-retention.ps1`/`17-apply-audit-retention.ps1`/`18-verify-audit-retention.ps1`), distinct from `entra_tenant_id`'s GUID form — and `disposition_reviewer_email`, the mailbox that receives the disposition-review task Purview generates at the end of the audit-record retention period (`ia-config.yaml`'s `workflow_lists.retention.disposition_review: true` — [ADR 0003](../../docs/adr/0003-audit-record-retention.md)), used only by `17` |
| `power_platform` | Hand-authored, once | Which Power Platform environment hosts the Copilot Studio agent + flows for this tier |
| `key_vault` | Hand-authored, once | URI only — never a credential (see CLAUDE.md rule 8) |
| `evaluation` | Hand-authored, once | `directline_secret_name` — a Key Vault secret NAME, not the secret itself, for that environment's published agent's Direct Line channel. Used by [`evaluation/scripts/run-eval.ps1`](../../evaluation/README.md). Direct Line must be enabled for the agent in the maker portal first — this repo doesn't provision that channel toggle. `sso_connection_name` — the Azure AD OAuth connection name (if any) used by `test-permission-boundaries.ps1`/`test-revocation-propagation.ps1`'s per-user identity checks; UNCONFIRMED whether this even exists for a given agent, safe to leave blank |
| `monitoring` | Hand-authored, once | `app_insights_app_id` — the Application Insights *Application ID* (a GUID from that resource's API Access blade, not the resource name) this environment's agent sends telemetry to, if Analytics → Application Insights has been enabled for it in the maker portal (not provisioned by this repo — same posture as the Direct Line toggle above). Not a secret. `app_insights_api_key_secret_name` — a Key Vault secret NAME for an API key from that same blade. `alert_webhook_secret_name` — optional, a Key Vault secret NAME for a webhook URL. Used by [`monitoring/scripts/measure-cost-per-conversation.ps1`](../../monitoring/README.md) — see [`docs/requirements/cost-anomaly-monitoring-design-note.md`](../../docs/requirements/cost-anomaly-monitoring-design-note.md) |
| `entra_group_object_ids` | **Generated** — sparse, filled in by provisioning | Key = deterministic group name from `ia-config.yaml` + naming convention. Value = the real Entra object ID once that group exists in this environment's tenant |
| `resolved_sites` | **Generated** — sparse, filled in by provisioning | Key = tenant-relative site path. Value = the real SharePoint site ID once that site exists in this environment |

**Don't hand-type GUIDs into the generated sections.** They're a cache of what provisioning has confirmed exists, not a wishlist — a hand-typed ID that doesn't match reality is worse than a missing one, because a missing one fails loudly and a wrong one doesn't.

## Are these values secret?

No. Tenant IDs, Power Platform environment IDs, and group/site object IDs are identifiers, not credentials — they're safe to commit, same as a client ID. Only actual credential material (client secrets, certificates, connection strings) is subject to CLAUDE.md rule 8, and none of that belongs in an overlay file — it goes through `Get-KbSecret` against the Key Vault named here.

## Admin declarations (`<env>-admins.yaml`)

Keyed by scope path (the same `org` / `dept-<code>` / `team-<dept>-<code>` addressing used everywhere else), value is a list of UPNs. Unlike the coordinate files, this is a **full reconciliation source**: [`07-assign-scope-admins.ps1`](../scripts/07-assign-scope-admins.ps1) removes access from anyone taken out of the list, it doesn't just add newcomers. Per scope, the declared people become members of that scope's `administrator` group and owners of its `consumer` group — see CLAUDE.md rule 12 for why those are the same set of people, not two independent lists.

All three files ship with every scope present and every list empty. A scope with zero declared admins is a real governance gap (nobody can approve content or manage that scope's consumer group), not a neutral default — both `07-assign-scope-admins.ps1` and `08-report-admin-access.ps1` flag it loudly rather than treating an empty list as "nothing to do here."

## Lifecycle

1. **Author the coordinate files' identity fields once** per environment (`tenant`, `power_platform`, `key_vault`) — this repo ships placeholder values in all three; replace them with real coordinates before provisioning against a real tenant.
2. **Run `02-provision-entra-groups.ps1 -Environment <env>`** (and `03` once its stub is implemented) — creates each group/site and records the resulting object ID back into the coordinate overlay's generated sections via `Save-KbEnvironmentOverlay`.
3. **Run `06-validate-environment.ps1 -Environment <env>`** any time — after provisioning, in CI on a schedule, or before a change that depends on the environment being in a known state. It fails loudly (non-zero exit) if anything `ia-config.yaml` expects to exist has no resolved ID in the overlay, or if a resolved ID no longer exists when checked live.
4. **Fill in `<env>-admins.yaml`** with real UPNs, then run **`07-assign-scope-admins.ps1 -Environment <env>`** to apply it. Re-run any time the declaration changes.
5. **Run `08-report-admin-access.ps1 -Environment <env>`** periodically (this is the access-review cadence, not a one-time step) to get a timestamped, live-state accountability report — see `compliance/access-reviews/README.md`.

## Adding an environment

Add both `<name>.yaml` and `<name>-admins.yaml` here following the same shapes, using `dev`/`test`/`prod` as the templates — the two loaders (`Get-KbEnvironmentOverlay`, `Get-KbAdminDeclaration`) and every script's `-Environment` parameter are currently constrained to those three (`ValidateSet('dev','test','prod')` in `KbProvisioning.psm1`) — widen that if a fourth tier is genuinely needed, rather than repurposing one of the three names for something it doesn't mean.

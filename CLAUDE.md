# CLAUDE.md

Constraints and decisions this project has already made. Read this before touching provisioning scripts, the Copilot Studio agent config, or the IA. Full reasoning lives in `docs/` — this file is the compressed, load-bearing summary, not a replacement for it.

## What this is

An internal knowledge assistant, surfaced in Microsoft Teams, answering questions grounded in organizational SharePoint content, with a file-submission and approval workflow.

## Platform decision (ADR 0001)

**Copilot Studio agent published to Teams.** Not a declarative agent (Agents Toolkit) or a SharePoint-native agent — see `docs/adr/0001-teams-knowledge-assistant-platform.md` for the full comparison and reversal conditions. Don't re-litigate this choice without re-reading that ADR; it was decided against explicit tenant licensing/team/workflow facts, not a default.

## The two independent IA dimensions

- **Audience** (org-wide → department → team) = **permission boundary**, enforced by Entra ID security groups. Determines who can ever see something.
- **Lifecycle** (approved-static → approved-dynamic → pending-approval → archive) = **knowledge-source scoping boundary**, enforced by separate SharePoint libraries. Determines whether the agent is allowed to see something.

Full design: `docs/information-architecture/sharepoint-ia-design.md`. Naming grammar: `docs/information-architecture/naming-conventions.md`. Machine-readable source of truth: `docs/information-architecture/ia-config.yaml`.

## Hard rules — do not violate these when writing provisioning scripts or agent config

1. **Lifecycle states are separate SharePoint libraries, never folders.** A folder is a subpath of its library's URL; Copilot Studio's URL-scoped knowledge sources pull in every subpath beneath whatever they're pointed at. Libraries are siblings, not subpaths of each other — that's the actual safety mechanism, not a naming convention.
2. **The Archive library's `agent_reachable` flag is always `false`, in every scope, with no exception.** Enforced structurally: Archive is simply never registered as a knowledge source. There is no override field in `ia-config.yaml` on purpose.
3. **Copilot Studio knowledge sources are registered only at library-URL granularity, generated from `ia-config.yaml`.** Never a site-level URL (a site-level registration would sweep in every library in that site, archive included). Never added manually in the Copilot Studio UI — only through the generated provisioning path.
4. **Pending-Approval content is NOT indexed as a knowledge source.** This superseded the original ADR-era assumption. The agent instead calls a metadata-lookup Action against a SharePoint list (title/topic/owner/date only — no document body) so it can say "a document that may answer this is awaiting approval by [owner]" without ever having the unapproved content in its context. See `docs/requirements/fr-8b-pending-content-design-note.md`. Keep that list metadata-only — no free-text abstract field, or the same content-exposure risk creeps back in.
5. **No SharePoint permission is ever granted to an individual user — only to Entra ID security groups.** Naming: `grp-kb-<scope_path>-<role>`, roles are `administrator` / `consumer` (simplified from an earlier 4-role draft — see `sharepoint-ia-design.md`'s Permissions model for why `contributors` and `archive_readers` were folded away). See `docs/information-architecture/naming-conventions.md`.
6. **Content types and metadata columns are defined once (hub-syndicated), never duplicated per site.** And there is deliberately no "Lifecycle Stage" metadata column anywhere — the library a document sits in *is* its lifecycle state. Don't add one; it creates a second source of truth that can drift from reality.
7. **`ia-config.yaml` is the single source of truth.** The `scopes` list is the only hand-maintained, org-specific data in it. Everything else (sites, libraries, groups) is a fixed template applied to that list. Don't hand-duplicate per-department/per-team blocks anywhere, including in provisioning scripts.
8. **No secrets in this repo, ever.** Config resolves through environment variables (non-secret values, and Key Vault URIs/secret *names*) and Azure Key Vault (actual credential material). See `provisioning/config/.env.example` and `provisioning/modules/KbProvisioning.psm1`'s `Get-KbSecret`. If a script needs a client secret, cert, or connection string, it goes through `Get-KbSecret`, never a literal in a file or a plain env var value.
9. **Hallucination is an accepted residual risk, not a solved problem.** No mitigation eliminates it — grounding, instructions, and citations all reduce frequency, none guarantee zero. Don't describe this to stakeholders as "handled." See `docs/requirements/traceability-matrix.md` (FR-11a).
10. **Credit-per-interaction rates in the cost model are unverified placeholders.** Confirm current rates in Power Platform Admin Center before using them for a real budget decision. See `docs/cost-model/copilot-studio-agent-cost-model.md`.
11. **`ia-config.yaml` never contains environment-specific values** (tenant hostname, Power Platform environment ID, object IDs). Those live in `provisioning/environments/{dev,test,prod}.yaml`, which every provisioning script takes as a required `-Environment` parameter. Entra group / SharePoint site object IDs in an overlay are a *generated cache*, not hand-typed — `provisioning/scripts/06-validate-environment.ps1` fails loudly if anything `ia-config.yaml` expects has no resolved ID for that environment. See `provisioning/environments/README.md`.
12. **Each scope's `administrator` group controls its `consumer` group's membership, by being made owners of it — not by any special Entra relationship between the two groups.** The same declared set of people are simultaneously: members of `administrator` (approval-workflow access) and owners of `consumer` (self-service membership management via My Groups). Both are driven from one declarative list per environment (`provisioning/environments/<env>-admins.yaml`) and kept in sync by `provisioning/scripts/07-assign-scope-admins.ps1` — a *full* reconciliation, not additive; removing a UPN revokes access on the next run. Never remove a group's last owner (Entra forbids it and `Sync-KbGroupOwners` won't try) — a zero-admin scope is a flagged governance gap, not a silently-accepted empty state. `provisioning/scripts/08-report-admin-access.ps1` is the periodic access-review artifact (GDPR Article 5(2) accountability) verifying this invariant hasn't drifted — see `compliance/access-reviews/README.md`.
13. **Sites are Communication Sites, never Team Sites.** A Team Site provisions a Microsoft 365 Group (mailbox, Teams team, calendar) as an automatic side effect — an object nothing in `ia-config.yaml` describes, and this project's "don't create anything not in the config" discipline forbids it. Libraries created by `03-provision-sites-and-libraries.ps1` do **not** get a content type associated at creation time — that happens later, once the content type exists at the hub (`09-provision-content-types.ps1`) and has synced down (`10-associate-content-types.ps1`; hub syndication runs on a timer, not synchronously — `NotYetSynced` right after `09` is expected, not an error). Unresolved tension worth knowing about: SharePoint's site-creation API requires a single user UPN as the initial site collection administrator (`-SiteOwnerUpn`), which sits uneasily next to rule 5's group-only access model — treat that UPN as bootstrap plumbing, not a governance decision, until a follow-up script transitions real administration to each scope's `administrator` group.
14. **All 11 metadata columns are governance/reporting metadata, never agent-scoping metadata — there is still no lifecycle-state column, and there never will be (see rule 6).** The 7 columns every document carries (content_owner, language, source, submission_date, approval_date, approving_admin, review_due_date) exist so a human or a report can answer "who owns this, what language is it, who approved it, when's it due for review" — the agent never reads them to decide what it can answer from; that's still 100% library location. `tags` (Managed Metadata) is defined in `ia-config.yaml` but **not provisioned** by `09-provision-content-types.ps1` — it needs a Term Store term set that doesn't exist yet, and the script reports that as `Unsupported` rather than silently skipping it.

## Object counts (5 departments, 15 teams — replace with real org data in `ia-config.yaml`)

21 audience scopes → 21 sites, 84 libraries (4/scope), 42 Entra groups (2/scope), 2 content types, 11 metadata columns (all shared/hub-syndicated, not per-scope — of which 10 are actually provisioned by `09-provision-content-types.ps1`; `tags` is defined but not yet buildable, see rule 14). Full breakdown in `docs/information-architecture/sharepoint-ia-design.md`.

## Repository layout

```
docs/                    ADR, IA design, requirements traceability, cost model
provisioning/            PowerShell scripts driving all Entra/SharePoint/Power Platform provisioning from ia-config.yaml + per-environment overlays (environments/{dev,test,prod}.yaml, {dev,test,prod}-admins.yaml)
power-platform/          Unpacked Power Platform solution source (pac solution unpack output — not hand-authored)
copilot-studio/          Agent-level config (topics, knowledge source registration spec) as human-authored YAML
adaptive-cards/          Adaptive Card JSON for bot-authored UI (greeting, prompts)
evaluation/              Hallucination/grounding sampling harness — the operational side of rule 9 above
compliance/              Access-review reports (GDPR accountability artifacts) — see rule 12
```

## Open items still not resolved (check `docs/` before assuming these are settled)

- Real department/team names/codes (placeholders currently in `ia-config.yaml`).
- Copilot Credits purchasing mechanism (prepaid vs. PAYG) — unconfirmed.
- Managed Environments status on the target Power Platform environment — unconfirmed; see the trap warning in the cost model doc before enabling it.
- Whether the Power Automate file-submission flow's cost should be folded into the cost model — not yet in scope.
- Site-collection administration is currently bootstrapped to a single individual (`-SiteOwnerUpn`) at creation time — see rule 13. Transitioning it to each scope's `administrator` group is a not-yet-built follow-up.
- The `tags` (Managed Metadata) column is defined in `ia-config.yaml` but not provisioned — needs a Term Store term set, which doesn't exist yet and isn't built by anything in this repo. See rule 14.
- `provisioning/environments/{dev,test,prod}.yaml`'s `tenant.content_type_hub_url` is a placeholder in all three files — this project assumes the tenant's Content Type Hub already exists and doesn't create or designate it. Confirm the real hub URL (or that one needs to be designated first) before running `09`.

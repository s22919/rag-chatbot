# ADR 0002: Archive deletion mechanism (3-month retention)

- **Status:** Accepted
- **Date:** 2026-08-06
- **Deciders:** [fill in — records management/compliance owner, Purview admin]

## Context

Every Archive library (`docs/information-architecture/sharepoint-ia-design.md`) must have its contents permanently deleted 90 days after arrival, unattended. Three standard SharePoint/Purview mechanisms can implement this: a Purview **retention label**, a Purview **retention policy** (location-scoped), or a **scheduled Power Automate flow**. The explicit deciding criterion for this ADR is **audit survivability, not ease of implementation** — the mechanism that's easiest to script is not the one being optimized for.

## Options considered

### (a) Purview retention label

A label is metadata applied to an individual item that carries its own retention/deletion instruction, independent of where the item later moves. For our use case, it would be published to our 21 site collections and set as the **default label** on every scope's Archive library, so every item that lands there is auto-labeled on arrival — no user action required.

- **Timer basis:** Configurable to start "when the label is applied" (not creation or last-modified date). This matters mechanically: our business rule is "90 days from *arriving in Archive*," which for a document authored months earlier and archived today is a completely different date than its creation date. A label's clock can be told to start at labeling time; a bare age-based policy typically can't distinguish "archived today" from "created today."
- **Audit trail:** Every label application, retention-period calculation, and deletion event is recorded in the Microsoft Purview unified audit log — a first-party, compliance-purpose-built log, not something this project's own scripts produce or could plausibly be accused of having selectively curated. Optionally supports **disposition review**: a mandatory human sign-off before permanent deletion, creating a named, timestamped approval record for every deletion. (We're not turning this on for Archive — see Decision — but it exists as an option, which matters for the audit-survivability comparison itself.)
- **Separation of duties:** Retention label configuration is governed by Purview compliance/records-management roles, distinct from SharePoint site-owner or site-collection-admin permissions. A scope's `administrator` group (which has Full Control on the Archive library — CLAUDE.md rule 15) **cannot** unilaterally disable or alter the retention behavior from within SharePoint. That separation — the people who can see/manage the content are not the same people who can turn off its deletion policy — is close to the top of what an auditor checks for.
- **Tenant licensing:** Retention labels (and especially auto-apply/publishing at scale) typically require Microsoft 365 E5 Compliance or an equivalent Purview add-on SKU — **unconfirmed for this tenant**, flagged as an open item below.

### (b) Purview retention policy (site-scoped, no label)

A retention policy applied directly to a location (our Archive libraries' sites) without an intermediate label object — "everything here gets this retention behavior."

- **Timer basis:** Computed from the item's creation or last-modified date at the location level, not from a distinguishable "entered this location" event. This is the same mechanical mismatch as above, worse here because there's no label-application moment to anchor the clock to — a policy has no per-item "tagged" event to reference.
- **Audit trail:** Configuration and enforcement still land in the Purview audit log, but there's no per-item disposition state and no disposition-review option — the audit story is "the policy existed and presumably ran," not "here is the record of this specific item's retention lifecycle." Materially thinner evidence trail than a label.
- **Separation of duties:** Same Purview-role governance as labels, so this ties with (a) on that specific axis.
- **Simplicity:** Genuinely the least PnP/Purview object-plumbing of the two Purview options — no separate label, no publish step, no per-library "set as default" call. Not a relevant factor given this ADR's explicit criterion, but worth naming since it's the reason a policy is often the default reach.

### (c) Scheduled Power Automate flow

A custom flow checking the `archived_date` governance column (already provisioned — `docs/information-architecture/ia-config.yaml`) and deleting items older than 90 days via the SharePoint connector.

- **Timer basis:** Exactly matches our business rule — we already stamp `archived_date` for precisely this reason. Best mechanical fit of the three options, ironically.
- **Audit trail:** Lives in Power Automate's own run history, which defaults to a much shorter retention window than the Purview audit log and is not purpose-built compliance evidence — it's operational logging that happens to be inspectable, not a record designed to be produced to an auditor.
- **Separation of duties:** None. Anyone with edit rights on the flow — which, per our own design, includes the same scope `administrator`s who have Full Control on the Archive library — can disable, delete, or silently break it. The people whose access this policy exists partly to bound are also the people who can turn it off, with no distinct approval or elevated role required. This is the weakest point of this option and the main reason it loses the comparison outright.
- **Deletion semantics:** The SharePoint connector's "Delete item" action moves items to the site's recycle bin (recoverable for a further ~93 days by anyone with site-admin rights), not an irreversible, compliance-tracked purge. That cuts both ways — it's a safety net against an accidental bad delete, but it also means "prove this was actually, permanently gone by day 90" is a materially weaker claim than what a Purview-driven deletion can support.
- **Reliability:** A first-party service (Purview retention processing) vs. a single custom flow with no equivalent tenant-scale monitoring; a silently broken connection or throttled run is a real, mundane failure mode with no built-in alerting unless we build it ourselves.

## Comparison against the stated criterion

| | (a) Retention label | (b) Retention policy | (c) Power Automate flow |
|---|---|---|---|
| Timer anchored to "entered Archive," not creation/modified date | Yes | No | Yes |
| Deletion event in a compliance-purpose-built, durable audit log | Yes | Yes (thinner) | No — flow run history only |
| Per-item disposition trail / optional human sign-off before deletion | Yes | No | Not without custom engineering |
| Separation of duties (can't be disabled by the same people who manage the content) | Yes | Yes | **No** |
| Deletion is an irreversible, tracked purge rather than a recoverable recycle-bin move | Yes | Yes | No |
| Simplest to build | No | Somewhat | Yes |

## Decision

**Retention label**, published to our 21 sites and set as the default label on every scope's Archive library, configured for **Delete only** (no retention/preservation component — Archive content isn't meant to be preserved, just purged on schedule) with the retention clock based on **when the label was applied**, not creation or modification date.

**Disposition review is deliberately left off.** It's the single strongest audit-evidence option available (a named, timestamped human approval for every deletion) but it also means deletion doesn't happen unattended at 90 days — someone has to act on each review, which conflicts with the explicit design requirement that archive content is deleted automatically 3 months after arrival, no standing human dependency. This is a value judgment, not a technical constraint: **if archive content later turns out to include anything a compliance or legal reviewer would want a chance to stop before permanent deletion, revisit this and turn disposition review on** — it's a label reconfiguration, not a rebuild.

Retention **policy** (option b) loses specifically on the timer-basis mismatch and the thinner per-item audit trail — both real, not cosmetic, given this is deletion (irreversible) rather than something more forgiving. Power Automate (option c) loses decisively on separation of duties and on producing a recoverable recycle-bin move instead of a tracked purge — exactly the two things "survives an audit" was asking about.

## Open items to confirm before treating this as final

- **Licensing**: confirm this tenant has the Microsoft 365 E5 Compliance (or equivalent Purview) licensing that retention labels/auto-apply typically require — unconfirmed, same posture as the Copilot Credits/Managed Environments licensing items already flagged in `docs/cost-model/copilot-studio-agent-cost-model.md`.
- **Exact retention-label cmdlet parameter values** (`New-ComplianceTag`'s `-RetentionType` enum, the label-publishing cmdlet pair) are the least-verified PnP/Purview surface in this repo — see `provisioning/modules/KbProvisioning.psm1`'s `New-KbRetentionLabel`/`New-KbRetentionLabelPolicy` docstrings and confirm against a real tenant before trusting `04-apply-archive-retention.ps1` in production.
- Label publishing propagates to sites on a delay, not synchronously (same characteristic as content type hub syndication — see ADR-adjacent notes in `09`/`10`) — expect `04` to report a not-yet-published state on a fresh tenant and need re-running.

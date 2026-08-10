# ADR 0003: Audit record retention (WorkflowSubmissions / WorkflowSubmissionHistory)

- **Status:** Accepted
- **Date:** 2026-08-07
- **Deciders:** [fill in — records management/compliance owner, Purview admin — same population ADR 0002 named]
- **Builds on:** [ADR 0002](0002-archive-deletion-mechanism.md) (retention label as the audit-survivable mechanism), [docs/requirements/file-submission-workflow-design.md](../requirements/file-submission-workflow-design.md) (the `WorkflowSubmissions`/`WorkflowSubmissionHistory` data model)

## Context

Every submission and every decision in the approval workflow writes a row to `WorkflowSubmissionHistory` — an append-only, per-scope SharePoint list recording who, what, when, which decision, and what comment (see that design doc's data model). This is a GDPR Article 5(2) accountability record, the same accountability category as the admin access-review reports (`compliance/access-reviews/README.md`) — evidence that the approval process was actually followed, by whom, and when.

`WorkflowSubmissions` (the mutable current-state list the flows also read/write to drive themselves) carries the same category of personal data — `SubmitterUpn`, `DecidingAdminUpn`, `LatestCorrectionComment` — and once a row reaches a terminal `Status`, it's historical too, not live operational state. This ADR treats both lists as one retention question, not two.

**This is explicitly a different question from ADR 0002's**, and this ADR exists specifically to answer it separately rather than silently inheriting ADR 0002's numbers.

## Why content retention and audit retention are different questions

| | Archive content (ADR 0002) | Audit records (this ADR) |
|---|---|---|
| What's being retained | The document itself | A record that a decision happened |
| Why it eventually goes away | The content is **superseded** — nothing is lost by removing it on schedule | GDPR storage limitation (Art. 5(1)(e)) still applies — personal data (UPNs, comments) shouldn't be kept forever "just in case" |
| Why it doesn't go away too soon | N/A — there's no reason to keep superseded content around longer | The record's entire value is **retrospective** — proving *after the fact* that a submission was reviewed correctly. That need often arises well after the content itself has already been archived or deleted (an internal audit, a dispute, a DSAR-adjacent inquiry). Deleting the audit trail on the same 90-day cadence as content would remove the proof of process right around when it's actually likely to be asked for — the opposite failure mode from keeping content too long |
| Practical consequence | Short duration is correct | Short duration is actively counterproductive — the audit record must **outlive** the content it describes, or it can't do its job (enforced by `ia-config.yaml`'s `audit-retention-outlives-content-retention` governance rule) |

Same underlying mechanism (a Purview retention label, chosen in ADR 0002 for audit survivability and reused here rather than re-litigated), pointed at a different answer for a structurally different kind of record.

## Decision

**A second Purview retention label**, `KB-Audit-Delete-<days>`, published to the same 21 sites, set as the default label on both `WorkflowSubmissions` and `WorkflowSubmissionHistory` in every scope (one shared retention position for both lists — they describe the same underlying events, and splitting them would just be two numbers that have to be kept in sync by hand).

- **Duration: 2190 days (~6 years) — an UNCONFIRMED placeholder**, same posture as this project's other flagged placeholder numbers (Copilot credit rates, department codes, the archive retention licensing question). Reasoning for the placeholder value: long enough to plausibly cover an internal-audit cycle or a legal-claim window, short enough to not just default to "forever" and abandon GDPR minimization entirely. **The real number is a legal/compliance decision this repo cannot make unilaterally** — jurisdiction-specific limitation periods vary (this project's bilingual EN/PL scope suggests Poland may be a relevant jurisdiction, but that is a guess, not a researched legal conclusion) and depend on factors (industry, contract terms, litigation history) this document has no visibility into. Confirm with whoever owns records-retention policy before treating 2190 as final.
- **Retention clock starts when the label is applied** (`TaggedAgeInDays`), same timer basis as ADR 0002 — for these lists that means the moment an event row is created, which is exactly the event date the record is about, not some later date someone happens to look at the list.
- **Disposition review is ON** — the opposite of ADR 0002's choice for archive content, and deliberately so. ADR 0002 turned review off because archive content deletion had an explicit "fully unattended" requirement and deleting superseded content carries little downside. Neither is true here: nothing requires audit-record deletion to be unattended, and permanently deleting 6-year-old evidence of who-approved-what is a materially higher-stakes action than deleting a stale document. A human (the environment overlay's `tenant.disposition_reviewer_email`) gets one look before that evidence is purged for good. This is a value judgment, not a technical constraint, matching how ADR 0002 flagged its own opposite choice — **revisit if this retention record volume grows large enough that manual review becomes a bottleneck**, the same kind of tradeoff ADR 0002 named for itself in reverse.

## Consequences

- `WorkflowSubmissions` and `WorkflowSubmissionHistory` rows are NOT deleted at the same time the content they describe is archived/deleted — by design. A fully "clean slate" audit of a long-deleted document is possible for up to the audit retention window even though the document itself is long gone.
- Someone (`disposition_reviewer_email`) now has an ongoing operational responsibility to act on disposition review tasks Purview generates at the end of the retention period, or audit records simply accumulate past their intended lifetime without actually being purged. This is a standing human dependency this project has deliberately avoided everywhere else (ADR 0002, the SLA escalation flows never auto-decide) — accepted here specifically because the downside of getting this decision wrong (destroying accountability evidence) outweighs the downside of a standing review queue.
- Two Purview retention labels now exist in this tenant for this project (`KB-Archive-Delete-90`, `KB-Audit-Delete-2190`), published via two separate policies (`KB-Archive-Retention-Policy`, `KB-Audit-Retention-Policy`) — `provisioning/scripts/17-apply-audit-retention.ps1` and `04-apply-archive-retention.ps1` never share a label or policy object, only the underlying `New-KbRetentionLabel`/`New-KbRetentionLabelPolicy` functions that create them.

## Open items to confirm before treating this as final

- **The 2190-day duration** — confirm with legal/compliance, per "Decision" above. This is the single most important open item in this ADR.
- **Licensing**, same posture as ADR 0002 — this uses the same Purview retention-label capability, so the same E5 Compliance (or equivalent) licensing question applies; not separately re-confirmed here.
- **`-ReviewerEmail`'s exact behavior** on `New-ComplianceTag` — this repo's best-faith understanding is that supplying it gates end-of-retention deletion behind a disposition review task rather than deleting unattended, mirroring how ADR 0002 already flagged `-RetentionType` as unverified. Confirm both by creating one label by hand in the Purview portal with disposition review turned on, then inspecting it with `Get-ComplianceTag` to see what it actually reports — the exact procedure `provisioning/scripts/18-verify-audit-retention.ps1` depends on for its `ReviewerEmail` check.
- **Whether `WorkflowSubmissions` really belongs under the same label as `WorkflowSubmissionHistory`**, or deserves its own, shorter position (e.g. purged once a submission reaches a terminal state, independent of the history list). Decided here as "one shared position, simplest option" — revisit if operational experience shows the current-state list growing large enough that a shorter, separate retention position becomes worth the added complexity of two audit-adjacent labels instead of one.

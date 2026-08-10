# Design: file submission and approval workflow

- **Status:** Design accepted; implemented 2026-08-07 as 4 Power Automate flows in `power-platform/solutions/KnowledgeAssistant/` (hand-authored solution source — see that solution's README before trusting it) plus the two SharePoint lists below, provisioned by `provisioning/scripts/16-provision-workflow-lists.ps1` from `ia-config.yaml`'s new `workflow_lists`/`workflow_policy` sections. The Copilot Studio topic wiring (calling the intake flow, rendering status) is still not built — see `copilot-studio/topics/README.md`.
- **Date:** 2026-08-07
- **Traces to:** FR-6d/e/f (accept/reassign/return-for-correction, [traceability-matrix.md](traceability-matrix.md)), FR-8a/8c/8d (lifecycle libraries, archive), FR-8b ([design note](fr-8b-pending-content-design-note.md), metadata-lookup tool)
- **Builds on:** [sharepoint-ia-design.md](../information-architecture/sharepoint-ia-design.md) (audience/lifecycle topology), [naming-conventions.md](../information-architecture/naming-conventions.md), `ia-config.yaml`'s existing `lifecycle_libraries` and `metadata_columns`

## Scope of this document

The flow as given: *user submits a text file through the agent and suggests a destination scope → file lands in the pending-approval library of that scope → the scope's administrators are notified → an admin approves, rejects, redirects to a different scope, or returns it for correction with a comment → the submitter is notified of the outcome → approved files move to the correct lifecycle library.*

This document designs the **state machine**, the **full state list including edge cases**, and the **data model for the audit trail** that implements that flow. It does not design the Copilot Studio Topic logic, the Power Automate flow's action-by-action definition, or the provisioning script that would create the lists below — those are implementation, explicitly out of scope per the request.

## Two things this workflow must not become a second source of truth for

Before the states: two constraints inherited directly from decisions already made elsewhere in this project, because it would be easy to violate both by accident while building this.

1. **This workflow's state does NOT live as a column on the document.** `ia-config.yaml`'s `metadata_columns` deliberately has no lifecycle-state column (CLAUDE.md rule 6) — "where is this document in the process" already has an authoritative answer (which library it's physically in), and a second answer sitting in a column can drift from the first. The same reasoning extends here: workflow status (`PendingApproval`, `ReturnedForCorrection`, etc.) is tracked **only** in the audit list designed below, never as a new column on the `kb_article` content type. The existing governance columns (`submission_date`, `approval_date`, `approving_admin`, `review_due_date`) stay exactly what they are — reporting metadata stamped once at the relevant moment — and this workflow writes to them at the right transitions, but they are not where "what state is this in right now" is read from.
2. **A redirect is not a delegated approval.** The most important design decision in this document (see the redirect edge case below) is that redirecting a submission to a scope the acting admin doesn't administer is allowed, specifically *because* it never grants approval in the target scope — it only changes which scope's pending queue the item sits in. The target scope's own administrators still make their own independent decision. This is the same boundary logic already established for audience scopes generally: administrative authority is per-scope and never implicitly borrowed.

## State list

| State | Terminal? | Meaning |
|---|---|---|
| `PendingApproval` | No | File sits in `<scope>/PendingApproval`, awaiting a decision from that scope's `administrator` group. Entered on initial submission, on redirect (under the new scope), and on resubmission after correction. |
| `ReturnedForCorrection` | No | Admin asked for changes; waiting on the submitter to resubmit or withdraw. |
| `Approved` | **Yes** | File moved to `ApprovedStatic` or `ApprovedDynamic` in its current scope; governance columns stamped. |
| `Rejected` | **Yes** | Admin rejected outright — no correction offered. |
| `Withdrawn` | **Yes** | Submitter cancelled voluntarily, or an admin withdrew on the submitter's behalf (see submitter-departure handling). |
| `ExpiredNoResubmission` | **Yes** | A `ReturnedForCorrection` item sat idle past its SLA with no resubmission, and no admin chose to act on it during escalation either. |

Six states, not more — the two SLA/escalation edge cases the request calls out (`no admin responds within N days`, and by symmetry `no submitter responds within M days`) are modeled as an **orthogonal escalation dimension** on `PendingApproval` and `ReturnedForCorrection` rather than as separate top-level states. Treating "overdue" as a second state per waiting-state would double the state count for a distinction that's really just a timer, not a new place in the process — see "SLA and escalation" below for how it actually behaves.

## State diagram

```mermaid
stateDiagram-v2
    [*] --> PendingApproval : Submit (file + suggested scope)

    PendingApproval --> PendingApproval : Redirect to scope B\n(re-enters queue under B;\nB's admins now own the decision)
    PendingApproval --> Approved : Approve\n(admin picks Static or Dynamic)
    PendingApproval --> Rejected : Reject
    PendingApproval --> ReturnedForCorrection : Return for correction\n(comment required)

    ReturnedForCorrection --> PendingApproval : Resubmit\n(same scope, same SubmissionId)
    ReturnedForCorrection --> Withdrawn : Submitter withdraws
    ReturnedForCorrection --> ExpiredNoResubmission : M days idle,\nno resubmission,\nadmin declines to act at escalation
    ReturnedForCorrection --> Approved : Admin approves as-is at escalation\n(submitter departed or SLA breach)
    ReturnedForCorrection --> Rejected : Admin rejects at escalation
    ReturnedForCorrection --> Withdrawn : Admin withdraws on submitter's behalf\n(submitter departed)

    Approved --> [*]
    Rejected --> [*]
    Withdrawn --> [*]
    ExpiredNoResubmission --> [*]

    note right of PendingApproval
        Escalation timer (independent of the
        diagram's boxes): reminder at N/2 days,
        Stalled flag + drift-report visibility
        at N days. Never auto-decides.
    end note

    note right of ReturnedForCorrection
        Escalation timer: reminder to submitter
        at M/2 days. Early escalation to admins
        (skips the timer) if the submitter's
        account is detected disabled.
    end note
```

Everything downstream of `Approved` — the file living in `ApprovedStatic`/`ApprovedDynamic`, later moving to `Archive` after 90 days — is the existing, already-implemented archive/retention design ([ADR 0002](../adr/0002-archive-deletion-mechanism.md)). This workflow's responsibility ends at the `Approved` transition; it does not re-model anything ADR 0002 already owns.

## Transition table

| From | Event | To | Actor | Side effects |
|---|---|---|---|---|
| *(none)* | Submit | `PendingApproval` | Submitter | File placed in `<SuggestedScope>/PendingApproval`; `Submissions` row created (new `SubmissionId`); `submission_date` stamped; scope's `administrator` group notified. |
| `PendingApproval` | Redirect(scope B) | `PendingApproval` (scope B) | Any admin of the *current* scope | File copied to scope B's `PendingApproval` (cross-site — see redirect edge case), original deleted once copy confirmed; `Submissions` row's `SuggestedScope` updated, `SubmissionId` preserved; scope B's `administrator` group notified; scope A's admins get no further notifications for this item. |
| `PendingApproval` | Approve | `Approved` | Any admin of current scope | Admin selects target library (`ApprovedStatic` or `ApprovedDynamic`, default `ApprovedStatic`); file moved within the same site; `approval_date`/`approving_admin` stamped; submitter notified. |
| `PendingApproval` | Reject | `Rejected` | Any admin of current scope | File deleted from `PendingApproval` (or quarantined — open question, see below); submitter notified with reason. |
| `PendingApproval` | Return for correction | `ReturnedForCorrection` | Any admin of current scope | File stays in place; comment recorded; submitter notified with the comment. |
| `ReturnedForCorrection` | Resubmit | `PendingApproval` (same scope) | Submitter | File replaced/updated in place; `LastActionDate` refreshed; same admin group renotified. |
| `ReturnedForCorrection` | Withdraw | `Withdrawn` | Submitter | File removed from `PendingApproval`. |
| `ReturnedForCorrection` | Idle M days, no admin action at escalation | `ExpiredNoResubmission` | System (scheduled check) | File removed from `PendingApproval`; both submitter and admins notified of closure. |
| `ReturnedForCorrection` | Admin decision at escalation | `Approved` / `Rejected` / `Withdrawn` | Admin of current scope | Only reachable once escalated (SLA breach or submitter-departure detection) — see below. |

## Edge cases

### 1. Admin redirects to a scope they don't administer

**Allowed, deliberately, with no authorization check against the redirecting admin's own group memberships.** The reasoning: a redirect never grants approval in the destination scope — it only changes which scope's `PendingApproval` queue the item sits in. The destination scope's own `administrator` group still makes an entirely independent decision (approve/reject/redirect-again/return), exactly as if the submitter had suggested that scope originally. Requiring the redirecting admin to already administer the target scope would solve a problem that doesn't exist (nobody's approval authority is being borrowed) while blocking a legitimate, common case — an admin recognizing "this really belongs to Engineering, not us" without needing standing access to Engineering's scope.

What **is** validated: the target scope must be a real scope in `ia-config.yaml` (constrained by a picker UI, not free text — same pattern as the submitter's original scope suggestion), and a redirect loop guard (see below) applies equally regardless of who's redirecting.

**Accepted residual risk:** an admin could redirect an item to an unrelated scope as noise/abuse (flooding a scope's queue). Nothing in this design prevents that structurally; it would show up as an anomaly in the audit history (see data model) attributable to a specific person, which is the same "detect via record, not prevent structurally" posture this project already accepts for individual-permission violations (CLAUDE.md rule 5's verification script reports, never auto-revokes).

**Redirect loop guard:** track a redirect count on the `Submissions` row. Cap it at **5** (confirmed) — beyond the cap, further redirects are blocked and the item escalates to `Stalled` visibility in the current scope regardless of the N-day timer, since a redirect chain that long is itself a sign the item is miscategorized in a way admins should discuss directly rather than keep bouncing.

### 2. No admin responds within N days

Modeled as an escalation dimension on `PendingApproval`, not a new state:

| Elapsed since entering `PendingApproval` (or since the last redirect/resubmission reset the clock) | Behavior |
|---|---|
| 0 – N/2 days | Normal. No escalation. |
| N/2 days | Reminder notification to the scope's `administrator` group. Does not change `Status`. |
| N days | `EscalationLevel` flips to `Stalled`. Surfaced in the periodic drift/access-review-style reporting (see "Relationship to existing scheduled controls" below) so it's visible to someone beyond just the unresponsive scope, without silently deciding the outcome for them. |
| Indefinitely after N days | Stays `PendingApproval`/`Stalled` until an admin acts. **No auto-approval and no auto-rejection at any point.** |

**Why not auto-decide at some point:** auto-approving on timeout would silently skip the review gate this entire design exists to provide — equivalent to treating "nobody looked at it" as "someone approved it." Auto-rejecting discards a submitter's work for a failure that isn't theirs. Compare ADR 0002's retention label, which *does* delete unattended after a fixed period — that's deliberately different: deletion there acts on already-archived, already-superseded content where the requirement explicitly calls for unattended operation, not on someone's pending contribution awaiting first review. If a scope's administrators are structurally unable to respond (see "zero-admin scopes" below), that's a staffing problem to surface, not something this workflow should paper over by deciding on their behalf.

**Zero-admin scopes:** if a scope has no administrators at all, every submission to it will `Stall` immediately and stay stalled — this is not a new failure mode this design introduces, it's the same governance gap `08-report-admin-access.ps1` already flags (CLAUDE.md rule 12). This workflow doesn't need its own separate handling for it beyond making sure `Stalled` items surface in reporting the same way zero-admin scopes already do.

**N is confirmed at 5 business days** (reminder at day 2–3).

### 3. Submitter leaves the company

Two different points in the flow are affected differently — this is not one failure mode, it's two:

**While `PendingApproval`:** no effect on the admin's decision process at all; the admin still approves/rejects/redirects/returns normally. The only affected step is the **outcome notification** at the end (`Approved`/`Rejected`/`Redirected`-follow-up don't need to reach the submitter to complete). If delivery fails (disabled mailbox, disabled Teams account), that's logged (`OutcomeNotificationFailed` in history) and the deciding admin is told delivery failed, so a human knows to route the information another way if it matters (e.g., through an HR offboarding process) — this workflow does not attempt to solve notification delivery to departed employees itself.

**While `ReturnedForCorrection`:** this is the state that actually depends on the submitter doing something, so a departed submitter genuinely blocks progress — nobody will ever resubmit. Rather than silently waiting out the full M-day SLA for someone who will never act, detecting the submitter's account is disabled (`SubmitterActive` flips to No — see data model) triggers **immediate** escalation to the current scope's `administrator` group, skipping the timer: the item becomes available for an admin to explicitly `Approve as-is`, `Reject`, or `Withdraw on the submitter's behalf`. This is the same three-way decision the N-day escalation eventually offers, just triggered by a different signal (departure, not elapsed time) and immediately rather than on a delay, since waiting serves no purpose once nobody can act.

**Detection mechanism:** there is no real-time "user disabled" event wired into this system. `SubmitterActive` is refreshed by a periodic check (same operational pattern as `15-detect-drift.ps1` — a scheduled read of live Entra state, not an event subscription), so detection has the same latency characteristics as everything else in this project that depends on a scheduled sweep rather than a webhook. This is a **known, accepted latency**, not a gap unique to this feature.

### Other edge cases worth naming (not explicitly requested, but real)

- **Concurrent admin actions on the same item.** Two members of the same `administrator` group could try to act on the same submission at once. This is resolved by relying on Power Automate's native "Start and wait for an approval" behavior when multiple people are assigned: the first response completes the approval step and the flow proceeds; anyone else opening the same approval request sees it already actioned. No bespoke locking needed — this is the same mechanism FR-6d already specifies for accept/reject, just also covering redirect and return-for-correction as additional response options on the same approval card.
- **Invalid or hallucinated destination scope at submission time.** Handled upstream of this state machine entirely: the scope suggestion is a constrained picker (Multiple Choice, same FR-5 guided-UI pattern already used elsewhere), not free text the agent has to validate — a `PendingApproval` item is never created against a scope that doesn't exist in `ia-config.yaml`.
- **File fails the text-format restriction.** Also upstream and out of scope here — per FR-10's existing mitigation, the Attachment question rejects a non-text file before anything is forwarded to this workflow at all. This workflow's `Submit` event assumes the file already passed that gate.
- **Scope removed from `ia-config.yaml` while an item is mid-flight.** Rare enough not to warrant a dedicated state; treated as a manual/out-of-band resolution (someone with residual access redirects it or withdraws it) rather than an automated path.
- **Reopening a closed item.** `Withdrawn`, `Rejected`, and `ExpiredNoResubmission` are all genuinely terminal — there is no "reopen" transition. A submitter who wants to try again submits fresh, getting a new `SubmissionId`. The new `Submissions` row can optionally reference the old one (`PriorSubmissionId`) purely for audit continuity, but the two are independent workflow instances.

## Data model for the audit trail

Two SharePoint lists, **provisioned per scope** (siblings to the four lifecycle libraries in each scope's site), not one global list. This mirrors the same structural decision already made for lifecycle libraries and Entra groups: a scope's `administrator` group needs Full Control over its own scope's workflow data and nothing else, and SharePoint has no clean way to do row-level security by scope inside one shared list without per-item permission breaking at a scale this project has already rejected once (that's exactly the "folders instead of libraries" mistake the lifecycle design avoids — see `sharepoint-ia-design.md`). A `Scope` column on a single global list would be metadata pretending to be a permission boundary, the same anti-pattern rule 1 already rejected for lifecycle state, applied here to workflow data instead of documents.

**Consequence of that choice:** a redirect must copy both lists' relevant rows into the destination scope's lists (and remove them from the source scope's), the same cross-site copy-then-delete pattern already accepted for the file itself in FR-6e's gap analysis — this is real added engineering cost, not free, and is called out here so it isn't a surprise at implementation time.

### List 1 — `WorkflowSubmissions` (current state, one row per submission, mutable)

The system-of-record the flow reads and writes to drive itself, and — with the column subset noted below — the same list FR-8b's metadata-lookup Action queries.

| Column | Type | Notes |
|---|---|---|
| `SubmissionId` | Text (indexed) | Stable GUID, the correlation key used everywhere else. Assigned once at `Submit`, never reassigned — even across a redirect, this value is what makes "the same submission" traceable. |
| `Title` | Text | Submitted file's display name/subject. |
| `SuggestedScope` | Text (scope path) | **Current** target scope — mutated on redirect. |
| `OriginalScope` | Text (scope path) | First-suggested scope, immutable, set once at `Submit`. Lets a report answer "how often does content end up somewhere other than first suggested" without walking history. |
| `Status` | Choice | One of the six states above. |
| `EscalationLevel` | Choice: `None` / `Reminded` / `Stalled` | Orthogonal to `Status` — see "SLA and escalation." Reset to `None` whenever `Status` changes. |
| `SubmitterUpn` | Person | SharePoint Person fields degrade gracefully (show stale display info) for a disabled account, which is adequate here — this workflow doesn't need a live directory lookup on every read. |
| `SubmitterActive` | Yes/No | Refreshed by the same periodic sweep pattern as `15-detect-drift.ps1`. Drives the submitter-departure escalation. |
| `SubmittedDate` | DateTime | Set once, at `Submit`. |
| `LastActionDate` | DateTime | Updated on every transition — the anchor both SLA timers (N-day admin, M-day submitter) measure from. |
| `CurrentLibraryPath` | Text | Where the file physically lives right now (site + library) — lets the flow act on it without re-deriving the path from `Status` + `SuggestedScope` every time. |
| `DecidingAdminUpn` | Person, nullable | Set on a terminal or escalation decision. |
| `DecisionDate` | DateTime, nullable | |
| `LatestCorrectionComment` | Note, nullable | Convenience copy of the most recent correction comment for at-a-glance display; the authoritative full comment history lives in `WorkflowSubmissionHistory`, not here. |
| `RedirectCount` | Number | Drives the redirect-loop guard (cap: 5). |
| `PriorSubmissionId` | Text, nullable | Optional link when a fresh submission follows a terminal one for the same underlying content. |

**FR-8b Action column allow-list — enforced explicitly, not by convention:** the metadata-lookup Action (CLAUDE.md rule 4) may read only `Title`, `SuggestedScope`, `SubmitterUpn`, `SubmittedDate`, and `Status`. It must **never** read `LatestCorrectionComment` or anything from `WorkflowSubmissionHistory` — those can contain candid admin feedback about content quality, which is exactly the kind of free-text content-exposure risk rule 4 already drew a hard line against for the pending-content list ("no free-text abstract field, or the same content-exposure risk creeps back in"). Implement this as a genuinely separate, narrower view or a restricted-column API surface for the Action to query — not as an instruction to the agent to "only mention certain fields," which would repeat the exact soft-instruction reliability problem FR-8b's design note already rejected Option A for.

### List 2 — `WorkflowSubmissionHistory` (audit log, one row per event, append-only)

The actual accountability record — never updated in place, only appended to, matching the same evidentiary posture as the access-review reports (`08-report-admin-access.ps1`'s GDPR Article 5(2) framing).

| Column | Type | Notes |
|---|---|---|
| `SubmissionId` | Text (indexed) | Foreign key to `WorkflowSubmissions`. |
| `EventType` | Choice | `Submitted`, `Redirected`, `ReturnedForCorrection`, `Resubmitted`, `Approved`, `Rejected`, `Withdrawn`, `ReminderSent`, `EscalatedStalled`, `SubmitterDeparted`, `ExpiredNoResubmission`, `OutcomeNotificationFailed`. |
| `EventDate` | DateTime | |
| `ActorUpn` | Person, nullable | Null for system-generated events (`ReminderSent`, `EscalatedStalled`, `SubmitterDeparted`). |
| `FromScope` / `ToScope` | Text, nullable | Populated only for `Redirected`. |
| `FromStatus` / `ToStatus` | Choice, nullable | Populated for every state-changing event — this is what makes the list a genuine transition log, not just a timestamped comment feed. |
| `Comment` | Note, nullable | The actual free-text content for `ReturnedForCorrection`/`Rejected`/redirect-rationale events. |
| `Detail` | Note, nullable | System detail for non-human events, e.g. the notification failure reason. |

## Relationship to existing scheduled controls

This workflow introduces two new things that want periodic, scheduled checking, in the same spirit as `15-detect-drift.ps1` being "the main ongoing control" for provisioning-state rot:

- The **`SubmitterActive` refresh** (per submission currently in `ReturnedForCorrection`) — a live Entra check, same pattern as `15`'s group/site existence checks.
- The **N/M-day SLA sweep** (flip `EscalationLevel`, send reminders, execute the `ExpiredNoResubmission` transition) — a scheduled comparison of `LastActionDate` against policy, not a live tenant check, so it's cheaper and doesn't depend on Graph/PnP connectivity the way drift detection does.

Whether these become their own scheduled script, a scheduled cloud flow, or a check folded into a future extension of `15-detect-drift.ps1` is an implementation decision, not a design one — flagged here only so it isn't lost.

## Decisions confirmed (2026-08-07)

1. **Static vs. Dynamic at approval:** confirmed — the admin chooses at approval time, defaulting to `ApprovedStatic`. Still worth noting: nothing in the request or existing docs defines the static/dynamic distinction *operationally* (what makes a piece of content one vs. the other) — that's a separate, still-open question for whoever owns that distinction; this decision only confirms *who* makes the per-file call and *when*, not the criteria they should use.
2. **Rejected file disposition:** confirmed — outright deletion from `PendingApproval` on `Reject`, mirroring `Withdrawn`. No quarantine/retention step for rejected files.
3. **N (admin SLA) = 5 business days**, confirmed, reminder at day 2–3. **M (submitter correction SLA) = 14 business days**, confirmed.
4. **Redirect cap = 5**, confirmed (revised up from the original proposed 3).

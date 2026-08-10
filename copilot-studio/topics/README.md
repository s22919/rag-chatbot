# Topics inventory

Topics are authored in the Copilot Studio maker portal, not as hand-written files — this is the requirements-to-topic map to build against, kept here so it survives outside any one person's memory of the maker portal's current state.

| Topic | Trigger | Requirement(s) | Behavior |
|---|---|---|---|
| Conversation Start | (system) | FR-9 | Renders the greeting Adaptive Card (`adaptive-cards/greeting-card.*.json`). Button values double as trigger phrases so typing works identically to clicking |
| Ask a question | `kb-ask-question` + generative orchestration | FR-11, FR-11a | Generative answers over reachable knowledge sources (`agent/agent-config.yaml`). Must explicitly state whether a grounded answer was found before presenting it — no silent fallback |
| No answer found | (generative-answers fallback) | FR-11, FR-12, FR-8b | Tells the user no approved answer exists, **deterministically calls the `pending_lookup` action** (not left to model discretion — see the FR-8b design note), then asks the user to submit a text file once they find the answer themselves |
| Submit a document | `kb-submit-document` | FR-6, FR-10 | Attachment question → extension/MIME validation (text-only, reject otherwise) → routes to the `file_submission` action → `kb_SubmissionIntakeOrResubmit` flow, called with `submissionId` blank |
| Resubmit after correction | `kb-resubmit-document` | FR-6f (adjacent) | Same Attachment question + validation as "Submit a document," but calls `kb_SubmissionIntakeOrResubmit` with the caller's existing `SubmissionId` (looked up the same way "Check submission status" does) rather than blank — same flow, not a separate one. See `docs/requirements/file-submission-workflow-design.md`'s `ReturnedForCorrection` state |
| Check submission status | `kb-check-status` | FR-7 (adjacent) | Looks up the caller's own pending submissions by identity (Teams SSO context — no separate login) |
| Help | `kb-help` | FR-5 | Re-renders the greeting card's option list |

## Implemented outside Copilot Studio, worth knowing when building these topics

The approval decision itself (Accept / Reject / Redirect / Return for correction), the admin/submitter SLA reminders, and the outcome notifications are **not** Copilot Studio Topics — they're Teams Approvals cards and Teams messages posted directly by the Power Automate flows in [`power-platform/solutions/KnowledgeAssistant/`](../../power-platform/solutions/KnowledgeAssistant/README.md). A Topic here only needs to (a) call `kb_SubmissionIntakeOrResubmit` and (b) look up status for "Check submission status" — it does not render or wait on any part of the decision itself.

## Not yet designed here

- Exact Adaptive Card / message wording for the "no answer found" and pending-lookup responses — draft against the fixed template in the FR-8b design note (`docs/requirements/fr-8b-pending-content-design-note.md`) before building the topic, don't freehand new wording into the generative layer.
- "Check submission status"'s exact SharePoint query against `WorkflowSubmissions` (filter by `SubmitterUpn`, which columns to surface) — the list schema exists (`ia-config.yaml`'s `workflow_lists.submissions`), the Topic logic querying it doesn't yet.

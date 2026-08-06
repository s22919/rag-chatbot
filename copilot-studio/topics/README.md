# Topics inventory

Topics are authored in the Copilot Studio maker portal, not as hand-written files — this is the requirements-to-topic map to build against, kept here so it survives outside any one person's memory of the maker portal's current state.

| Topic | Trigger | Requirement(s) | Behavior |
|---|---|---|---|
| Conversation Start | (system) | FR-9 | Renders the greeting Adaptive Card (`adaptive-cards/greeting-card.*.json`). Button values double as trigger phrases so typing works identically to clicking |
| Ask a question | `kb-ask-question` + generative orchestration | FR-11, FR-11a | Generative answers over reachable knowledge sources (`agent/agent-config.yaml`). Must explicitly state whether a grounded answer was found before presenting it — no silent fallback |
| No answer found | (generative-answers fallback) | FR-11, FR-12, FR-8b | Tells the user no approved answer exists, **deterministically calls the `pending_lookup` action** (not left to model discretion — see the FR-8b design note), then asks the user to submit a text file once they find the answer themselves |
| Submit a document | `kb-submit-document` | FR-6, FR-10 | Attachment question → extension/MIME validation (text-only, reject otherwise) → routes to the `file_submission` action → Power Automate approval flow |
| Check submission status | `kb-check-status` | FR-7 (adjacent) | Looks up the caller's own pending submissions by identity (Teams SSO context — no separate login) |
| Help | `kb-help` | FR-5 | Re-renders the greeting card's option list |

## Not yet designed here

- Exact Adaptive Card / message wording for the "no answer found" and pending-lookup responses — draft against the fixed template in the FR-8b design note (`docs/requirements/fr-8b-pending-content-design-note.md`) before building the topic, don't freehand new wording into the generative layer.
- The approval flow's Adaptive Card / Teams Approvals response options (Accept / Reject / Reassign / Return for correction) — see `docs/requirements/traceability-matrix.md` FR-6d/e/f for the mechanism (Power Automate Approvals with custom response options + a custom Graph-based cross-site move for reassignment).

# Topics inventory

Topics are authored in the Copilot Studio maker portal, not as hand-written files — this is the requirements-to-topic map to build against, kept here so it survives outside any one person's memory of the maker portal's current state. **Three exceptions** — see "Hand-authored topics" below.

| Topic | Trigger | Requirement(s) | Behavior |
|---|---|---|---|
| Conversation Start | (system) | FR-9 | **Hand-authored, see below.** Renders the greeting Adaptive Card (`adaptive-cards/greeting-card.*.json`) — short by design: one title line, one sentence on what the agent is for, four buttons (ask a question / submit a document / check submission status / help) whose values double as typed trigger phrases — then redirects into **Language preference** (below) before ending |
| Language preference | (internal — redirected into, no trigger phrase) | FR-2 | **Hand-authored, see below.** Restores a stored preference silently, or asks once and stores the answer |
| Change language | trigger phrases + semantic description | FR-2 | **Hand-authored, see below.** Explicit mid-conversation language switch |
| Ask a question | `kb-ask-question` + generative orchestration | FR-11, FR-11a | Generative answers, restricted to reachable knowledge sources only — general knowledge and web search both off, see `docs/requirements/grounding-configuration.md`'s Part 1. Every response opens with an explicit "Yes"/"No" declaration before any content — see that document's Part 2 and `agent/instructions.en.md`'s FOUND/NOT-FOUND DECLARATION section |
| No answer found | (generative-answers fallback, Tier A in `grounding-configuration.md`'s Part 2) | FR-11, FR-12, FR-8b | Sends the fixed reply specified in `grounding-configuration.md`'s Part 3 (EN/PL), **deterministically calls the `pending_lookup` action** (not left to model discretion — see the FR-8b design note), then invites the user to submit a text file once they find the answer themselves |
| Submit a document | `kb-submit-document` | FR-6, FR-10 | Attachment question → extension/MIME validation (text-only, reject otherwise) → routes to the `file_submission` action → `kb_SubmissionIntakeOrResubmit` flow, called with `submissionId` blank |
| Resubmit after correction | `kb-resubmit-document` | FR-6f (adjacent) | Same Attachment question + validation as "Submit a document," but calls `kb_SubmissionIntakeOrResubmit` with the caller's existing `SubmissionId` (looked up the same way "Check submission status" does) rather than blank — same flow, not a separate one. See `docs/requirements/file-submission-workflow-design.md`'s `ReturnedForCorrection` state |
| Check submission status | `kb-check-status` | FR-7 (adjacent) | Looks up the caller's own pending submissions by identity (Teams SSO context — no separate login) |
| Help | `kb-help` | FR-5 | Re-renders the greeting card's option list |

## Hand-authored topics — the three exceptions

[`conversation-start.topic.yaml`](conversation-start.topic.yaml), [`language-preference.topic.yaml`](language-preference.topic.yaml), and [`change-language.topic.yaml`](change-language.topic.yaml) are full Topic definitions, hand-authored as YAML — a deliberate exception to this directory's normal inventory-only rule, for the same reason CLAUDE.md rule 19 gives for hand-authoring the Power Automate flow JSON: the request explicitly asked for the topic definition itself, each time. Same caveat applies without softening: **unverified against a real tenant**, built from documented Copilot Studio YAML topic schema, not exported from a real agent. Do the reconciliation before trusting any of them — build one for real in the maker portal, open its Code view, diff against the file here, fix what's wrong. Each file's own footer comment flags its specific least-confident pieces (schema shape, system-variable names, entity wiring).

`conversation-start.topic.yaml` sends the greeting card, then unconditionally redirects into `language-preference` — that topic decides for itself whether to actually ask anything (see its header comment). The card content itself is **not** duplicated into the topic YAML — it's referenced from `adaptive-cards/greeting-card.en.json`/`greeting-card.pl.json`, which already existed and already satisfied every requirement (short, explains the agent's purpose, four buttons whose values double as typed keywords) before this topic file was written; see `conversation-start.topic.yaml`'s own comments for how the two language variants are selected (native per-language authoring, not a branch in the topic's control flow — there's nothing to branch ON yet at greeting time anyway, since the stored preference hasn't been restored until the very next step).

Full behavioral spec for language preference specifically — ask-once flow, why the store is a single global list and not per-scope, mid-conversation switching (including the deliberate boundary between "an explicit request to switch" and "one message that happens to be in the other language"), and what happens when the only relevant knowledge-base source is in the language the user isn't currently in — is in [`docs/requirements/language-preference-design-note.md`](../../docs/requirements/language-preference-design-note.md), not repeated here.

## Implemented outside Copilot Studio, worth knowing when building these topics

The approval decision itself (Accept / Reject / Redirect / Return for correction), the admin/submitter SLA reminders, and the outcome notifications are **not** Copilot Studio Topics — they're Teams Approvals cards and Teams messages posted directly by the Power Automate flows in [`power-platform/solutions/KnowledgeAssistant/`](../../power-platform/solutions/KnowledgeAssistant/README.md). A Topic here only needs to (a) call `kb_SubmissionIntakeOrResubmit` and (b) look up status for "Check submission status" — it does not render or wait on any part of the decision itself.

## Not yet designed here

- "Check submission status"'s exact SharePoint query against `WorkflowSubmissions` (filter by `SubmitterUpn`, which columns to surface) — the list schema exists (`ia-config.yaml`'s `workflow_lists.submissions`), the Topic logic querying it doesn't yet.

The "no answer found"/pending-lookup wording that used to be listed here as not-yet-designed is now specified — see [`docs/requirements/grounding-configuration.md`](../../docs/requirements/grounding-configuration.md)'s Part 3 for the exact fixed EN/PL text.

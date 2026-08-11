# Documentation index

Read [`../CLAUDE.md`](../CLAUDE.md) first — it's the compressed summary of every constraint below, kept up to date so it survives context compaction. This index is for finding the full reasoning behind any one of those constraints.

| Doc | Answers |
|---|---|
| [`adr/0001-teams-knowledge-assistant-platform.md`](adr/0001-teams-knowledge-assistant-platform.md) | Why Copilot Studio, not a declarative agent or a SharePoint-native agent — and what would flip that |
| [`adr/0002-archive-deletion-mechanism.md`](adr/0002-archive-deletion-mechanism.md) | Why a Purview retention label, not a retention policy or a Power Automate flow, implements the 90-day archive deletion |
| [`adr/0003-audit-record-retention.md`](adr/0003-audit-record-retention.md) | Why the submission/approval audit trail (`WorkflowSubmissions`/`WorkflowSubmissionHistory`) gets a longer retention period and disposition review ON — the opposite answer from ADR 0002, and why |
| [`information-architecture/sharepoint-ia-design.md`](information-architecture/sharepoint-ia-design.md) | Site/library topology, why folders are wrong for the lifecycle dimension, object counts |
| [`information-architecture/naming-conventions.md`](information-architecture/naming-conventions.md) | Site, library, and Entra group naming grammar |
| [`information-architecture/ia-config.yaml`](information-architecture/ia-config.yaml) | Machine-readable source of truth all provisioning generates from |
| [`requirements/traceability-matrix.md`](requirements/traceability-matrix.md) | Every functional requirement mapped to the M365 feature implementing it, with an honest gap analysis for the four that aren't natively supported |
| [`requirements/fr-8b-pending-content-design-note.md`](requirements/fr-8b-pending-content-design-note.md) | Why pending-approval content is surfaced via a metadata-lookup tool, not indexed for retrieval |
| [`requirements/file-type-restriction-design-note.md`](requirements/file-type-restriction-design-note.md) | The concrete text-format allow-list, why `.docx` doesn't qualify, and why the library-level restriction is a detective sweep, not a preventive gate |
| [`requirements/file-submission-workflow-design.md`](requirements/file-submission-workflow-design.md) | State diagram and full state list for submit → approve/reject/redirect/return-for-correction, edge cases (SLA timeouts, departed submitters, cross-scope redirects), and the two-list audit-trail data model — implemented as Power Automate flows, see [`power-platform/solutions/KnowledgeAssistant/README.md`](../power-platform/solutions/KnowledgeAssistant/README.md) |
| [`requirements/language-preference-design-note.md`](requirements/language-preference-design-note.md) | Ask-once/persist/honour design for FR-2's language preference, why the store is one global list instead of per-scope, mid-conversation switching, and what happens when the only relevant source is in the other language — implemented as two hand-authored Topics, see [`copilot-studio/topics/README.md`](../copilot-studio/topics/README.md) |
| [`requirements/grounding-configuration.md`](requirements/grounding-configuration.md) | Exactly which two maker-portal toggles restrict the agent to knowledge-sources-only, the three-tier found/not-found declaration mechanism (only one tier of which is actually guaranteed), the fixed EN/PL no-answer-found wording, and the honest residual hallucination risk after all of it is configured — not a "solved" writeup |
| [`cost-model/copilot-studio-agent-cost-model.md`](cost-model/copilot-studio-agent-cost-model.md) | Monthly cost at 50/200/500 users, both billing paths, and the Managed Environments licensing trap |

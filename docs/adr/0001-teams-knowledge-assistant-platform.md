# ADR 0001: Platform choice for the M365/Teams internal knowledge assistant

- **Status:** Accepted
- **Date:** 2026-08-06
- **Deciders:** [fill in — architecture/platform owner, Power Platform/Teams admin]

## Context

We are building an internal knowledge assistant, surfaced in Microsoft Teams, that answers questions grounded in organizational content and supports a file-submission capability. Three Microsoft-native platforms can host this: a Copilot Studio agent published to Teams, a declarative agent built with the Microsoft 365 Agents Toolkit, or a SharePoint-native agent. This ADR compares them and recommends one.

### Confirmed tenant/project facts

| Driver | Answer |
|---|---|
| Licensing posture | Org has both M365 Copilot seats and Copilot Studio / Power Platform premium capacity |
| Build/maintain ownership | Mixed — citizen-developer "makers" with occasional pro-dev support |
| File-submission intent | Uploading a file must **trigger a workflow** (e.g., approval or downstream processing), not just store the file |
| Knowledge source | A single SharePoint site/library, today |

### Open assumptions (not yet confirmed — flag before build)

- Expected message/user volume (affects Copilot Studio consumption cost at scale).
- Whether Dev/Test/Prod Power Platform environments already exist, or need to be stood up.
- Governance/admin-consent policy for custom connectors, API plugins, or Azure resources called from a flow.
- Any compliance/data-residency constraint on where file uploads or workflow state may be processed/stored.
- Whether the knowledge source is expected to expand beyond the single SharePoint site later.

These are treated as assumptions in the analysis below; they should be confirmed before implementation starts, since two of them (volume, source expansion) could shift the recommendation (see "Reversal conditions").

> **Note on timing:** All three surfaces are under active, fast-moving development by Microsoft. The comparison below reflects capability as commonly understood at time of writing (2026-08-06). Re-verify current feature parity — especially declarative-agent attachment/plugin handling and SharePoint-native agent configurability — against current Microsoft Learn documentation before finalizing the build.

## Options considered

### (a) Copilot Studio agent published to Teams

- **Conversation-flow control:** Full, explicit control via Topics — a visual dialog designer with trigger phrases, branching conditions, variables, and calls out to Power Automate flows, plugins, and connectors. Generative orchestration (generative answers) can be layered on top of or alongside deterministic topics, so you can force a specific multi-step flow where it matters and fall back to generative Q&A elsewhere.
- **Source control / CI-CD:** Workable but not git-native. The agent is a Dataverse-backed Power Platform solution. ALM is done via `pac` CLI (solution export/unpack/pack) plus Power Platform Build Tools in Azure DevOps or GitHub Actions, promoting unmanaged→managed solutions across Dev/Test/Prod environments. Unpacked solution components are text/YAML and can be diffed and PR-reviewed, but the experience is less clean than a pure code repo and some artifacts don't diff cleanly.
- **Licensing model:** Consumption-based — messages are metered against a tenant Copilot Studio / Power Platform premium capacity pool (with some allowance for users holding M365 Copilot licenses). Any premium connectors used in supporting Power Automate flows add Power Automate premium/per-flow licensing on top.
- **Custom greeting + file submission:** Both natively supported and mature. A Conversation Start topic can present an Adaptive Card greeting with clickable buttons routing to different topics. File submission uses the built-in Attachment question type inside a topic, which hands the file to a Power Automate flow — this is a first-class, well-documented pattern that matches "upload triggers a workflow" directly.

### (b) Declarative agent built with the Microsoft 365 Agents Toolkit

- **Conversation-flow control:** Limited and indirect. A declarative agent layers instructions, capabilities (knowledge sources, API plugins), and conversation starters on top of the Microsoft 365 Copilot orchestrator — Microsoft controls the actual turn-by-turn reasoning and dialogue management. You can strongly bias behavior through instructions, but you cannot force a deterministic multi-step wizard the way Copilot Studio topics allow; plugin/action invocation is LLM-mediated rather than guaranteed.
- **Source control / CI-CD:** The strongest of the three by a wide margin. The manifest, instructions, and any API plugin OpenAPI specs are plain text in a project folder — naturally git-diffable and PR-reviewable. The Agents Toolkit scaffolds GitHub Actions/Azure DevOps pipeline templates and per-environment config files out of the box.
- **Licensing model:** Seat-based — each end user needs an M365 Copilot license to use the agent (Microsoft has also introduced limited pay-as-you-go/metered access for non-seat users, but seat licensing is the primary model). Any external API/Azure resources the agent's plugins call (e.g., Functions, Logic Apps) incur separate Azure consumption cost.
- **Custom greeting + file submission:** Weak fit for both. "Conversation starters" render as suggested-prompt chips, not a true Adaptive Card greeting with arbitrary custom clickable branching. A deterministic "upload triggers a workflow" flow isn't a native manifest construct — it would require building and wiring an API plugin to an external Azure endpoint, with the orchestrator deciding when to invoke it rather than a guaranteed trigger. Achievable, but non-trivial engineering effort and less deterministic than Copilot Studio's native pattern. (A *custom engine agent* — also buildable with the Agents Toolkit but a materially different, fully code-controlled architecture outside this ADR's scope — would close this gap entirely at the cost of losing M365 Copilot orchestration and taking on full bot-framework engineering; worth a separate spike if flow control becomes the dominant driver later.)

### (c) SharePoint-native agent

- **Conversation-flow control:** Minimal to none by design. This is a thin instructions + starter-prompts layer over Copilot grounding retrieval, scoped to a site/library. It's built for "ask questions about this site's content," not for branching dialogs or orchestrated multi-step interactions.
- **Source control / CI-CD:** None, effectively. Agent configuration lives as metadata on the SharePoint site itself; there's no manifest export or promotion pipeline comparable to Power Platform ALM or a git repo. This is the weakest option by a wide margin.
- **Licensing model:** Simplest — included for users with M365 Copilot seats, no separate Copilot Studio consumption metering since it isn't a Copilot Studio artifact.
- **Custom greeting + file submission:** Not supported. There's no Adaptive Card greeting-with-buttons construct, and no bot-driven file-submission flow — a "file submission" here would just be a native SharePoint document upload, with no validation, branching, or workflow trigger attached to the conversation.

### Comparison summary

| Criterion | (a) Copilot Studio | (b) Declarative agent (Agents Toolkit) | (c) SharePoint-native |
|---|---|---|---|
| Conversation-flow control | Strong, explicit | Weak, LLM-mediated | Minimal |
| Source control / CI-CD | Workable (Power Platform ALM) | Strongest (git-native) | None |
| Licensing (given your tenant) | Covered, consumption-metered | Covered, seat-based | Covered, included |
| Custom greeting w/ clickable options | Native support | Prompt chips only, not true branching | Not supported |
| Custom file-submission → workflow | Native support (Attachment question + Power Automate) | Possible via API plugin, non-deterministic, higher effort | Not supported |

## Decision

**Recommend (a): Copilot Studio agent published to Teams.**

Rationale, weighted against the confirmed drivers:

1. Licensing is a non-issue — all three options are covered by existing tenant licensing, so it doesn't differentiate the decision.
2. The "mixed makers + occasional pro-dev" team profile matches Copilot Studio's target persona directly: makers own topics and flows day-to-day, and a pro-dev can build custom connectors or Azure Functions when a topic needs to call out to something bespoke.
3. Both hard functional requirements — a custom greeting with clickable options, and a file upload that deterministically triggers a workflow — are first-class, documented Copilot Studio patterns. The same requirements are only approximately achievable in (b) with real engineering effort and no flow-determinism guarantee, and are unsupported outright in (c).
4. The CI/CD gap relative to (b) is real but manageable: Power Platform solution ALM via `pac` CLI and Power Platform Build Tools gives a mixed team enough source-control discipline without requiring the full code-first workflow that a purely pro-dev team would want.

## Consequences

- We accept a less clean source-control/CI-CD story than a fully code-first build, mitigated by adopting Power Platform solution ALM (unpacked solutions in git, `pac` CLI, Build Tools pipeline) from day one rather than relying on manual export/import between environments.
- We accept consumption-based (message-metered) licensing rather than flat seat-based cost, so usage volume should be estimated and monitored against the Copilot Studio capacity pool to avoid surprise cost — see open assumption on expected volume.
- Any premium connectors used in the file-submission Power Automate flow may require additional Power Automate premium licensing — confirm during flow design.
- Environment strategy (Dev/Test/Prod) and admin-consent policy for connectors should be settled before build, since they affect how smoothly the ALM pipeline runs.

## Reversal conditions

This recommendation should flip if any of the following becomes true:

- **Team composition shifts to primarily pro-dev-led**, with strict git-based review as the dominant engineering discipline and less emphasis on maker-driven iteration → favors (b), accepting weaker deterministic flow control (or prompts a separate evaluation of a custom-engine agent, which trades Copilot orchestration for full code control).
- **The file-submission and custom-greeting requirements are relaxed** — e.g., "file submission" becomes just "let users drop a file in the library" with no workflow trigger, and the greeting becomes a couple of suggested prompts rather than branching buttons — combined with a firm commitment that the knowledge source stays scoped to exactly one SharePoint site → favors (c) for its near-zero setup and maintenance overhead.
- **Microsoft ships a native, deterministic greeting/flow construct for declarative agents** (plausible given current shipping pace) that closes the flow-control gap identified in this ADR → would make (b) the stronger choice overall, since it already wins on source control and CI/CD. Re-check this before build and periodically thereafter.
- **Actual usage volume makes Copilot Studio's message-based metering materially more expensive** than the seat-based cost of (b) at the same scale → favors (b) on pure cost grounds, independent of the flow-control tradeoff.

## Open questions to resolve before implementation

- Expected daily/monthly message volume, to size Copilot Studio capacity and estimate consumption cost.
- Dev/Test/Prod environment topology and who owns promotion approvals.
- Admin-consent policy for the connectors/Azure resources the file-submission flow will call.
- Any compliance/data-residency requirement affecting where uploaded files or workflow state are processed and stored.
- Whether the knowledge source is expected to grow beyond the single SharePoint site (would strengthen, not weaken, the case for (a) or (b) over (c), but worth confirming explicitly).

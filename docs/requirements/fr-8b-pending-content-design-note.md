# Design note: surfacing pending-approval content (FR-8b)

- **Date:** 2026-08-06
- **Resolves:** [FR-8b gap](traceability-matrix.md#fr-8b--flagging-that-a-source-is-unapproved-inside-the-bots-own-answer) — pending content usable by the agent, clearly flagged as unapproved.

## The two options

**A — Index pending as a knowledge source, instruct the model to warn.** Pending-Approval library is registered as a Copilot Studio knowledge source like any other. The model retrieves and synthesizes from it, and a system/source instruction tells it to prefix such answers with a warning.

**B — Don't index content, give the agent a metadata-lookup tool.** Pending-Approval documents are never indexed for retrieval. A SharePoint list (Title, Topic/Tags, Owner, SubmittedDate — metadata only, no body text) tracks submissions. The agent gets an Action that queries this list by topic and returns a templated response: *"A document that may answer this is awaiting approval by [owner]."* No document content ever enters the model's context.

## Comparison

| Dimension | A: indexed + instructed warning | B: metadata-lookup tool |
|---|---|---|
| **Reliability of the flag** | Not guaranteed. The warning is a soft instruction competing with every other instruction in context; it can be dropped when the answer blends pending with approved sources, or when the model paraphrases rather than quotes. This is the same mechanism the traceability matrix already flagged as unreliable. There's also a secondary UX problem even when it does render: prefixed disclaimers on otherwise-normal-looking answers are easy for users to skim past. | Structurally strong for the part that matters most: the response template is fixed, not model-composed, so *if* the tool fires, the disclaimer is guaranteed verbatim, not probabilistic. The remaining discretion is *whether* the model decides to call the tool — but that can be removed by wiring the call into the existing FR-11/FR-12 "no grounded answer found" fallback Topic as a deterministic step, rather than leaving it to the generative orchestrator's judgment. Do that, and both invocation and wording become guaranteed. |
| **Oversharing risk** | Real and independent of the flag-reliability problem. The model has the actual unreviewed document content in context — anything not yet approved (which may be pending for accuracy, sensitivity, or completeness reasons you don't control content-by-content) can be quoted or closely paraphrased into the answer, warning or not. | Structurally near-zero. The tool never has document content to leak — only title/topic/owner/date. Even an adversarial or persistent user prompting around the warning has nothing to extract, because nothing was ever fetched. Keep the list metadata-only (no free-text abstract field) to preserve this — an abstract field reintroduces a smaller version of the same exposure risk. |
| **Credit cost** | Full grounded-generative-answer cost against the pending library on top of whatever the approved-KB attempt already cost — the placeholder ~5-credit "tenant-graph-grounded" tier from the [cost model](../cost-model/copilot-studio-agent-cost-model.md), paid again. | Effectively free on top of the already-billed fallback turn: a deterministic list-query Action is a classic/topic-level step (~0 credits), not a second generative call. |

## Recommendation

**B.** It directly answers your stated concern — the disclaimer stops depending on the model choosing to follow an instruction, because it's no longer generated text at all, it's a fixed template applied to a deterministic lookup result. It also happens to win on the other two axes: materially lower oversharing risk (structural, not probabilistic) and lower credit cost. This is the same pattern already used elsewhere in this design — a library boundary instead of a metadata flag, a structural guarantee instead of a discipline-dependent one — applied here to the model's behavior instead of the URL topology.

**Implementation note:** don't add the Action as a free-floating tool and trust the orchestrator to reach for it. Wire it as an explicit step inside the existing "no answer found in approved KB" fallback Topic (already native, per FR-11/FR-12), so the pending-lookup call itself is guaranteed to fire, not just its output format.

**One scope check worth confirming with whoever owns this requirement:** B answers "does something relevant exist, and who owns it" — it does not let the user learn the pending content's substance through the bot at all. If the actual intent behind "usable by the agent" was closer to "give the user a preview of the content, clearly marked as unreliable," B doesn't do that — it's a narrower, safer capability than A's, not a strictly-better version of the same one. Worth a two-minute confirmation before this gets built, since it changes what "usable" means for FR-8b.

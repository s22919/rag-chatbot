# Grounding configuration: knowledge-sources-only + explicit found/not-found

- **Date:** 2026-08-11
- **Resolves (partially — see "Residual risk"):** [FR-11](traceability-matrix.md) (explicit found/not-found statement) and the configuration half of [FR-11a](traceability-matrix.md#fr-11a--absolute-prohibition-on-hallucination) (restricting generation to knowledge sources). **FR-11a itself stays ❌ Not natively supported in the traceability matrix — this document does not change that status, and says so explicitly in "Residual risk" below.**
- **Backs:** `copilot-studio/agent/instructions.en.md`/`instructions.pl.md`'s FOUND/NOT-FOUND DECLARATION section, `agent-config.yaml`'s `grounding_settings` block, and the fixed no-answer-found wording in `copilot-studio/topics/README.md`.

## Part 1 — the settings that restrict generation to knowledge sources only

Two conceptually separate controls, both in the Copilot Studio maker portal, both **outside this repo's reach** — no PnP/Graph/Power Platform cmdlet or API provisions either of them, so unlike almost everything else this repo automates, there is no script here that sets these for you. A human sets them by hand in the maker portal, and nothing currently checks that they stay set (see "Drift" below).

| # | Setting | Where (current best understanding — see caveat below) | Effect when OFF |
|---|---|---|---|
| 1 | **General knowledge** | Agent → Settings → Generative AI, on the Knowledge configuration surface. In current Copilot Studio this is typically presented as an explicit toggle governing whether generative answers may supplement retrieved content with the underlying model's own pretrained/world knowledge — sometimes shown as a togglable item alongside your added knowledge sources rather than a separate settings page. | The model may only use content actually retrieved from a registered knowledge source (this project's approved SharePoint libraries) to compose an answer. It may not fill a gap with anything it "knows" independent of retrieval. |
| 2 | **Web search / public content grounding** | Same Generative AI / Knowledge area, but a **separate** toggle from general knowledge — don't assume turning one off turns off the other. Also check that no "public website" knowledge source has been added under Knowledge sources; if one is added, this project's `05-register-knowledge-sources.ps1`-generated set is no longer the only thing feeding the agent. | The agent cannot browse or ground answers on the public internet. |

**Confirm the exact current labels and location against your live tenant before treating the table above as a click-path.** Copilot Studio's Generative AI / Knowledge settings surface has moved and been renamed across product revisions, and this repo has no live tenant to verify against — same posture this repo already takes toward every other maker-portal specific (the Topic YAML schema in `copilot-studio/topics/*.topic.yaml`, the connector operation IDs in the Power Automate flows). Do not deploy against a real tenant on the strength of this table alone; find the actual toggles, confirm their current names, and update this table once you have.

**Why both must be off, not just one.** They are different content-origin problems with the same symptom (an answer that isn't grounded in the approved corpus). General knowledge lets the model answer from what it learned during training — plausible-sounding, arbitrarily stale, and impossible to cite against a real document. Web search lets it answer from the live internet — potentially accurate, but not organizationally *approved*, and exactly what this whole IA design (lifecycle libraries, `agent_reachable` flags, CLAUDE.md rules 1–4) exists to gate. Leaving either one on defeats a load-bearing part of the design even if the other is correctly off.

**What this does NOT need to configure, because it's already handled structurally elsewhere:** *which* SharePoint libraries the agent can retrieve from. That's [rule 1 in `instructions-design-note.md`'s enforcement table](../../copilot-studio/agent/instructions-design-note.md) — Pending-Approval and Archive are never registered as knowledge sources in the first place (`05-register-knowledge-sources.ps1`, driven by `ia-config.yaml`'s `agent_reachable` flags), so there's nothing there to fall back to even with these two toggles both off. This document's two settings and that structural guarantee are three independent layers, not the same thing described twice — losing any one of the three doesn't fail safe on its own.

### Drift

Nothing in this repo detects if these two toggles get flipped back on after initial setup. `15-detect-drift.ps1` (CLAUDE.md rule 18) is this project's main anti-rot control, but it only reaches SharePoint/Entra/retention state via PnP/Graph/Compliance PowerShell — it has no path into Copilot Studio's own agent configuration at all. A maker who re-enables "general knowledge" while debugging something, and forgets to turn it back off, would not be caught by anything currently built. This is a real, unmitigated coverage gap, not a hypothetical one — flagged in CLAUDE.md's Open Items, not silently accepted.

## Part 2 — explicit found/not-found: three tiers, not one mechanism

The requirement ("the agent states up front whether the knowledge base contains an answer") is implemented by three different mechanisms with three different reliability levels. Collapsing them into "the agent now does this" would misrepresent how much of it is actually guaranteed — they're kept separate on purpose:

| Tier | Case | Mechanism | Reliability |
|---|---|---|---|
| A | Retrieval finds nothing at all above the relevance threshold | The native "no results found" fallback path (`copilot-studio/topics/README.md`'s "No answer found" topic) sends a **fixed, Topic-authored string** — see Part 3 below for the exact wording, now specified in both languages, closing the gap `topics/README.md` previously flagged as "not yet designed" | **Config-enforced for the wording itself** (it's a literal string, not model output) — but reaching Tier A at all is still the native relevance-threshold's probabilistic call (same FR-11 caveat the traceability matrix already carries: 🟡 Partial, not a deterministic boundary) |
| B | Retrieval finds something, but the model determines (during generation) that what it found doesn't actually answer the question | The model itself must open its reply with an explicit **"No"** statement, worded identically to Tier A's fixed string — see `instructions.en.md`/`instructions.pl.md`'s FOUND/NOT-FOUND DECLARATION section | **Instruction-following only.** There is no native hook here — this is generated text, and the model could fail to recognize a non-answer as a non-answer, same probabilistic risk as everywhere else in this table |
| C | Retrieval finds something the model uses to answer | The model must open its reply with an explicit **"Yes"** statement before presenting the answer and its citation(s) | **Instruction-following only.** Same as B — there is no configuration setting that forces this opener to appear; a model that ignores the instruction on a given turn produces an uncited-looking "Yes" or skips it, and nothing catches that except the evaluation harness (`evaluation/`) |

**The honest summary of Part 2:** only the literal *wording* of Tier A is a real guarantee. Whether the conversation reaches Tier A, B, or C at all — and whether the model's own "Yes"/"No" opener is even accurate once it's there — is the model's judgment call, all the way down. Building three tiers instead of one doesn't remove that; it makes clear which piece is load-bearing and which piece is asking the model nicely, so no one mistakes the whole feature for a guarantee because part of it happens to be one.

## Part 3 — the fixed Tier-A wording (closing `topics/README.md`'s open item)

The "No answer found" topic's fixed reply, assembled from three pieces — an always-shown opener, the existing FR-8b pending-lookup template (unchanged, now given its Polish counterpart for the first time), and an always-shown closing invitation to submit (FR-12):

**English:**
> No — I couldn't find an approved answer to this in our knowledge base.
>
> *(if `pending_lookup` finds a match)* A document that may answer this is awaiting approval by {owner}.
>
> If you find the answer yourself, feel free to submit it as a text file so it can be added for others.

**Polish:**
> Nie — nie udało się znaleźć zatwierdzonej odpowiedzi na to pytanie w naszej bazie wiedzy.
>
> *(if `pending_lookup` finds a match)* Dokument, który może zawierać odpowiedź, czeka obecnie na zatwierdzenie przez {owner}.
>
> Jeśli znajdziesz odpowiedź samodzielnie, możesz przesłać ją jako plik tekstowy, aby trafiła do bazy wiedzy dla innych.

The middle line is [`fr-8b-pending-content-design-note.md`](fr-8b-pending-content-design-note.md)'s existing template, reused verbatim (English) and translated here for the first time (Polish) — not re-derived, so there is exactly one place either language's exact wording is decided, this document, with `fr-8b-pending-content-design-note.md` and `topics/README.md` pointing here rather than each carrying their own copy. Tier B's model-generated "No" opener (Part 2) must match this opener's wording exactly — a model that improvises a different-but-similar "sorry, no answer" sentence has technically satisfied "say no" without satisfying "say it the way this project decided to say it," which matters for consistency across the two tiers and for anyone later grepping transcripts for this exact string.

## Residual hallucination risk — the honest assessment

Turning both Part 1 toggles off, and adding the Part 2 found/not-found declaration, changes what class of failure is possible. It does not make hallucination rare enough to stop worrying about, and it does not touch some failure modes at all. Stated plainly, not reassuringly:

1. **This closes off two entire *sources* of ungrounded content (the model's pretraining, the open web) — it does not make synthesis over the *remaining* source reliable.** Everything the model still does with correctly-retrieved, approved, on-topic content — reading it, summarizing it, combining passages from more than one document — is still a generative step, and generative steps can misstate, over-generalize, or subtly conflate what two different retrieved documents actually say, even when every word of the output can be traced back to *some* approved source. Disabling general knowledge and web search does not reduce this risk at all; it was never about content origin.
2. **The found/not-found declaration inherits the reliability of the thing it's declaring about.** A "Yes" opener is not evidence the answer is correct — it's the model's own claim that it thinks it found something, made by the same generative process that could also be wrong about the answer itself. A confidently-worded "Yes — the knowledge base has an answer: ..." followed by a subtly incorrect synthesis is a strictly *more* convincing wrong answer than an unlabeled one, because the explicit declaration reads as a quality signal to the user even though it isn't one. This is worth stating plainly because it's counterintuitive: a transparency feature can make a wrong answer more persuasive, not less, if the thing it's being transparent about is itself unreliable.
3. **Tier B (Part 2) is the weakest point in the whole design.** It depends on the model correctly recognizing, mid-generation, that retrieved-but-not-actually-relevant content doesn't answer the question — and choosing "No" instead of stretching the retrieved content into an answer anyway. There is no native mechanism backing this recognition; it is pure instruction-following, and the instruction is competing with the model's general tendency to be helpful and produce *an* answer rather than decline. This is the same tension the traceability matrix's FR-11a gap analysis already names ("the model can... answer fluently and confidently from a passage that's topically related but doesn't actually contain the answer") — Part 2 gives that failure mode a name and a place to be caught in a transcript review, it does not close it.
4. **Citations remain necessary but not sufficient**, per `instructions-design-note.md`'s existing row 3: a citation shows *which document contributed*, not that *every sentence in the response is actually supported by it*. Nothing in this task changes that.
5. **No automated verification that the two Part 1 toggles are actually set, or stay set** — see "Drift" above. A configuration change made correctly once and never checked again is a weaker guarantee than this document's confident table formatting might suggest on a skim.
6. **This is still, in total, a mitigation stack, not a fix.** [`traceability-matrix.md`'s FR-11a row](traceability-matrix.md#fr-11a--absolute-prohibition-on-hallucination) stays ❌ Not natively supported after this work — correctly. The residual risk stated there already ("a non-zero, not-quantifiable-in-advance probability of a fabricated or misattributed statement being presented to a user as if it were grounded fact, on any query, including ones answered from fully approved content") is unchanged by this document. What changed is the shape of the mitigation stack (two new configuration layers, one new instruction-governed declaration, one new fixed template), not the existence of the residual risk itself. Anyone tempted to describe this work to a stakeholder as "hallucination is now handled" is repeating the exact mistake CLAUDE.md rule 9 already prohibits — don't.

**The compensating control, restated because it's the only thing that actually catches failures 1–3 above:** `evaluation/`'s transcript-sampling harness. It exists specifically because none of the configuration or instruction work above can self-certify. A clean sampling pass means "no hallucinations caught this round" — never "hallucination-free" (`evaluation/README.md`, unchanged by this task).

## Open items

- Exact current menu path and toggle labels for both Part 1 settings — unverified against a real tenant, see the caveat under Part 1's table.
- No drift check exists for either Part 1 setting — see "Drift" above. A plausible future extension of `15-detect-drift.ps1` if Copilot Studio ever exposes agent configuration through an API these scripts could call; nothing today provides that surface.
- Whether Tier B's and Tier A's wording can be kept in sync automatically (today it's two places — this document and the model's own instruction text — kept consistent by hand, not by a shared source the way, say, `workflow_policy` values are shared between `ia-config.yaml` and the Power Platform solution's environment variables). A manual-sync risk of the same shape already flagged for that other pairing.

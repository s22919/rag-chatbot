# Design note: language preference (FR-2)

- **Date:** 2026-08-10
- **Resolves:** [FR-2](traceability-matrix.md) — "PL/EN, per user preference." The traceability matrix's original note for this row (native multilingual response, matching whatever language the user typed) covers the generative layer but never specified an actual *preference* — something asked once, stored, and honoured later. This note is that specification.
- **Backs:** [`copilot-studio/topics/language-preference.topic.yaml`](../../copilot-studio/topics/language-preference.topic.yaml), [`copilot-studio/topics/change-language.topic.yaml`](../../copilot-studio/topics/change-language.topic.yaml).

## The four things this needs to do

1. Ask the question once, not on every conversation.
2. Store the answer somewhere that survives past the current conversation — a new Teams chat with the same user next week must not re-ask.
3. Honour the stored choice for deterministic, Topic-authored text (greetings, fallback messages, this feature's own prompts), while still letting a user who switches languages mid-conversation be understood and responded to naturally.
4. Specify what happens when the only relevant knowledge-base document is in the language the user *isn't* currently using.

## Two things this deliberately does NOT try to do

- **Auto-detect a language switch from free text alone and silently update the stored preference.** A single message typed in the other language is treated as exactly that — one message in that language — not as a persistent preference change. Only an explicit act (a trigger phrase, or an utterance that's actually *about* changing language, not just phrased in a different one) updates the stored value. See "Mid-conversation switching" below for why silent auto-flipping was rejected, not just left out by oversight.
- **Route retrieval by language.** The stored preference never filters *which* documents the agent is allowed to retrieve — a Polish-preferring user asking about a topic that only has an English source should still get an answer from it (see "Cross-language sources" below), not a narrower, language-filtered non-answer. This mirrors the existing project stance that `metadata_columns.language` is "governance/reporting... not used for retrieval routing" (`ia-config.yaml`).

## Persistence: a new global SharePoint list, not per-scope

`docs/information-architecture/ia-config.yaml` gained an `agent_preferences.language` block, provisioned by the new `provisioning/scripts/19-provision-language-preference-store.ps1`:

| Field | Type | Purpose |
|---|---|---|
| `user_upn` | Text | Lookup key — the Teams-SSO-provided UPN. **Text, not `PersonOrGroup`.** Every other person-identifying column in this project (`submitter_upn`, `content_owner`) is `PersonOrGroup`, but this list's entire read/write path is an equality filter ("find the row for this UPN") executed by the agent itself, not a human browsing the list in the UI — a plain Text exact-match filter is a simple string comparison, where a `PersonOrGroup` filter means comparing against a claims-encoded value, an extra layer of indirection with no benefit here. If a human ever needs to browse this list and see resolved names instead of UPNs, that's a view/formatting concern, not a reason to change the storage type. |
| `preferred_language` | Choice `[pl, en]` | Same two-value choice list `metadata_columns.language` already uses, for consistency — this is the stored preference itself. |
| `set_date` | DateTime | When the ask-once topic first recorded a choice. |
| `last_confirmed_date` | DateTime | Updated on every write, including subsequent explicit changes — lets a future pass ask "should we re-confirm stale preferences" without new schema. |
| `source` | Choice `[Prompted, ChangedByUser]` | Distinguishes the ask-once answer from a later explicit change, for the same forward-looking reason as `last_confirmed_date` — not used by either topic's own logic today. |

**Why one global list, sited in the `org` scope (`/sites/kb-org`), and not a per-scope list like `workflow_lists`.** `workflow_lists` are per-scope on purpose — CLAUDE.md rule 19 and `ia-config.yaml`'s own comment block explain that submission/approval state is inherently scoped to wherever a document is going. A language preference has no such scoping: the same person has exactly one preference regardless of which scope's content they're asking about right now. Making it per-scope would mean 21 rows per active user instead of 1, and — worse — 21 independent copies of the same fact that could drift out of sync with each other, which is exactly the second-source-of-truth failure mode `ia-config.yaml`'s comment blocks keep calling out for other things (rule 6's lifecycle-state column, rule 7's per-department config duplication). A single list keyed by UPN is the structurally correct shape for a fact that is true about a *person*, not about a *scope*.

**Why the `org` scope's site specifically, rather than a new dedicated site.** The `org` scope already exists as this config's one supra-departmental site (`ia-config.yaml`'s `naming.site_url_template.org`) and already has an `administrator` group with Full Control there. Piggybacking avoids provisioning an entirely new site (and a new pair of Entra groups) for one four-column list. `Get-KbExpectedLanguagePreferenceListPermissions` (new function, `KbProvisioning.psm1`) hardcodes Full Control to the `org` scope's `administrator` group only — same pattern as `Get-KbExpectedWorkflowListPermissions`'s admin-only hardcoding, same reasoning: exactly one population (org-level support/admin) has any legitimate reason to browse this list directly; every department/team administrator has no reason to see another department's users' language choices.

**This list is not a knowledge source.** Never registered by `05-register-knowledge-sources.ps1`, not subject to `reachable_lifecycle_states` — it's agent runtime state, read and written by explicit deterministic Topic steps, the same category `workflow_lists` already occupies (queried by an Action, never retrieved as grounding content — CLAUDE.md rule 4's same reasoning, applied to a different kind of non-content data).

**Open item, flagged rather than solved here:** this list holds personal data (a UPN tied to a stated preference) and currently has no retention/deletion position, unlike `workflow_lists` (ADR 0003) or `lifecycle_libraries.archive` (ADR 0002). The data volume and sensitivity are both low — one choice value, no free text — but "low risk" isn't the same as "a considered position," and GDPR storage limitation (Art. 5(1)(e)) applies here too. Not built in this pass; a natural, small follow-up (most likely: delete a row if `Get-KbLibraryFileTypeFindings`-style tooling or a departure sweep confirms the user account no longer exists, reusing the `accountEnabled` check `kb_SubmitterSlaEscalationSweep` already does for a different purpose).

## Why native connector actions inside the Topic, not a 5th Power Automate flow

CLAUDE.md rule 19 already flags hand-authoring this solution's four flows as **"a deliberate, one-time exception"** to normal maker-portal-first ALM discipline, and says explicitly that "any future change to these 4 flows still goes through the normal maker-portal → export → unpack workflow" — i.e., don't reach for hand-authored flow JSON again by default. A four-column, single-row-per-user list's read/write needs (get-by-filter, create, update) are exactly what Copilot Studio Topics can call directly against the standard SharePoint connector (`GetItems` / `PostItem_V2` / `PatchItem_V2`) as native "Call an action" steps, with no custom flow in between. Using that native path here avoids reopening the flow-hand-authoring exception for a feature that doesn't need it.

## Ask-once flow

`copilot-studio/topics/language-preference.topic.yaml`, redirected into from the existing Conversation Start topic (see that file's header comment for the one-line addition needed there — not re-authored here in full, since it was never captured as a hand-written file to begin with; see `copilot-studio/topics/README.md`).

1. `GetItems` on `UserLanguagePreferences` filtered `UserPrincipalName eq <current user>`.
2. Found → `SetVariable Global.PreferredLanguage` from the stored value, end. This is the "persists across sessions" requirement: a returning user in a brand-new conversation never sees the question again.
3. Not found → ask once, in **both** languages in the same message (quick-reply choices "English" / "Polski"), since at this point the agent genuinely doesn't know which language to address the user in yet. Store the answer (`PostItem_V2`, `source = Prompted`), confirm in the language just chosen, end.

## Mid-conversation switching

Two layers, doing two different jobs:

- **Generative prose already matches the current message's language, per turn, natively — no new work.** This is the existing behaviour `copilot-studio/agent/agent-config.yaml`'s `languages.note` already documents ("Generative answers match whatever language the user typed in"). A stored EN preference does not force English prose onto a message the user just typed in Polish — the model already answers that one in Polish. This is the mechanism that makes "handling a user who switches mid-conversation" mostly a non-event for the parts of the response the model generates fresh.
- **`copilot-studio/topics/change-language.topic.yaml` handles the parts that AREN'T generated fresh per turn** — the stored preference driving deterministic Topic text (this feature's own prompts, the greeting, fallback messages) — and gives the user an explicit way to change it. Triggered two ways: fixed trigger phrases in both languages ("change language" / "switch to Polish" / "zmień język" / "po polsku proszę" / ...), **and** a trigger description for generative orchestration's semantic matching, so an in-context request that isn't one of the fixed phrases ("actually, could we do this in Polish?") is still recognised as *about changing language* rather than just being a Polish-language question that gets a Polish-language answer and nothing else. The boundary matters: the second path only fires for utterances that express an intent to change the ongoing language, not for every utterance that happens to be typed in the other one — see "Two things this deliberately does NOT try to do" above for why that boundary was drawn where it was drawn, not left to fall out however the semantic matcher happens to behave.
- Updating: `GetItems` by UPN → found → `PatchItem_V2` (`source = ChangedByUser`); not found (edge case: someone invokes "change language" before ever going through the ask-once flow) → `PostItem_V2` instead. Confirmation is sent in the **new** language, which is the user-visible proof the switch actually took.

## Cross-language sources — what happens when the only relevant document is in the other language

This was the specific open question: corpus is mixed PL/EN, and the only grounded match for a given question may not be in the language the user is currently in.

**The agent still answers from it.** Withholding a correct, grounded answer purely because of a language mismatch is not a real mitigation for anything — it would trade a solved problem (an answer exists) for an unsolved one (the user gets told nothing exists), which is a worse outcome than translating. `copilot-studio/agent/instructions.en.md` / `instructions.pl.md` gained a new **CROSS-LANGUAGE SOURCES** section (see those files) specifying:

1. Answer in the user's current-turn language regardless of the source document's language (consistent with the existing native per-turn matching described above).
2. Translate the grounded content, don't re-derive it — the answer is still built only from the retrieved source; translation is a presentation transformation of that grounded content, not new generated content, so it doesn't reopen the "never use general knowledge" grounding rule.
3. **Explicitly say the source is in the other language**, every time this happens, not just cite it. A citation link alone would send a Polish-reading user to click through to an English document with no warning — the flag has to be in the prose, not just implicit in whatever the citation happens to point at.

**Residual risk, stated plainly rather than glossed over:** translation is itself an imperfect operation — nuance, hedging, and precise terminology can shift in translation the same way meaning can shift in any paraphrase. This is a *different* risk from hallucination (the content is genuinely grounded; the risk here is translation fidelity, not fabrication) but it is not zero, and CLAUDE.md rule 9's posture applies here too: don't describe cross-language answers as equivalent-in-all-respects to same-language ones when talking to stakeholders. The explicit "source is in [language]" flag is also what lets a bilingual user catch a translation problem themselves, which is the same "let a human verify in one click" logic the citation requirement already rests on (see `instructions-design-note.md`).

## Enforcement: what's guaranteed vs. what depends on the model

Extending `copilot-studio/agent/instructions-design-note.md`'s existing framework to this feature specifically:

| Behaviour | Tier | Why |
|---|---|---|
| Asking only once, restoring silently thereafter | **Config-enforced** | The `GetItems`-then-branch logic is deterministic Topic control flow, not model discretion — the same structural guarantee category as the FR-8b pending-lookup template. |
| The stored preference driving greeting/fallback/this-feature's-own text | **Config-enforced** | Those strings are selected by Topic logic reading `Global.PreferredLanguage`, not generated per-turn. |
| Generative prose matching the CURRENT message's language | **Native, but not literally guaranteed** | This is the existing FR-2 native behaviour — very reliable in practice, but it's still the underlying model's judgment call each turn, same "native, not a hard guarantee" caveat the traceability matrix already applies elsewhere in this row. |
| Recognising an implicit ("let's do this in Polish") request to switch, via the trigger description | **Instruction-following / probabilistic** | Semantic trigger matching in generative orchestration is the same category of judgment call as FR-11's "found an answer or not" — reliable, not deterministic. A user who wants a guaranteed switch should use an explicit trigger phrase; this note doesn't oversell the semantic path as equivalent. |
| Translating and flagging a cross-language source (both parts) | **Instruction-following** | Same tier as everything else in `instructions.en.md`/`instructions.pl.md` — worded as directively as language allows, not a config-level guarantee. Falls under the same `evaluation/` sampling harness as the rest of that file's aspirational rows. |

## Open items

- The exact Copilot Studio Topic YAML schema (`kind: AdaptiveDialog`, trigger phrase/description property names, `Question`/`SetVariable`/`InvokeConnectorAction` shapes) is **unverified against a real tenant** — same posture, and same reconciliation-procedure remedy, as CLAUDE.md rule 19 already established for the Power Automate flow envelopes. See the two topic YAML files' own header comments for the specific pieces flagged least-confident.
- Which system variable actually exposes the Teams-SSO UPN inside a Topic (`System.User.PrincipalName` as written, vs. requiring an explicit Azure AD `GetUser`/`me` call) is unconfirmed — this repo already carries an equivalent flagged unknown for the Azure AD connector's `accountEnabled` field (`kb_SubmitterSlaEscalationSweep`); treat this as the same class of open question, not a new kind of risk.
- No retention/deletion position for this list yet — see the "Open item" under Persistence above.

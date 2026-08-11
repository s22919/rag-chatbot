# Requirements traceability matrix — M365/Teams knowledge assistant

- **Status:** Draft
- **Date:** 2026-08-06
- **Builds on:** [ADR 0001](../adr/0001-teams-knowledge-assistant-platform.md) (platform = Copilot Studio), [SharePoint IA design](../information-architecture/sharepoint-ia-design.md) (audience/lifecycle topology)

## Direct answer to your three flagged items

Confirming all three — none of them get softened by a workaround that actually satisfies the original wording:

1. **Absolute prohibition on hallucination — confirmed gap, and not a Microsoft-specific one.** No generative-AI-based system, Copilot Studio included, can guarantee zero hallucination. This isn't a missing feature Microsoft could ship later; it's a property of how generative models work. Anything sold to stakeholders as "solved" here is wrong.
2. **The agent flagging an unapproved source in its own answer — confirmed gap.** There's no deterministic hook in Copilot Studio's generative-answers pipeline that inspects which knowledge source contributed to a synthesized answer and force-injects a disclaimer based on that source's approval status. What exists is probabilistic, not guaranteed.
3. **Enforcing text-only formats at the point of chat upload — confirmed gap.** Teams' file-attachment picker is generic; Copilot Studio has no setting that filters it. Only post-hoc, after-the-file-already-arrived validation is native.

I found a **fourth gap you didn't ask about** that belongs in the same bucket — flagged in the matrix and gap analysis below (FR-6e: reassigning a file's destination group after upload).

## Traceability matrix

| ID | Requirement | Traces to | Support | Note |
|---|---|---|---|---|
| FR-1 | Built on Microsoft Copilot | Copilot Studio (platform decision, ADR 0001) | Foundational | Not a feature-gap row — this is the platform choice itself |
| FR-2 | PL/EN, per user preference | Generative answers' native multilingual response (per-turn) + a hand-authored ask-once/change Topic pair storing the preference in a new global SharePoint list (`ia-config.yaml`'s `agent_preferences.language`) | ✅ Native (composed) | Static Topic text needs per-language authoring; generative replies match the language the user typed in, natively. "Per user preference" specifically (asked once, persisted, honoured later) is composed on top via `copilot-studio/topics/language-preference.topic.yaml`/`change-language.topic.yaml` — see `docs/requirements/language-preference-design-note.md`. Verify Polish is on the current supported-language list at build time |
| FR-3 | Available as a Teams app | Copilot Studio → Teams channel publish, org app catalog | ✅ Native | Standard, first-class publishing path |
| FR-4 | Org-specific app; users identified via Microsoft account | Teams' built-in Entra ID sign-in + Copilot Studio's automatic Teams SSO context | ✅ Native | Identity arrives with the Teams session; no separate login topic needed |
| FR-5 | User-friendly UI for low-IT-literacy users | Adaptive Cards + guided Topics (Multiple Choice / Attachment question types) | ✅ Native (composed) | Not a single toggle — an outcome of using button-driven, guided dialog instead of free-text-only prompts throughout |
| FR-6a | KB split into general / department / team | SharePoint site-per-scope topology (IA design) | ✅ Native | Already designed |
| FR-6b | Each scope has its own administrators | Entra ID security groups (`*-administrator`) + SharePoint site owners (IA design) | ✅ Native | Already designed |
| FR-6c | Admins manage their group's membership | Entra ID delegated group ownership (My Groups self-service) | ✅ Native | Group owners manage membership without needing tenant-wide admin roles |
| FR-6d | Admin can accept / reject an uploaded file | Power Automate "Start and wait for an approval" with custom response options | ✅ Native | Mature, first-class capability |
| FR-6e | Admin can **reassign** the file's destination group | — | ❌ Not natively supported | See gap analysis. Different audience scopes are different SharePoint site collections by design (IA doc) — moving a file between them isn't a single native connector action |
| FR-6f | Admin can send the file back to the uploader for correction | Power Automate approval custom response branch + Teams/email notification | ✅ Native | Same mechanism as FR-6d, different response branch |
| FR-7 | Notification system alerts admin a decision is needed | Power Automate Approvals (native Teams Approvals app integration) + Outlook/Teams notification actions | ✅ Native | Approval requests surface in Teams automatically |
| FR-8a | Each scope subdivided into static/dynamic/pending/archive | SharePoint lifecycle libraries (IA design) | ✅ Native | Already designed |
| FR-8b | Bot's answer clearly flags when it drew on unapproved (pending) content | Metadata-lookup Action against a SharePoint list, wired into the FR-11/FR-12 fallback Topic | ✅ Resolved via design change | Gap in native indexed-source approach confirmed below; resolved by not indexing pending content at all — see [design note](fr-8b-pending-content-design-note.md) |
| FR-8c | Archive content deleted 3 months after posting | Microsoft Purview retention label, auto-applied on arrival, delete after 90 days | ✅ Native | Already designed |
| FR-8d | Archive is never used to answer | Structural: archive library is simply never registered as a Copilot Studio knowledge source | ✅ Native | A configuration state, not a special capability — enforced by the operating rule in the IA design |
| FR-9 | Fixed conversation-start greeting with clickable/typeable keyword options | Copilot Studio Conversation Start topic + Adaptive Card suggested actions / quick replies | ✅ Native | Button values set to match Topic trigger phrases, so typing works identically to clicking |
| FR-10 | Only text file formats accepted at upload | — | ❌ Not natively supported | See gap analysis |
| FR-11 | Bot explicitly states upfront whether an answer exists in the KB | Generative answers' configurable "no results found" fallback + citation display when a match is found, plus a required "Yes"/"No" opener on every response (`agent/instructions.en.md`'s FOUND/NOT-FOUND DECLARATION) | 🟡 Partial | The mechanism is native and first-class for the fixed not-found fallback string; the found/not-found *judgment*, and the "Yes"/"No" opener itself, are the model's probabilistic call, not a deterministic boundary. Full three-tier breakdown: [`grounding-configuration.md`](grounding-configuration.md)'s Part 2 |
| FR-11a | No hallucinated content presented as a grounded answer ("absolute prohibition on hallucination") | General knowledge and web search both disabled at the maker-portal level (`grounding-configuration.md`'s Part 1) removes two entire content-origin sources | ❌ Not natively supported | See gap analysis. Disabling general knowledge/web search closes off *where* ungrounded content could come from — it does not make synthesis over the remaining, correctly-retrieved content reliable; see `grounding-configuration.md`'s "Residual hallucination risk" section for the point-by-point honest assessment, written specifically so this row doesn't get read as more solved than it is |
| FR-12 | If no answer found, bot asks the user to submit one later as a text file | Base ask: Topic authoring on top of the FR-11 fallback path + the same Attachment question used for FR-10. Fuller implementation (opt-out, one-shot follow-up reminder, handoff into the submission workflow, frequency cap) is `no-answer-found.topic.yaml` + a 5th hand-authored flow (`kb_ContributionReminderSweep`) + a `kb_SubmissionIntakeOrResubmit` addition — see [`contribution-follow-up-design-note.md`](contribution-follow-up-design-note.md) | ✅ Native (base) / 🟡 Composed (the rest) | The base ask is a composition of already-native building blocks. The opt-out/reminder/handoff/cooldown are NOT native — they needed real Topic + flow logic, hand-authored the same way the language-preference and grounding-configuration work was |

## Gap analysis — the four "not natively supported" items

### FR-11a — Absolute prohibition on hallucination

**Why it's not supported, by anyone:** Grounding (RAG), system instructions ("only answer from the provided sources"), and citations all measurably *reduce* hallucination frequency. None of them, individually or combined, provide a hard guarantee. The model can still misstate a retrieved fact, blend two retrieved passages incorrectly, or answer fluently and confidently from a passage that's topically related but doesn't actually contain the answer. There is no "hallucination firewall" setting in Copilot Studio, Azure OpenAI, or any comparable platform — this is a property of how these models generate text, not a checkbox someone forgot to build.

**The only configuration that gets you to zero:** deterministic Topics only, no generative answers at all — i.e., not a RAG chatbot. That's not a real mitigation option here; it defeats the stated purpose (FR-11/FR-12 explicitly require answering open-ended questions against a knowledge base).

**Mitigation (reduces, does not eliminate):**
- RAG grounding restricted to approved libraries wherever possible (already the IA design's default).
- General knowledge and web search both disabled at the maker-portal level, closing off the two content-origin gaps outside the approved corpus entirely — see [`grounding-configuration.md`](grounding-configuration.md)'s Part 1 for the exact settings.
- Strict system instructions requiring the model to answer only from retrieved content and to say so explicitly, with a required "Yes"/"No" opener, when it can't — see that document's Part 2.
- Mandatory citations on every generated answer so a human can verify against the source in one click.
- Periodic sampling/audit of real transcripts specifically hunting for hallucination, not just user complaints (complaints undercount it — users often can't tell).
- User-facing framing that treats every answer as "here's what the KB says, verify against the source," not as an authoritative pronouncement.

**Residual risk — state this plainly to stakeholders:** a non-zero, not-quantifiable-in-advance probability of a fabricated or misattributed statement being presented to a user as if it were grounded fact, on any query, including ones answered from fully approved content. This has to be accepted as an ongoing operating risk, not signed off as "solved." **After the grounding-configuration work above, this residual risk is unchanged in kind, only narrower in source** — see `grounding-configuration.md`'s "Residual hallucination risk" section for the full point-by-point breakdown of what closing off general knowledge/web search does and does not fix, including the counterintuitive point that an explicit "Yes, I found this" declaration can make a wrong answer *more* persuasive, not less, since the declaration is itself generated by the same unreliable process as the answer it precedes.

### FR-8b — Flagging that a source is unapproved, inside the bot's own answer

**Why it's not supported:** Copilot Studio's generative-answers pipeline retrieves and blends content, then generates prose. There's no native post-generation hook that says "if any retrieved chunk came from the Pending-Approval library, force this sentence into the output." The built-in citation feature shows *which document* an answer drew on, but doesn't carry a semantic "and that document's approval status is X, react accordingly" rule into the generation step.

**A note worth surfacing on its own:** the requirement as written implies the chatbot is allowed to ground answers on Pending-Approval content at all, with a disclaimer as the safeguard. Worth confirming that's actually intended — grounding on unreviewed content is a real content-quality question independent of whether the disclaimer mechanism is reliable, and it compounds directly with the FR-11a hallucination risk (you'd be layering "might be wrong" with "and might be unreviewed, unreliably flagged as such").

**Resolved:** rather than mitigate around an indexed-and-instructed approach, the design changed shape — Pending-Approval is never indexed as a retrievable knowledge source at all. The agent instead gets a metadata-lookup Action against a SharePoint list (title/topic/owner/date only, no document body), wired as a deterministic step into the FR-11/FR-12 "no answer found" fallback Topic, returning a fixed template: *"A document that may answer this is awaiting approval by [owner]."* This removes both the flag-reliability problem (the disclaimer is a fixed template, not model-generated prose) and the oversharing risk (no document content ever enters the model's context) in one move. Full comparison against the originally-considered indexed+instructed approach, including the credit-cost difference and a scope caveat on what "usable" ends up meaning, is in the [FR-8b design note](fr-8b-pending-content-design-note.md).

**Residual risk:** with either mitigation short of full custom retrieval, some fraction of answers drawing on unapproved content will not carry a visible disclaimer, and a user has no way to tell the difference from an approved answer.

### FR-10 — Enforcing text-only formats at the point of upload

**Why it's not supported:** the file-attachment control a user interacts with in Teams is the platform's generic file picker (local file system or OneDrive picker) — it isn't rendered by Copilot Studio and Copilot Studio has no setting that constrains its allowed file types the way an HTML `<input accept=".txt">` would in a web form. Whatever the user picks gets transmitted to the bot; enforcement can only happen after that.

**Mitigation:**
- In the Attachment question's Topic logic, inspect the received attachment's file extension/MIME type immediately, and if it isn't a text format, reject with a clear message asking the user to re-upload as `.txt` before anything is forwarded to the approval flow or stored in SharePoint.
- For a stronger check than extension/MIME metadata (which only reflects what the file claims to be, not what it is), add a content-sniffing step in the Power Automate flow before the file lands in SharePoint — reading the first bytes to confirm it's actually plain text rather than a renamed binary.
- **A second, independent layer at the library itself** (added after this matrix was first written): `provisioning/scripts/14-verify-library-file-types.ps1` sweeps every lifecycle library and flags any file that doesn't match `ia-config.yaml`'s `file_type_policy` — the same allow-list this chat-upload check should use, so "text format" has one definition project-wide. This exists because the chat-upload check above only covers the Teams attachment path; a scope `administrator` uploading directly to SharePoint, or any future integration, bypasses it entirely. Full reasoning, the concrete allow-list, and why `.docx` doesn't qualify despite being XML-based: [file-type-restriction-design-note.md](file-type-restriction-design-note.md).

**Residual risk:** the file still reaches Teams/bot infrastructure before rejection (it isn't prevented, only caught) — acceptable for a format-hygiene control, but worth naming if there's any assumption that non-text content simply can't reach the pipeline. Extension/MIME-only checking can be defeated by a renamed file; the content-sniffing add-on closes most of that gap but adds a flow step to build and maintain, and still isn't a formal guarantee against a well-disguised payload. The library-level sweep is reactive, not preventive, for the same structural reason: SharePoint Online has no native per-library upload gate at all (confirmed while researching this addition, not assumed) — see the design note's "what this does not cover" section for the full list of gaps, including the time window between upload and the next sweep.

### FR-6e — Admin reassigns a file's destination group after upload

**Why it's not supported:** this one is a direct consequence of our own IA design, not a generic Copilot Studio limitation. Audience scopes (general/department/team) are separate SharePoint site collections specifically so permissions resolve cleanly to per-scope Entra groups (see IA design). That's the right call for the permission boundary — but it means "change the destination group" is a **cross-site-collection file move**, and the standard SharePoint "Move file" connector action in Power Automate operates within a site collection, not across them. There's no single native connector action that relocates a file between two SharePoint sites.

**Mitigation:** build the reassignment as an explicit flow step using Microsoft Graph API calls (copy the file's content and metadata into the new destination site/library, then delete the original) inside the same Power Automate flow that already handles the approval response from FR-6d. This is buildable — it's a well-understood pattern — but it's custom flow logic authored specifically for this scenario, not a connector action picked off a shelf.

**Residual risk:** a hand-built cross-site copy+delete step is more failure-prone than a native move (partial failure could leave a file duplicated or, worse, deleted from the source without completing at the destination) — needs explicit error handling and probably a transactional-ish "verify copy succeeded before deleting original" pattern, which adds testing surface that a native action wouldn't require.

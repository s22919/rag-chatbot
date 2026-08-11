# Design note: contribution follow-up (FR-12)

- **Date:** 2026-08-11
- **Resolves:** [FR-12](traceability-matrix.md) — "if no answer found, bot asks the user to submit one later as a text file." The traceability matrix originally scored this "✅ Native | Composition of already-native building blocks, no new capability required" because the literal requirement is satisfied by a static invitation sentence in the no-answer-found fallback (`grounding-configuration.md`'s Part 3). This note is the fuller implementation requested afterward: the ask as an actual interaction, an opt-out, a follow-up reminder, and a handoff into the submission workflow — with an explicit frequency cap so none of it becomes nagging.
- **Backs:** `copilot-studio/topics/no-answer-found.topic.yaml`, the `kb_ContributionReminderSweep` flow, `kb_SubmissionIntakeOrResubmit`'s handoff addition, and `ia-config.yaml`'s `agent_preferences.contribution_opt_outs`/`contribution_follow_ups`/`contribution_followup_policy`.

## Four components, deliberately kept separate

1. **The request** — an interactive offer, not just a passive sentence, made at no-answer-found time.
2. **Opt-out** — two levels: declining once ("no thanks," no lasting effect) and declining permanently ("don't ask me again," a durable record).
3. **Follow-up mechanism** — an actual, later, one-time reminder if the user opted in and hasn't submitted anything by then.
4. **Handoff into the submission workflow** — when the user does submit, the system knows it (probably) answers an earlier unanswered question and closes the loop.

Each is a genuinely different kind of thing (a UI interaction, a durable preference, a scheduled process, a cross-flow link), which is why they're backed by four different mechanisms below rather than one feature that tries to do all of it — the same "distinct concerns get distinct mechanisms" discipline this project has applied everywhere else (e.g. `workflow_lists`' two-list split, `ia-config.yaml`'s comment on `contribution_opt_outs`/`contribution_follow_ups`).

## Why this does NOT reuse `UserLanguagePreferences` or extend it

Both are "facts about a user, stored globally, read by a Topic" — superficially similar to the language-preference list. Two new lists were built instead of extending that one, for the same reason `workflow_lists` didn't fold its two lists into `metadata_columns`: these are unrelated facts (a language choice vs. an opt-out flag vs. a specific unanswered question's follow-up state) that happen to share a storage *pattern*, not a storage *table*. Conflating them would also mean the already-shipped, already-flagged-as-unverified `language-preference.topic.yaml`/`change-language.topic.yaml` would need to change shape to accommodate columns they have no reason to touch — unnecessary churn on working (if unverified) code for no behavioral benefit.

## Persistence: two lists, both global, both in the `org` scope's site

| List | Cardinality | Written by | Read by |
|---|---|---|---|
| `ContributionOptOuts` | 0–1 row per user | `no-answer-found.topic.yaml` (permanent opt-out choice) | `no-answer-found.topic.yaml` (ask-time gate), `kb_ContributionReminderSweep` (send-time gate) |
| `ContributionFollowUps` | 0–N rows per user | `no-answer-found.topic.yaml` (Create, on opt-in), `kb_ContributionReminderSweep` (Update, Pending→Reminded/Cancelled), `kb_SubmissionIntakeOrResubmit` (Update, →Fulfilled) | Same three |

Both provisioned by `provisioning/scripts/20-provision-contribution-followup-store.ps1`, admin-only Full Control at the `org` scope (`Get-KbExpectedContributionFollowUpListPermissions`) — no department/team administrator has a legitimate reason to browse another department's users' opt-out status or the free text of their unanswered questions. `ContributionFollowUps.question_text` is user free text and carries the same exposure-risk posture as `WorkflowSubmissionHistory.comment` — never exposed to the FR-8b metadata-lookup Action.

## 1. The request

When `no-answer-found.topic.yaml` fires (after the fixed Tier-A message from `grounding-configuration.md`'s Part 3 is sent, unconditionally, as before), it decides whether to ALSO make an interactive offer:

- If the user has a `ContributionOptOuts` row → skip. No offer, no new UI, nothing — the static Tier-A sentence is all they see, same as before this feature existed.
- Else, if the user was already offered within `contribution_followup_policy.ask_cooldown_days` (30, see "Frequency cap" below) → skip the interactive offer this time too. This is the throttle: repeated no-answer-found events within the cooldown window don't repeat the ask.
- Else → present the offer: *"Would you like a reminder in about two weeks if you haven't submitted an answer to this by then?"* with three choices, not two — see "Opt-out" below for why a third option exists.

## 2. Opt-out — two levels, on purpose

- **"No thanks"** — declines this specific offer. No `ContributionOptOuts` row is written — the user is NOT permanently opted out. A lightweight `ContributionFollowUps` row IS written, though (`Status = Declined`, `RequestedDate = now`, no `RemindAfterDate` — no reminder is ever scheduled for it): this is what makes the cooldown actually work. Without recording *that* they were asked, only recording *what they said yes to*, a user who keeps saying "no thanks" would never accumulate a cooldown record and would be re-asked on every subsequent no-answer-found event — exactly the nagging this feature exists to prevent. A `Declined` row has no ongoing effect beyond the `ask_cooldown_days` window; once that window passes, a new no-answer-found event offers again, same as if it were the user's first time.
- **"Don't ask me again"** — writes a `ContributionOptOuts` row. Every future no-answer-found event skips the interactive offer for this user, permanently, with no cooldown involved at all (the cooldown only governs re-asking someone who *hasn't* opted out).
- **Opting out after already saying yes to a specific reminder** is handled too: `kb_ContributionReminderSweep` re-checks `ContributionOptOuts` live at send-time (not just once at ask-time), and cancels rather than sends if the user opted out in the meantime. An opt-out has to actually stop things already in motion, not just gate new requests — the same principle this project already applies to permission revocation (`11-assign-library-permissions.ps1` "also revokes what shouldn't be there, not just adds what's missing").
- **Not built: opting back in.** There's no chat command that deletes a `ContributionOptOuts` row — only a human with direct list access could reverse it. Flagged in Open Items, not silently omitted; a low-priority gap given the choice is opt-IN-hostile by design (declining costs the user nothing, so "I opted out by mistake and want back in" should be rare).

## 3. Follow-up mechanism

If the user says yes: `no-answer-found.topic.yaml` writes a `ContributionFollowUps` row — `QuestionText` (the user's own unanswered question, captured verbatim for context), `RequestedDate` = now, `RemindAfterDate` = now + `contribution_followup_policy.reminder_delay_days` (14, chosen to match `workflow_policy.submitter_correction_sla_days` for consistency rather than independently derived), `Status` = `Pending`.

`kb_ContributionReminderSweep` (new daily-recurrence flow, the 5th in the `KnowledgeAssistant` solution — see "Why a 5th hand-authored flow" below) sweeps `ContributionFollowUps` for `Pending` rows whose `RemindAfterDate` has passed. For each: re-check opt-out (see above); if still opted in, send a direct Teams message via the same `kb_SharedTeams`/`PostMessageToConversation` pattern the existing SLA-reminder flows already use (not Bot Framework proactive messaging — this project already has a working, precedented mechanism for "message a specific user outside a live conversation," reused here rather than inventing a second one); then set `Status` = `Reminded` unconditionally, whether or not the message actually sent.

**This is the core anti-nagging guarantee for the reminder itself: `Reminded` and `Cancelled` are both terminal.** The sweep never revisits a row twice. A user gets at most one reminder per accepted offer, ever — not a repeating nag until they respond.

## 4. Handoff into the submission workflow

When a user submits a document via the existing "Submit a document" topic → `kb_SubmissionIntakeOrResubmit` flow (fresh submissions only — `submissionId` blank, never a resubmission-after-correction), the flow now also:

1. Looks up `ContributionFollowUps` for that submitter with `Status` in (`Pending`, `Reminded`) — i.e., any outstanding offer, whether or not the one-time reminder has already fired.
2. If one exists, marks it `Fulfilled` and sets `LinkedSubmissionId` to the new submission's ID.

**Known imprecision, not a bug:** the lookup takes *any* outstanding follow-up for that user, not specifically the one that matches the question they're now answering. A user with two outstanding offers who submits one document will have only one of the two marked `Fulfilled` — there's no reliable way inside this flow to match "this file" to "that specific earlier question" (that would need semantic matching between the file's content and `QuestionText`, well beyond what a Power Automate flow does). Flagged in Open Items rather than solved with a heavier matching scheme that this feature's stakes don't justify.

## Frequency cap — the specific numbers, and why two, not one

Nagging has two different possible shapes here, so there are two different caps:

- **`ask_cooldown_days: 30`** — how often the *interactive offer itself* can be repeated to the same user, regardless of how many separate no-answer-found events happen in between. This is the one that actually prevents "gets asked to opt in on every single unanswered question, every day."
- **One-shot reminders (no numeric cap needed — structurally one-shot)** — how often a user who already opted in gets messaged about *that specific* request: exactly once, ever, per accepted offer, enforced by `Reminded`/`Cancelled` both being terminal states rather than by a repeat-count check.

Both `ask_cooldown_days` and `reminder_delay_days` are reasonable defaults chosen for this task, not independently confirmed the same way `workflow_policy`'s original values were (2026-08-07 sign-off per that block's comment) — same unconfirmed-placeholder posture as `escalation_decision_timeout_days`. If real usage data later shows 30 days is too aggressive or too lax, this is the one number to revisit; there's no other cap hiding elsewhere that would also need changing.

## Why a 5th hand-authored flow

CLAUDE.md rule 19 flags hand-authoring this solution's original 4 flows as "a deliberate, one-time exception" and says future changes should go through normal maker-portal ALM. Rule 21 already established the actual governing principle more precisely: hand-authoring is a repeatable, flagged exception specifically when *the request explicitly asks for the implementation* — which is what happened for the language-preference Topics, and what's happening here for `kb_ContributionReminderSweep`. A scheduled, unattended follow-up reminder cannot be expressed as Topic logic at all (Topics only run inside a live conversation turn); a flow is the only mechanism in this stack that can run on a schedule and message a user proactively, so implementing "a follow-up mechanism" as requested structurally required one. Same caveats as the other 4: unverified against a real tenant, same reconciliation procedure (`power-platform/solutions/KnowledgeAssistant/README.md`) before trusting it.

## What's genuinely new vs. reused

- **New:** two SharePoint lists, one flow, one hand-authored Topic (`no-answer-found.topic.yaml`, previously only described in prose — see `topics/README.md`), one addition to an existing flow (the handoff).
- **Reused, not reinvented:** the Teams direct-message pattern (`kb_SharedTeams`/`PostMessageToConversation`, already used by `kb_AdminSlaEscalationSweep`/`kb_SubmitterSlaEscalationSweep`), the org-scope-site pattern (`agent_preferences.language`'s existing precedent), the native SharePoint connector actions inside a Topic (`language-preference.topic.yaml`'s existing precedent, avoiding yet another flow for the Topic-side reads/writes), and the fixed Tier-A wording from `grounding-configuration.md` (untouched — this feature adds to what happens after that message, it doesn't change it).

## Open items

- No opt-back-in path — see "Opt-out" above.
- The handoff (component 4) links *any* outstanding follow-up for a submitter, not the specific one their submission actually answers — see that section.
- `kb_ContributionReminderSweep`'s OData date-literal filter (`RemindAfterDate le '@{utcNow()}'`) is unverified syntax — flagged in the flow's own `description` field; a wrong filter here fails open (returns too much) rather than failing loudly, so this is worth confirming before a real run, not after noticing reminders firing early or late.
- A failed reminder send is not separately logged anywhere — no `ContributionFollowUpHistory` audit list exists the way `WorkflowSubmissionHistory` does for the submission workflow. A deliberate scope simplification for this lighter-weight feature: the row still transitions to `Reminded` and is never retried, so the anti-nagging guarantee holds either way, but there's no record of *which* reminders actually landed versus silently failed. If that visibility ever matters (e.g. investigating why a user says they never got a promised reminder), this is the first thing to add.
- `ask_cooldown_days`/`reminder_delay_days` are unconfirmed defaults — see "Frequency cap" above.
- Same Topic-YAML-schema and system-variable caveats already flagged for every other hand-authored Topic in this repo apply to `no-answer-found.topic.yaml` too — see its own footer comment.

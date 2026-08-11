# Adaptive Cards

Adaptive Card 1.5 JSON for bot-authored UI, per FR-9 (fixed conversation-start greeting, clickable options that also work when typed) and FR-5 (user-friendly interface for low-IT-literacy users — button-driven navigation over free-text-only prompts).

## Convention

- `Action.Submit` buttons carry a stable, language-independent `data.trigger` value matching a Copilot Studio Topic trigger phrase (see `copilot-studio/topics/README.md`) — so the button and typing the same keyword produce identical behavior.
- One file per language, `<card-name>.<lang>.json`, sharing the same `trigger` values across translations. Only display text (`text`, `title`) changes between language variants — never the trigger data.
- New static bot-authored cards follow this same EN/PL pairing pattern — see `copilot-studio/agent/agent-config.yaml`'s `languages.note`.

## Files

| File | Purpose |
|---|---|
| `greeting-card.en.json` | Conversation-start greeting, English. Sent by `copilot-studio/topics/conversation-start.topic.yaml` |
| `greeting-card.pl.json` | Conversation-start greeting, Polish. Sent by the same topic — which language variant is used is resolved by Copilot Studio's own per-language authoring, not a branch in the topic's control flow |
| `approval-decision-card.template.json` | The admin approval-decision card — see below. This one is a **template** (Adaptive Card Templating `${...}` bindings), not a static card, and is English-only (an internal admin tool, not end-user-facing — breaks the EN/PL pairing convention above deliberately) |
| `approval-decision-samples/*.json` | Sample data payloads to expand the template against — see `tests/ApprovalDecisionCard.Tests.ps1` and `approval-decision-test-harness.html` |
| `approval-decision-test-harness.html` | Self-contained page that expands the template against a chosen sample and renders it live, using the official AdaptiveCards + AdaptiveCards.Templating SDKs |
| `tests/ApprovalDecisionCard.Tests.ps1` | Pester structural checks: every sample has every field the template binds to, the redirect/return-for-correction input shapes are correct, `$when` guards reference real fields |

## The approval-decision card

Built 2026-08-07 as a **standalone artifact** — card template + samples + test harness only. It is **not yet wired into any Power Automate flow.** `power-platform/solutions/KnowledgeAssistant/`'s `kb_SubmissionIntakeOrResubmit` and `kb_EscalationDecision` flows still use the Approvals connector's Custom Responses for the actual decision, chosen specifically for its native multi-assignee "first response wins" race resolution (see that solution's README). This card cannot express that natively — see "If/when this gets wired into a flow" below.

**Payload contract** (what a caller must supply — see `approval-decision-samples/*.json` for real examples):

| Field | Type | Notes |
|---|---|---|
| `submissionId` | string | Round-trips through every `Action.Submit`'s `data.submissionId`. |
| `title`, `fileName` | string | |
| `submitterDisplayName`, `submitterUpn` | string | |
| `suggestedScopeDisplayName`, `suggestedScopePath` | string | |
| `submittedDateDisplay` | string | Pre-formatted for display — the card does no date formatting itself. |
| `itemLink` | string (URL) | Used by the "Open file" button. |
| `fileExcerpt` | string | Pre-truncated by the caller (e.g. first ~500 characters / first N lines) — the card's `maxLines: 10` on the preview `TextBlock` is a client-side display safety net, not the actual truncation; don't rely on it alone for a very long file. |
| `fileExcerptTruncated` | boolean | Drives the "open the file to see the full contents" note. |
| `administeredScopes` | array of `{scopePath, displayName}` | **Must already exclude `suggestedScopePath`** — redirecting to the scope a submission is already in is meaningless. This is a caller responsibility, not something the template filters for you (verified by a dedicated test in `ApprovalDecisionCard.Tests.ps1`, but not enforced at render time). An empty array hides the Redirect action entirely (`$when`) rather than showing an empty picker. |

**Why this needs to be personalized per recipient, not one shared card:** `administeredScopes` depends on who's receiving the card — two admins of the same scope can administer different OTHER scopes too. Whatever eventually calls this template must resolve that per-admin, then render/post individually — it cannot post one card instance to a group the way the Approvals connector does today.

**If/when this gets wired into a flow:** posting individually to N admins forfeits the Approvals connector's native "first response wins" resolution for concurrent decisions. The chosen future approach (not yet implemented) is an **optimistic concurrency check**: post to each administering admin in parallel, and when any response arrives, check the `WorkflowSubmissions` item's `Status` is still `PendingApproval` before applying the decision — a late responder gets told the item was already handled instead of double-processing it. This avoids provisioning new infrastructure (a per-scope Teams channel was the alternative considered and rejected for now, since none exists anywhere in this project today).

## Testing the card

```powershell
Invoke-Pester adaptive-cards/tests/ApprovalDecisionCard.Tests.ps1
```

For a real visual render (Pester only checks structure, not that AdaptiveCards.Templating actually expands the template correctly or that the card renders):

```powershell
cd adaptive-cards
python -m http.server 8000
# then open http://localhost:8000/approval-decision-test-harness.html
```

The harness needs to be served over HTTP, not opened as a `file://` page — its `fetch()` calls for the template/sample JSON are blocked by browser CORS restrictions under `file://`. It also loads the AdaptiveCards SDKs from a CDN, so it needs internet access.

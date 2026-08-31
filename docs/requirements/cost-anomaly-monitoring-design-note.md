# Design note: cost-anomaly monitoring

- **Status:** Draft — depends on the same unconfirmed inputs the cost model already flags, plus a new one of its own (Application Insights event schema).
- **Builds on:** [`docs/cost-model/copilot-studio-agent-cost-model.md`](../cost-model/copilot-studio-agent-cost-model.md) (CLAUDE.md rule 10 — the credit-per-interaction rates this reuses are already flagged as unverified placeholders), [ADR 0001](../adr/0001-teams-knowledge-assistant-platform.md) ("usage volume should be estimated and monitored against the Copilot Studio capacity pool to avoid surprise cost").

## The problem this solves

Total monthly spend is the number everyone naturally watches, and it's the wrong one to *alert* on for a specific, real failure mode: **a change to the agent's configuration that silently multiplies the cost of a single response** — an extra grounding retrieval added per turn, an Action that now fires on every message instead of some, a retry loop, a second generative call where one used to suffice. None of these change how many people use the agent or how many conversations happen. All of them change how much a single conversation costs.

Total spend = (cost per conversation) × (conversation count). If a per-response cost regression lands in the same window as an unrelated dip in usage (a slow week, a holiday, seasonal variation — none of which anyone would think to correlate with a config change), the two effects can partially or fully cancel in the total-spend line. A dashboard watching total spend alone would show nothing remarkable, and the regression would only surface later, diluted across however many additional conversations happened before anyone noticed the trend by eye. **Cost per conversation is the metric that isolates the thing that actually changed** — it stays flat under normal volume fluctuation and moves specifically when a response got more expensive to produce.

This is why `monitoring/scripts/measure-cost-per-conversation.ps1` alerts on **cost per conversation against its own trailing baseline**, not on total spend against a fixed budget. Total spend monitoring (a separate, simpler thing — comparing this month's Admin Center capacity report against a budget line) still has a place; it answers "are we going to blow the budget," a different and also legitimate question. This design note and script answer "did something just get more expensive per response," which total spend cannot isolate on its own.

## What "cost per conversation" actually means here — and what it doesn't

There is no confirmed API for pulling actual Copilot Credits consumed, broken out per conversation or even per day, anywhere in this stack (same gap the cost model itself names — Copilot Credits consumption is visible in Power Platform Admin Center → Resources → Capacity → Copilot Studio, with no confirmed programmatic export). So this script does not report real currency. It reports two things, layered:

1. **Messages per conversation and Action invocations per conversation** — pulled from Application Insights, if the agent has Analytics → Application Insights enabled (a maker-portal toggle this repo does not provision). These are mechanically real: more messages and more Action calls are the direct drivers of more credit consumption, regardless of what the current credit-per-interaction rate actually is. A jump here is real evidence of a per-response cost change even before any rate is applied.
2. **Estimated credits per conversation** — messages per conversation × the cost model's blended-average credits/query figure (3.2, itself explicitly an illustrative placeholder per rule 10). This turns (1) into a single trend number for the anomaly threshold to compare against a rolling baseline. It is a relative signal for "did this change relative to how this agent has been behaving," not an audited spend figure — treat a reported number like "12.4 estimated credits/conversation" as directionally meaningful, never as a line item you'd reconcile against an invoice.

**What this does not do:** distinguish *which* interaction type (classic/ungrounded/grounded, per the cost model's unit table) drove an increase. Application Insights has no confirmed way to tell those apart in this agent's telemetry (see "Unverified" below), so the script applies one blended rate uniformly rather than fabricating a false precision. If an alert fires, the messages-per-conversation and actions-per-conversation figures in the same report are the more trustworthy signal for diagnosing *what* changed — the estimated-credits figure is what the threshold logic actually watches.

## Why a rolling baseline, not a fixed ceiling

A fixed "alert if cost-per-conversation exceeds $X" ceiling has to be re-tuned every time a legitimate product change happens — adding real grounding where there was none, or a deliberately richer response format, both raise cost per conversation on purpose and are not incidents. A rolling trailing-baseline comparison (`Get-KbCostAnomaly` — see `monitoring/scripts/lib/KbMonitoring.psm1`) adapts to gradual, intentional change and only flags a *sudden, out-of-trend* jump — which is what "feature creep silently multiplying cost" actually looks like: a discontinuity, not a slope. `MinBaselinePeriods` (default 3) exists so a still-warming-up history never produces a false anomaly verdict from noise — see `INSUFFICIENT_BASELINE` in the script's output.

## What's confirmed vs. unverified

| Piece | Status |
|---|---|
| Application Insights REST Query API (`api.applicationinsights.io`, api-key auth) | Confirmed, stable, documented Microsoft surface |
| The anomaly math (trailing mean, percent-over-baseline) | Standard statistics, no project-specific guesswork |
| The event names (`BotMessageReceived`, `BotMessageSend`, `ActionInvoked`) and the `conversationId` custom-dimension property this script's default KQL queries for | **UNVERIFIED against a real tenant** — conventional Bot Framework telemetry names, not confirmed for this specific agent's Application Insights integration. This is this design's single least-confident piece, in the same category as this repo's hand-authored Copilot Studio Topic YAML schema guesses. Confirm by enabling Analytics → Application Insights for the agent, generating a few real conversations, and inspecting one actual `customEvents` row before trusting `Get-KbDefaultConversationCostQuery`'s KQL verbatim. |
| The 3.2 blended-credits-per-message rate | Reused from the cost model, already flagged there as an illustrative placeholder (rule 10) — not re-confirmed here, inherits that status |
| A confirmed API for real total Copilot Credits consumption | Does not exist in this repo's knowledge — manual reconciliation against Power Platform Admin Center remains necessary; this script's numbers are a trend signal, not a replacement |

## Alerting

`Send-KbCostAlert` posts a generic JSON payload to an optional webhook URL (a Key Vault secret name, never a literal — CLAUDE.md rule 8) — no specific vendor (Teams/Slack/PagerDuty) is assumed, since none is confirmed as this project's actual incident channel; adapt the payload shape to whatever your organization actually uses. The webhook is additive: a GitHub Actions `::error::` annotation and a non-zero exit code (failing the scheduled `monitor-cost.yml` run) are the primary signal and need zero configuration.

## Related

[`monitoring/README.md`](../../monitoring/README.md), [`.github/workflows/monitor-cost.yml`](../../.github/workflows/monitor-cost.yml), CLAUDE.md rule 29.

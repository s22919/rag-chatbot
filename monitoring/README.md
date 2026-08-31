# Cost-anomaly monitoring

The operational counterpart to [ADR 0001](../docs/adr/0001-teams-knowledge-assistant-platform.md)'s "usage volume should be estimated and monitored against the Copilot Studio capacity pool" open assumption, and to CLAUDE.md rule 10's stance that the cost model's credit rates are unverified placeholders, not a solved budget line. See [`docs/requirements/cost-anomaly-monitoring-design-note.md`](../docs/requirements/cost-anomaly-monitoring-design-note.md) for the full reasoning — this README is the "what's here and how to run it" layer on top.

**The core idea:** alert on cost **per conversation**, not total spend. Total spend can look unremarkable even while a config change (an extra grounding call, an Action firing more often, a retry) silently multiplies the cost of every single response, if usage volume happens to dip in the same window. Cost per conversation isolates that regression instead of letting it hide in the total.

## What's here

| Path | Contents |
|---|---|
| `scripts/lib/KbMonitoring.psm1` | Shared module: Application Insights REST query + response reshaping, the per-conversation metrics calculation, the rolling-baseline anomaly check, and the alert webhook. See its own docstring for a confidence-level ranking of every function in it |
| `scripts/measure-cost-per-conversation.ps1` | **Implemented.** Queries Application Insights for a window, computes messages/actions/estimated-credits per conversation, compares against a local rolling history, and alerts on an anomaly |
| `reports/` | Output directory, including the rolling `cost-history.json` baseline. Gitignored except `.gitkeep` — same posture as `evaluation/reports/` |

## Prerequisites

- **Application Insights must already be enabled for the agent** in the maker portal (Settings → Analytics) — this repo doesn't provision that toggle, same posture as the Direct Line channel `evaluation/scripts/run-eval.ps1` depends on.
- `provisioning/environments/<Environment>.yaml`'s `monitoring:` block filled in: `app_insights_app_id` (the Application Insights *Application ID*, not the resource name — found in the resource's API Access blade) and `app_insights_api_key_secret_name` (a Key Vault secret NAME holding an API key created in that same blade, never a literal — CLAUDE.md rule 8). `alert_webhook_secret_name` is optional.
- `Install-Module powershell-yaml -Scope CurrentUser`, `Install-Module Az.KeyVault -Scope CurrentUser` with an active `Connect-AzAccount` context (or the OIDC-established context `.github/workflows/monitor-cost.yml` provides in CI).

## Running it

```powershell
monitoring/scripts/measure-cost-per-conversation.ps1 -Environment prod
```

Useful flags: `-WindowHours` (default 24), `-ThresholdPercent` (default 50 — how far above the trailing baseline counts as an anomaly), `-MinBaselinePeriods` (default 3 — no anomaly verdict is produced until this many historical points exist), `-DryRun` (prints the KQL it would run; makes no live call and reads no secret — **not** the same semantic as this repo's provisioning `-DryRun`, which computes a real diff before a write; this script never writes to the tenant at all).

## Before trusting a report from this

Read [`scripts/lib/KbMonitoring.psm1`](scripts/lib/KbMonitoring.psm1)'s own confidence-level ranking first. The single least-confident piece: the Application Insights event names and `conversationId` custom-dimension property `Get-KbDefaultConversationCostQuery` queries for are **unverified against a real tenant** — conventional Bot Framework telemetry naming, not confirmed for this specific agent. Confirm by inspecting one real `customEvents` row in the target Application Insights resource before trusting a clean (or an alerting) run.

The "estimated credits" figure this reports is a **relative trend signal**, not an audited spend number — there is no confirmed API in this repo for pulling actual Copilot Credits consumption. Reconcile against Power Platform Admin Center → Resources → Capacity → Copilot Studio periodically; don't treat this script's numbers as a replacement for that.

## Scheduling

`.github/workflows/monitor-cost.yml` runs this daily against `prod` (also dispatchable manually against any environment). The rolling baseline (`cost-history.json`) is persisted across scheduled runs via `actions/cache`, not committed to the repo — see that workflow's own comments for what happens if a cache entry is evicted (a graceful `INSUFFICIENT_BASELINE` result next run, not a wrong verdict).

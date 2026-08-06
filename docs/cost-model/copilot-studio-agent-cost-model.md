# Copilot Studio agent — monthly cost model

- **Status:** Draft — two inputs still need confirmation (marked below) before this is budget-ready.
- **Date:** 2026-08-06
- **Scope:** Copilot Studio agent messaging/consumption cost only. Does **not** include the Power Automate file-submission flow cost from [ADR 0001](../adr/0001-teams-knowledge-assistant-platform.md) — scope for that wasn't decided yet; see "Not modeled" below.

## Confirmed inputs

| Input | Value |
|---|---|
| M365 Copilot seat coverage | All modeled users (50 / 200 / 500) currently hold M365 Copilot licenses |
| Knowledge grounding | Single SharePoint site/library (per ADR 0001) |
| PAYG credit rate | ~$0.01 / credit |
| Prepaid capacity credit rate | ~$0.008 / credit |

## Open items — confirm before treating this as final

| Item | Why it matters | Status |
|---|---|---|
| Copilot Credits purchasing mechanism (prepaid capacity pack vs. Azure PAYG) | Determines which of the two rate columns below is your *actual* cost, not just a comparison | **Not confirmed** — modeled both |
| Managed Environments status on the target Power Platform environment | Can silently pull other environment occupants into premium licensing — see trap section | **Not confirmed** — flagged below |
| Exact Copilot Credits consumed per interaction type | Microsoft's per-action credit multipliers have changed more than once and vary by capability/model tier | **Not confirmed — see placeholder warning below** |

> ⚠️ **The credit-per-interaction figures in this model are illustrative placeholders, not verified current rates.** I don't have high-confidence current numbers for exact credits-per-action, and getting this wrong is exactly the kind of mistake that shouldn't ship in a real budget. Before using this for approval, pull the live per-action credit table from **Power Platform Admin Center → Resources → Capacity → Copilot Studio**, or the current Copilot Studio pricing page, and swap the two numbers in the table below. Everything downstream is a formula off those two cells, so correcting them corrects the whole model.

## Unit economics: cost per interaction type

| Interaction type | Illustrative credits/interaction | PAYG cost ($0.01/credit) | Prepaid cost ($0.008/credit) |
|---|---|---|---|
| Classic/topic-only step (deterministic dialog, no generative model call — e.g., greeting menu click, a file-submission wizard step) | 0 | $0.000 | $0.000 |
| Generative answer, no grounding (answered from general model knowledge or a short static knowledge source) | 1 *(placeholder)* | $0.010 | $0.008 |
| Generative answer **with tenant-graph grounding** (retrieval against the SharePoint site, then generation) | 5 *(placeholder)* | $0.050 | $0.040 |

Grounded answers cost more because they add a retrieval step (querying the SharePoint site via Microsoft Graph) on top of the generation call — that's the mechanical reason this line is priced above the ungrounded one, independent of the exact multiplier.

## Query mix assumption

A real knowledge assistant's traffic is a mix of the three interaction types above, not 100% of any one. Because this agent's whole purpose is Q&A grounded in the SharePoint site (per ADR 0001), the realistic mix is graph-grounding-heavy. Illustrative split, editable:

| Interaction type | Share of queries | Credits contributed |
|---|---|---|
| Classic/topic-only | 20% | 0.2 × 0 = 0.0 |
| Generative, no grounding | 20% | 0.2 × 1 = 0.2 |
| Generative, graph-grounded | 60% | 0.6 × 5 = 3.0 |
| **Blended average** | 100% | **3.2 credits/query** |

Blended cost per query: **$0.032 PAYG** / **$0.0256 prepaid**.

If your actual mix differs, recompute the blended figure from the unit table above rather than the matrix below — the matrix is just that number multiplied out.

## Monthly cost matrix

| Users | Queries/user/mo | Total queries/mo | Path (a): M365 Copilot, zero-rated | Path (b): Credits, PAYG | Path (b): Credits, prepaid |
|---|---|---|---|---|---|
| 50 | 5 | 250 | $0.00 | $8.00 | $6.40 |
| 50 | 20 | 1,000 | $0.00 | $32.00 | $25.60 |
| 50 | 50 | 2,500 | $0.00 | $80.00 | $64.00 |
| 200 | 5 | 1,000 | $0.00 | $32.00 | $25.60 |
| 200 | 20 | 4,000 | $0.00 | $128.00 | $102.40 |
| 200 | 50 | 10,000 | $0.00 | $320.00 | $256.00 |
| 500 | 5 | 2,500 | $0.00 | $80.00 | $64.00 |
| 500 | 20 | 10,000 | $0.00 | $320.00 | $256.00 |
| 500 | 50 | 25,000 | $0.00 | $800.00 | $640.00 |

**Your current position is path (a): $0/month direct Copilot Studio consumption cost**, since all modeled users hold M365 Copilot seats. The path (b) columns aren't hypothetical filler — they're the number that applies the moment any of the conditions below stop holding, so treat that column as your real exposure, not just a comparison.

### When path (a)'s $0 stops applying

Zero-rating for M365 Copilot-licensed users is generally scoped to usage that stays inside certain boundaries. Watch for:

- **New hires or contractors added to Teams before their M365 Copilot seat is provisioned** — their usage falls to Credits until licensed.
- **Guest/external users, or usage outside Teams/M365 surfaces** (e.g., agent embedded in a public-facing channel or website) — typically not covered by the M365 Copilot seat zero-rating, regardless of who built it.
- **Premium actions inside a triggered flow** (e.g., the file-submission Power Automate flow calling a premium connector) — these are billed under Power Automate/Power Apps licensing or their own connector metering, not the Copilot Studio message/credit meter, zero-rated or not. This is the "Not modeled" scope gap noted above.

If any of these apply at meaningful volume, blend path (a) and (b): $0 × (zero-rated share of queries) + path (b) rate × (remaining share).

## ⚠️ Managed Environments licensing trap

**Managed Environments** is a Power Platform governance capability (DLP enforcement, sharing limits, usage insights, solution checker enforcement, etc.), toggled per-environment in the Power Platform Admin Center. The trap:

- Managed Environments is a **premium capability** — it has historically required Power Platform premium licensing (e.g., Power Apps per-app/per-user, or an equivalent premium entitlement) to be present for the environment/makers it's enabled on.
- If this agent's environment is a **shared Dataverse environment** that also hosts other apps, flows, or makers, enabling Managed Environments for governance reasons on *this* agent can pull licensing requirements onto **everything else in that environment** — not just the agent you meant to govern. Teams have been surprised by an unbudgeted premium licensing need that traced back to a governance toggle flipped for an unrelated reason.
- This is exactly the kind of thing that changes with Microsoft licensing updates — **confirm current terms in the Power Platform Admin Center before enabling it**, don't rely on this note as current truth.

**Recommendation:** provision this agent (and its supporting file-submission flow) in its **own dedicated environment**, not a shared one. That way, any future Managed Environments decision — made for good governance reasons — is contained to this project and can't silently license-gate unrelated apps. Check the environment's current Managed Environment status and licensing requirement directly in Power Platform Admin Center → Environments → [environment] → Details, since you weren't sure of current status when this model was built.

## Not modeled (follow-up if needed)

- **Power Automate file-submission flow cost** (approval/downstream workflow triggered by file upload, per ADR 0001) — scope wasn't confirmed. If needed, this would add: flow-run consumption, any premium connector licensing, and possibly AI Builder credits if the flow does any AI-assisted processing on the file. Ask if you want this added as a second line item.
- **Power Platform premium licensing** if Managed Environments (above) ends up requiring it.
- **Overage/burst pricing behavior** if Credits capacity is exceeded mid-month under a prepaid pack — confirm with whoever owns the Azure/Power Platform billing relationship once the purchasing mechanism (open item above) is settled.

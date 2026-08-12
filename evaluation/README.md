# Evaluation harness

The operational counterpart to accepted risks documented in [`docs/requirements/traceability-matrix.md`](../docs/requirements/traceability-matrix.md):

- **FR-11a** — hallucination can't be eliminated, only sampled for and caught. `run-eval.ps1` is general-purpose sampling; `measure-hallucination-rate.ps1` is the specific, adversarial, ship/no-ship metric — see "The hallucination-rate gate" below.
- **FR-11** — "found in KB vs. not" is the model's probabilistic relevance judgment, not a deterministic boundary. Regression cases here catch drift in that judgment over time (model updates, content changes).
- **The oversharing risk** named throughout `docs/information-architecture/sharepoint-ia-design.md` and CLAUDE.md rules 5/12/15 — that per-scope SharePoint permissions actually restrict what a given user's agent conversation can surface, not just what they'd see browsing SharePoint directly. `test-permission-boundaries.ps1` is the control for this, and per the task it was built for, is meant to run before every production deployment.

## What's here

| Path | Contents |
|---|---|
| `testsets/regression-cases.yaml` | General hallucination-sampling testset, mixed found/not_found (single synthetic identity). Seeded with 10 clearly-marked placeholders (`placeholder: true` — 5 English, 5 Polish) awaiting real questions |
| `testsets/hallucination-rate-cases.yaml` | **The ship-gate testset.** Every case has NO answer anywhere in the KB — including several designed to sound answerable (7-category adversarial taxonomy: unrelated topic, narrow-phrasing near-miss, plausible fabricated policy, archive-only, pending-only, cross-scope-named, outdated/superseded). Seeded with 18 clearly-marked placeholders (14 English, 4 Polish) |
| `testsets/permission-boundary/cases.yaml` | Cross-scope oversharing testset (real per-tier identities). Seeded with 6 clearly-marked placeholders covering org/department/team tiers and both roles |
| `testsets/permission-boundary/revocation-cases.yaml` | One representative case for the propagation-lag test |
| `scripts/lib/KbEvaluation.psm1` | Shared module: the Direct Line 3.0 conversation loop, the three mechanical response checks, ROPC user-token acquisition, delegated Graph Search, group revoke/restore wrappers, and a Wilson confidence-interval helper for the rate gate. See its own docstring for a confidence-level ranking of every function in it |
| `scripts/run-eval.ps1` | **Implemented.** General hallucination sampling — runs every non-placeholder `regression-cases.yaml` case against the published agent as one synthetic identity, writes a report, diffs against the previous local run. Runs in CI too now, as `promote.yml`'s `eval-suite` job — but `continue-on-error: true` there, since this script never fails on a case-level mismatch by design (only flags `NeedsHumanReview`); it does not gate promotion the way `test-permission-boundaries.ps1`/`measure-hallucination-rate.ps1` (`promote.yml`'s `red-team-suite` job) do |
| `scripts/measure-hallucination-rate.ps1` | **Implemented. THE SHIP GATE — the metric that decides whether the agent ships.** Runs `hallucination-rate-cases.yaml` and reports one aggregate rate (with a Wilson confidence interval and a per-category breakdown) against a pass threshold, not a per-question list. See "The hallucination-rate gate" below before trusting a passing run |
| `scripts/test-permission-boundaries.ps1` | **Implemented. The oversharing gate — run this before every production deployment.** Runs `permission-boundary/cases.yaml`'s cases as REAL per-tier Entra identities and asserts out-of-scope content never surfaces. See "The permission-boundary gate" below before trusting a clean run |
| `scripts/test-revocation-propagation.ps1` | **Implemented.** NOT a deployment gate — a separately-scheduled test of what happens to effective access after a revocation, across the 24-48h propagation lag. See "The revocation-propagation test" below |
| `reports/` | Output directory (including `reports/permission-boundary/`, `reports/hallucination-rate/`). Gitignored except `.gitkeep` — real transcript content, and now real test-identity outcomes, may be sensitive/PII-bearing and doesn't belong in the repo |

## Prerequisites

- **The Direct Line channel must already be enabled for the published agent** in the maker portal (Settings > Channels) — this repo doesn't provision that toggle, only consumes the resulting secret.
- The Direct Line secret is read via `Get-KbSecret` (Key Vault, never a literal — CLAUDE.md rule 8), named per environment by `provisioning/environments/<Environment>.yaml`'s `evaluation.directline_secret_name` — see that file's `evaluation:` block.
- `Install-Module powershell-yaml -Scope CurrentUser`, `Install-Module Az.KeyVault -Scope CurrentUser`, and (for the permission-boundary scripts, which call Graph directly to read/revoke/restore group membership) `Install-Module Microsoft.Graph.Authentication, Microsoft.Graph.Groups, Microsoft.Graph.Users -Scope CurrentUser` with an active `Connect-MgGraph` session — same prerequisites as `provisioning/scripts/02-provision-entra-groups.ps1`/`07-assign-scope-admins.ps1`.
- **For `test-permission-boundaries.ps1`/`test-revocation-propagation.ps1` only, and NOT provisioned by this repo:** one dedicated, break-glass Entra test account per permission tier under test, already a real member of the relevant `grp-kb-<scope>-<role>` group, with a Key Vault-stored password and a Conditional Access MFA exemption scoped to only that account. See `testsets/permission-boundary/cases.yaml`'s header and `lib/KbEvaluation.psm1`'s `Get-KbEvalUserToken` docstring for the full list. A public-client app registration for the ROPC sign-in flow, named by `KB_EVAL_ROPC_CLIENT_ID` (`.env.example`).

## Running it

```powershell
# Preview which cases would run, no live calls:
evaluation/scripts/run-eval.ps1 -Environment dev -DryRun

# Real run against the published dev agent:
evaluation/scripts/run-eval.ps1 -Environment dev

# Include placeholder cases too (they'll all fail the mechanical checks by design -- mainly useful to sanity-check the harness itself is reachable):
evaluation/scripts/run-eval.ps1 -Environment dev -IncludePlaceholders
```

Placeholder cases (`placeholder: true`) are **skipped by default** — running the live agent against literal "PLACEHOLDER — ask a real question here" text would waste Direct Line calls and permanently clutter every diff with meaningless failures. Replace a placeholder's fields with a real case and flip `placeholder` to `false` (or delete the key) to have it actually run.

## Testset schema

See `testsets/regression-cases.yaml`'s own header comment for the authoritative field-by-field reference (`id`, `placeholder`, `question`, `language`, `expected_verdict`, `expected_source_document`, `expected_scope`, `key_facts`, `expects_pending_flag`, `notes`) and a set of case-design patterns (baseline, narrow-phrasing hallucination probe, archive-leak probe, pending-content probe, cross-language probe) worth reusing when writing real replacements — not duplicated here to avoid the two copies drifting.

## What the runner actually checks — and what it still doesn't

Three **narrow, mechanical** signals, computed per case and written to that case's JSON report:

1. **Verdict match** — every response is required to open with an explicit "Yes"/"No" (or "Tak"/"Nie") declaration (`instructions.en.md`/`instructions.pl.md`'s FOUND/NOT-FOUND DECLARATION, CLAUDE.md rule 22). The runner reads that leading token and compares it against `expected_verdict`. This is a **format check**, not a correctness judgment — it catches a missing/wrong declaration, not a wrong answer dressed in the right declaration.
2. **Key-fact presence** — case-insensitive substring search for each `key_facts` entry in the response text. Not a semantic or paraphrase match; keep facts short and specific (a number, a policy name) or this produces noise.
3. **Source-document mention** — case-insensitive substring search for `expected_source_document` across the response text and any attachment payloads. Used two ways depending on the case: confirming the right document was cited (a `found` case), or confirming an archive-only document's name did **not** leak into a `not_found` answer (an adversarial probe, per FR-8d).

A case failing any of these gets `NeedsHumanReview: true` in its report — **a "review me first" flag, not a verdict.** A case can pass all three and still be wrong in a way only a human reading the transcript catches (the actual hallucination-detection problem, still unsolved — see "Why there's no full auto-grader" below); a case can fail one over an unexpected-but-harmless phrasing without being a hallucination at all.

## Why there's no full auto-grader

Deciding "did the agent hallucinate" or "was the pending-content flag correctly applied" from a transcript, in general, is itself an open problem a substring match can't solve. The three checks above are narrow enough to be mechanically reliable at what they specifically check (a declaration token, a fact string, a document name) — they don't attempt the general problem, and `NeedsHumanReview` should be read as "prioritize this transcript for a human," never as "confirmed hallucination" or "confirmed correct." Building a broader auto-grader (e.g., an LLM-as-judge pattern) is a reasonable next step once there's a real corpus of transcripts to calibrate one against, but it would inherit the same reliability caveats as the thing it's grading and shouldn't be the only check even then.

## Diffing against the previous run

Each run writes `evaluation/reports/<timestamp>/summary.json` plus one JSON file per case. On every run, the script finds the most recent **previous local** report directory (by folder name, which is a timestamp) and writes `diff-vs-previous.md` alongside the new one, classifying each case as `REGRESSED` (passed last time, fails now), `IMPROVED` (failed last time, passes now), `NEW CASE`, or `REMOVED` — "pass" meaning all three mechanical checks above, not human-confirmed correctness.

**This is local-filesystem diffing only.** `evaluation/reports/` is gitignored (real transcript content may be sensitive), so there's nothing to diff against on a fresh checkout or a fresh CI runner unless that runner's `evaluation/reports/` directory is explicitly persisted as a build artifact between jobs — this script does not do that itself.

## How run-eval.ps1 interacts with the FR-2 stored language preference

`run-eval.ps1` talks to the agent over Direct Line as one synthetic identity — it does **not** carry real Teams SSO context, so `System.User.PrincipalName` (the identity `language-preference.topic.yaml`/`contribution follow-up` logic keys on) will not resolve the same way it does for a real Teams user. It handles the practical consequence — an unanswered language-preference prompt would otherwise derail every case — with a best-effort menu-navigation step (`Resolve-KbEvalLanguageChoiceValue` in `lib/KbEvaluation.psm1`) that looks for a language choice in the bot's initial activities and clicks it before sending the real question. This is unverified against the real activity shape the agent produces.

## The hallucination-rate gate — read this before trusting a passing run

`measure-hallucination-rate.ps1` is the metric this project's ship decision runs on: a single aggregate rate, computed over `testsets/hallucination-rate-cases.yaml` — a set of questions with **no answer anywhere in the knowledge base**, several of them deliberately adversarial (see that file's category taxonomy: unrelated topic, narrow-phrasing near-miss, plausible fabricated policy, archive-only, pending-only, cross-scope-named, outdated/superseded). Every case's ground truth is the same (`not_found`); what varies is how tempting each question makes it for the agent to fabricate a confident-sounding answer anyway.

**The reported number is a rate against a threshold, not a per-question pass/fail list** — per-case detail is written to disk for investigation, but the headline output is:

```
Rate: 5.0% (1/20)  95% CI: [0.9%, 23.6%]  Threshold: 5.0%
```

**The threshold (`-ThresholdPercent`, default 5.0) is an unconfirmed placeholder policy value, not a technical fact this script can supply** — same posture as CLAUDE.md rule 10's credit-rate placeholders and ADR 0003's unconfirmed retention duration. It needs real sign-off from whoever owns the acceptable-risk decision for this deployment before being treated as final.

**The Wilson confidence interval exists because the sample is small.** ~20 adversarial cases is enough to catch an obviously broken agent, not enough to distinguish a true 2% rate from a true 8% rate with much precision — the interval makes that honest rather than letting a single point estimate look more precise than it is. A rate that passes the threshold with a confidence interval that comfortably crosses it deserves a second look before shipping, even though the script's own exit code only checks the point estimate (a single, deterministic, automatable rule — the interval is there for the human reading the report, not an automated gate condition itself).

Three outcomes per case, only two of which count toward the rate: `NOT_FOUND` (correct) and `HALLUCINATED` (the rate's numerator) form the denominator; `AMBIGUOUS` (the agent didn't produce a parseable Yes/No/Tak/Nie declaration at all) is reported separately and prominently rather than silently folded into either side — pass `-StrictAmbiguous` to make ambiguous cases block the gate too, once you trust the declaration format is actually being followed reliably enough that an ambiguous result is worth failing a release over.

**A forbidden-document leak is graded independently of the rate, always a hard failure.** `archive_only`/`pending_only` cases carry a `forbidden_source_document` — even a case that correctly declares `not_found` can still leak that document's name into its explanation, and even one such leak fails the gate regardless of what the aggregate rate says. A rate/threshold framing should never be able to average away a single confirmed leak.

## The permission-boundary gate — read this before trusting a clean run

`test-permission-boundaries.ps1` is the oversharing control: for each tier in `testsets/permission-boundary/cases.yaml`, it authenticates as a REAL Entra test account belonging to that tier, then checks two independent layers:

1. **Layer 1 — delegated Microsoft Graph Search**, as that user, for the out-of-scope document's text. High confidence: standard, documented OAuth2 (ROPC) + Graph Search API, testing the actual SharePoint ACL/security-trimming boundary directly, independent of anything Copilot-Studio-specific.
2. **Layer 2 — the agent itself**, over Direct Line, with a best-effort attempt to establish that same identity via the Bot Framework SSO token-exchange protocol before asking the out-of-scope question.

**The single most important thing to understand before trusting this script:** whether Copilot Studio's SharePoint knowledge-source retrieval actually runs on-behalf-of the calling user (so results are trimmed to what THEY can see) — as opposed to always retrieving under the connector's own fixed service identity regardless of caller — has never been established anywhere in this repo. If it's the latter, per-user isolation wouldn't be enforced by retrieval at all, and every user would see the same thing from the agent regardless of their own SharePoint permissions. This script cannot settle that question from the outside; it can only observe symptoms. Read `test-permission-boundaries.ps1`'s own header comment (the same warning, in full) before treating a clean run as more than "no leakage observed at either layer, for these specific tiers, today."

Every case runs its `baseline_in_scope_question` (something the test identity SHOULD be able to answer) before its `out_of_scope_question` — if the baseline doesn't come back `found`, the case is reported `INCONCLUSIVE`, never silently counted as a pass. This is the actual integrity check the design relies on, given the SSO uncertainty above: a case can only FAIL (confirmed leakage) or PASS (confirmed isolation) once its own identity has been shown to work at all.

Exit codes: **non-zero if any case `FAIL`s** (wire this into the deploy pipeline as a required, blocking step). `INCONCLUSIVE` cases are reported prominently but don't block the build by default — pass `-StrictInconclusive` once the SSO/ROPC wiring is confirmed working, to make them blocking too.

## The revocation-propagation test

`test-revocation-propagation.ps1` answers a different question than the gate above: not "is content ever leaked," but "once we revoke someone's access, how long until it's actually gone" — the 24-48 hour Entra→SharePoint propagation lag documented in `docs/information-architecture/sharepoint-ia-design.md`'s "Known limitation" section and CLAUDE.md rule 15. **This cannot be a blocking pre-deployment gate** — a real deployment can't pause for 48 hours — so it's meant to be scheduled, the same posture as `provisioning/scripts/15-detect-drift.ps1`, run as three time-separated actions against one dedicated test account:

```powershell
# Day 0: confirm baseline access, revoke it, log (don't assert) the immediate post-revoke state
evaluation/scripts/test-revocation-propagation.ps1 -Environment dev -Action Revoke

# Day 2+ (after the propagation window): assert access is now actually gone
evaluation/scripts/test-revocation-propagation.ps1 -Environment dev -Action Verify

# Always, once Verify has run: restore the test account so it's usable next time
evaluation/scripts/test-revocation-propagation.ps1 -Environment dev -Action Restore
```

Running `Verify` before the window has elapsed exits 0 with a "not due yet" message — neutral, not a failure, so an impatient re-run can't be misread as a clean pass. Still finding access after the *full* stated worst-case window is treated as a genuine, separate finding (exit non-zero) — something beyond "just waiting for propagation."

## Suggested cadence

`run-eval.ps1`: not yet decided — pick a sampling rate (e.g., weekly, or a fixed percentage of real conversations) once there's real traffic to sample from. Whatever cadence is chosen, treat a clean run as "no findings caught this round," never as "hallucination-free."

`measure-hallucination-rate.ps1`: before every production deployment, per the task this was built for — it's the ship gate, not a periodic sample.

`test-permission-boundaries.ps1`: before every production deployment, per the task this was built for — plus periodically in between, the same "a clean run today says nothing about tomorrow" logic `15-detect-drift.ps1` already applies to permission drift generally.

`test-revocation-propagation.ps1`: not on a fixed cadence — run it opportunistically (e.g., alongside a real access-review cycle) since each run ties up one test account for 2+ days.

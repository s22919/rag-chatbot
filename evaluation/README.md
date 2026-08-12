# Evaluation harness

The operational counterpart to two accepted risks documented in [`docs/requirements/traceability-matrix.md`](../docs/requirements/traceability-matrix.md):

- **FR-11a** — hallucination can't be eliminated, only sampled for and caught. This harness is that sampling mechanism, not a guarantee.
- **FR-11** — "found in KB vs. not" is the model's probabilistic relevance judgment, not a deterministic boundary. Regression cases here catch drift in that judgment over time (model updates, content changes).

## What's here

| Path | Contents |
|---|---|
| `testsets/regression-cases.yaml` | The version-controlled testset. Seeded with 10 clearly-marked placeholders (`placeholder: true` — 5 English, 5 Polish) awaiting real questions. See the field reference and case-design patterns in that file's own header comment |
| `scripts/run-eval.ps1` | **Implemented.** Runs every non-placeholder case against the published agent over its Direct Line channel, writes one report per run, and diffs it against the most recent previous local run |
| `reports/` | Output directory. Gitignored except `.gitkeep` — real transcript content may be sensitive/PII-bearing and doesn't belong in the repo |

## Prerequisites

- **The Direct Line channel must already be enabled for the published agent** in the maker portal (Settings > Channels) — this repo doesn't provision that toggle, only consumes the resulting secret.
- The Direct Line secret is read via `Get-KbSecret` (Key Vault, never a literal — CLAUDE.md rule 8), named per environment by `provisioning/environments/<Environment>.yaml`'s `evaluation.directline_secret_name` — see that file's `evaluation:` block.
- `Install-Module powershell-yaml -Scope CurrentUser` (parses the testset) and `Install-Module Az.KeyVault -Scope CurrentUser` (secret resolution) — same prerequisites as the provisioning scripts.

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

## How this interacts with the FR-2 stored language preference

The harness talks to the agent over Direct Line, not Teams — it does **not** carry real Teams SSO context, so `System.User.PrincipalName` (the identity `language-preference.topic.yaml`/`contribution follow-up` logic keys on) will not resolve the same way it does for a real Teams user. `run-eval.ps1` handles the practical consequence — an unanswered language-preference prompt would otherwise derail every case — with a best-effort menu-navigation step (`Resolve-KbEvalLanguageChoiceValue`) that looks for a language choice in the bot's initial activities and clicks it before sending the real question. This is unverified against the real activity shape the agent produces; see that function's docstring in `run-eval.ps1` for what specifically is guessed.

## Suggested cadence

Not yet decided — pick a sampling rate (e.g., weekly, or a fixed percentage of real conversations) once there's real traffic to sample from. Whatever cadence is chosen, treat a clean run as "no findings caught this round," never as "hallucination-free."

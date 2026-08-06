# Evaluation harness

The operational counterpart to two accepted risks documented in [`docs/requirements/traceability-matrix.md`](../docs/requirements/traceability-matrix.md):

- **FR-11a** — hallucination can't be eliminated, only sampled for and caught. This harness is that sampling mechanism, not a guarantee.
- **FR-11** — "found in KB vs. not" is the model's probabilistic relevance judgment, not a deterministic boundary. Regression cases here catch drift in that judgment over time (model updates, content changes).

## What's here

| Path | Contents |
|---|---|
| `testsets/sample-questions.yaml` | Illustrative test cases — replace/extend with real questions once real KB content exists. Includes an adversarial archive-leak probe (`kb-005`) and a narrow-phrasing hallucination probe (`kb-004`) |
| `scripts/run-eval.ps1` | Stub — loads the testset and prints a dry-run plan. The actual Direct Line conversation loop isn't implemented; there's no live agent to test it against yet, and the Direct Line secret must come from Key Vault like every other credential in this repo |
| `reports/` | Output directory. Gitignored except `.gitkeep` — real transcript content may be sensitive/PII-bearing and doesn't belong in the repo |

## Why there's no auto-grader

Deciding "did the agent hallucinate" or "was the pending-content flag correctly applied" from a transcript is itself an open problem, not something a naive string match can do reliably. `run-eval.ps1` is designed to flag every case for human review rather than pretend to auto-grade correctness — building a good auto-grader (e.g., an LLM-as-judge pattern) is a reasonable next step once there's a real corpus of transcripts to calibrate one against, but it inherits the same reliability caveats as the thing it's grading and shouldn't be the only check.

## Suggested cadence

Not yet decided — pick a sampling rate (e.g., weekly, or a fixed percentage of real conversations) once there's real traffic to sample from. Whatever cadence is chosen, treat a clean run as "no hallucinations caught this round," never as "hallucination-free."

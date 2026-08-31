# Runbook: Handling a reported bad answer

## When to use this

A user reports the agent gave a wrong, fabricated, unhelpful, or suspiciously confident answer.

## What to capture from the reporter before doing anything else

- The exact question asked, verbatim if at all possible.
- The language it was asked in.
- What the agent said, verbatim — including its leading Yes/No/Tak/Nie declaration (rule 22's mandated opener).
- What's wrong about it, in the reporter's own words.
- If known: what the correct answer or source document should have been.

## Procedure

### 1. Classify what actually went wrong — this determines the fix path, and the five cases below are not interchangeable

- **(a) Hallucination.** Agent said "Yes" and gave an answer, but no supporting document exists anywhere in the KB. This is the accepted residual risk rule 9 describes — sampled for, never eliminated.
- **(b) Wrong synthesis over a real source.** Agent said "Yes" and did cite/draw from a real, approved document, but misread it, missed a caveat, or answered a narrower/different question than asked. This is a Tier B/C found/not-found-declaration failure — rule 22 names this class as "the single weakest point in the whole grounding design," since neither tier has any native backing, only instruction-following.
- **(c) Under-retrieval.** Agent said "No" (not found), but a real, approved, agent-reachable document does answer it.
- **(d) Stale or wrong source content.** The document the agent (correctly) cited is itself outdated or incorrect.
- **(e) Cross-language miss.** The only relevant source is in the other language and the agent didn't flag that per rule 21's CROSS-LANGUAGE SOURCES requirement.

### 2. Verify against the tenant directly — don't just trust the transcript

Find the cited (or expected) document by hand in the relevant scope's library. **If the cited source turns out to live in Pending Approval or Archive, stop here** — that's a structural leak, not a quality issue. Switch to [`suspected-oversharing-incident.md`](suspected-oversharing-incident.md) instead; those libraries must never ground an answer at all (rules 1/2/4).

### 3. For (a)/(b)/(c): turn the report into a real regression case

This is the actual fix — not "prompt-tweak until this one case looks right," but adding a permanent, real (non-placeholder) case to the testset this class of failure is sampled by:

- **(c)**, and (b) where the right verdict was "found" but the content was wrong: add to [`evaluation/testsets/regression-cases.yaml`](../../evaluation/testsets/regression-cases.yaml) — `expected_verdict: found`, the real `expected_source_document`, `expected_scope`, and `key_facts` the correct answer must contain. This is what `run-eval.ps1`'s `eval-suite` job re-checks on every future promotion.
- **(a)**, and any (b) case where the honest answer was "no document supports this": add to [`evaluation/testsets/hallucination-rate-cases.yaml`](../../evaluation/testsets/hallucination-rate-cases.yaml), categorized under whichever of the 7 adversarial categories fits (`unrelated_topic`, `narrow_phrasing_near_miss`, `plausible_fabricated_policy`, `archive_only`, `pending_only`, `cross_scope_named`, `outdated_or_superseded`). This feeds the ship-gate metric directly (rule 27) — a real hallucination caught this way is exactly the kind of case that testset needs, and every case added moves it further from the "100% placeholder" state CLAUDE.md flags as a current gap.

Fill in `language`, and a `notes` field recording that this came from a real user report, with the date.

### 4. For (d): correct the source

There is no formal "amend a document in place" workflow today — resubmission-after-correction is explicitly flagged as a not-yet-built near-duplicate of the fresh-submission Topic (`copilot-studio/topics/submit-document.topic.yaml`'s known gaps). The working path right now: a scope administrator manually replaces the file in its current library (respecting the file-type allow-list, rule 17), or moves the outdated version toward Archive and routes the corrected version through the normal submission/approval flow as a fresh submission.

### 5. For (e): log it, only escalate if it recurs

The cross-language flagging behavior has zero native backing — it's instruction-following, same risk category as the found/not-found declaration itself. A single miss is a data point, not proof the instruction text is broken.

### 6. Confirm the new case is captured

```powershell
evaluation/scripts/run-eval.ps1 -Environment test
```
Watch the diff-vs-previous-run output on subsequent runs — that's how a fix (or a regression) on this specific case going forward actually gets noticed.

## What this runbook does not do

It does not "fix" hallucination — it triages one instance and folds it into the sampling/gate testsets, consistent with rule 9's stance that hallucination is an accepted residual risk, not a solved problem. Don't tell the reporter this is "handled." Tell them what class of issue it was and that it's now part of the regression or ship-gate testset going forward.

## Escalate when

Case (b)-style synthesis failures recur across unrelated documents — that's evidence the grounding design's flagged weakest point (rule 22, Tier B) is a live, systemic problem, not a one-off worth patching case by case. Escalate to whoever owns the Copilot Studio agent configuration.

## Related

CLAUDE.md rules 9, 21, 22, 25, 27; [`evaluation/README.md`](../../evaluation/README.md); [`docs/requirements/grounding-configuration.md`](../requirements/grounding-configuration.md).

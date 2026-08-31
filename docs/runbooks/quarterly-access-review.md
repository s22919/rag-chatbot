# Runbook: Quarterly access review

## When to use this

Scheduled, calendar-driven — quarterly, or whatever cadence your organization has committed to. This is the periodic control, not a response to a specific report (for that, see [`suspected-oversharing-incident.md`](suspected-oversharing-incident.md)).

## Procedure

Run against every environment that matters for your review scope — typically `prod`.

1. **Drift sweep — the main ongoing control against the whole design rotting after initial provisioning (rule 18):**
   ```powershell
   provisioning/scripts/15-detect-drift.ps1 -Environment prod -OutputJson <path> -OutputMarkdown <path>
   ```
   Covers missing sites/groups, extra undeclared libraries, permission mismatches, archive retention label drift, and admin/consumer membership drift in one pass, reusing the same expected-state functions the write scripts use — never a second, independently-maintained notion of "correct."

   **Check the `Skipped` section before looking at finding counts.** A "0 findings" report is only meaningful once you've confirmed nothing silently narrowed — a missing PnP/Compliance module on the machine that ran it produces a report that looks identical to a genuinely clean one otherwise.

2. **The formal accountability snapshot — the actual deliverable this review exists to produce:**
   ```powershell
   provisioning/scripts/08-report-admin-access.ps1 -Environment prod -OutputPath <path>
   ```
   Who held administrative access to which scope, at this timestamp, who ran the review — the GDPR Article 5(2) accountability record. **Confirm every scope has at least one administrator.** A zero-admin scope is flagged as a governance gap by the script itself, and a review cycle is exactly when it should get closed, not carried forward again.

3. **Live permission verification:**
   ```powershell
   provisioning/scripts/12-verify-library-permissions.ps1 -Environment prod
   ```
   Read-only counterpart to `11`, using the same expected-permissions functions. **Review any individually-flagged direct-user grants (rule 5 violations)** — these are reported but never auto-revoked; a review cycle is when a human should act on the backlog of them, not just re-notice them.

4. **File-type conformance sweep:**
   ```powershell
   provisioning/scripts/14-verify-library-file-types.ps1 -Environment prod
   ```
   Confirms no non-conforming files (by extension and magic-byte check) have landed in any lifecycle library. Review anything already sitting in a `_Rejected` subfolder if your organization runs `-Quarantine` mode on its own schedule.

5. **Retention label verification — both labels, not just one:**
   ```powershell
   provisioning/scripts/13-verify-archive-retention.ps1 -Environment prod
   provisioning/scripts/18-verify-audit-retention.ps1 -Environment prod
   ```
   Confirms the Archive library's 90-day unattended-deletion label (ADR 0002) and the audit trail's longer, disposition-reviewed retention label (ADR 0003) are still correctly published and applied — the *right* label in effect, not just *a* label.

6. **Review the two red-team gates' standing, not just their last exit code.** Check the most recent `promote.yml` run's `red-team-suite` job (or run `test-permission-boundaries.ps1` / `measure-hallucination-rate.ps1` fresh against `prod` if the last promotion predates this quarter). Specifically confirm the testsets have moved past all-placeholder status — an all-placeholder gate is itself a governance gap worth tracking every quarter until real cases exist, not a one-time note.

7. **Confirm out-of-repo prerequisites are still correctly scoped** — nothing here checks these automatically:
   - The `prod` GitHub Environment's required-reviewer list is current.
   - The ROPC test accounts' Conditional Access MFA exemption is still scoped only to those dedicated accounts, not widened.
   - The Direct Line channel is still enabled only as intended.

8. **File everything per the existing compliance-reporting posture.** Both `compliance/access-reviews/` and `compliance/drift-reports/` are gitignored by default because their reports carry real UPNs — store this quarter's outputs in whatever restricted compliance/records system your organization already uses, not the general engineering repo, unless someone with data-governance ownership has explicitly decided otherwise (see both directories' own READMEs for the tradeoff).

## Retention

Neither this repo nor this runbook sets a retention period for review outputs. Apply your organization's policy — nothing here prunes old reports automatically.

## Related

[`compliance/access-reviews/README.md`](../../compliance/access-reviews/README.md), [`compliance/drift-reports/README.md`](../../compliance/drift-reports/README.md), CLAUDE.md rules 12, 15, 18, 26, 27.

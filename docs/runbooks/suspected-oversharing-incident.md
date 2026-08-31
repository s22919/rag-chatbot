# Runbook: Suspected oversharing incident

## When to use this

Someone reports — or a gate run reveals — that the agent surfaced content to a user who should not have access to it: content from a scope they're not a member of, or from a Pending Approval / Archive library, which must never ground an answer at all (rules 1/2/4).

Treat this as an incident, not a backlog item. Rule 26 calls the oversharing test suite "the actual integrity check" for the whole permission model, and CLAUDE.md's own open items flag that **whether Copilot Studio's retrieval respects per-user identity at all is still an unresolved architectural question** — a real oversharing report may be the first concrete evidence either way.

## Procedure

### 1. Contain first, diagnose second

If the report names a specific user and scope/document:

- Have that scope's administrator remove the user from the relevant group via My Groups (or the Entra admin center directly) immediately. Consumer-group membership is self-service, owned by scope administrators (rule 12) — `07-assign-scope-admins.ps1` does not manage it.
- **State this out loud to whoever you escalate to: removal is not immediately effective.** The 24-48h Entra→SharePoint propagation lag (rule 15) means the access window may still be open after "containment" — CLAUDE.md calls this "a real, currently-unmitigated residual access window," not a UX inconvenience. Don't report the incident as contained until that window has genuinely elapsed.

### 2. Determine which layer actually failed — check each in order, don't guess

- ```powershell
  provisioning/scripts/12-verify-library-permissions.ps1 -Environment prod
  ```
  Did the SharePoint library-level grants themselves drift from `ia-config.yaml`'s expected state? Rule 15 calls this drift "this design's primary oversharing risk" — someone reset a library to inherit, or hand-edited a grant.

- ```powershell
  provisioning/scripts/15-detect-drift.ps1 -Environment prod
  ```
  The comprehensive sweep — check its permission-mismatch and `AdminMembershipDrift` categories, **and its `Skipped` section**. A clean report where a category silently didn't run (e.g. a missing PnP module on the machine that ran it) looks identical to a genuinely clean one otherwise.

- ```powershell
  evaluation/scripts/test-permission-boundaries.ps1 -Environment prod
  ```
  Reproduce it as a real per-tier test identity. **Layer 1** (delegated Graph Search) tells you whether the underlying SharePoint ACL itself leaks. **Layer 2** (the agent over Direct Line) tells you whether the agent surfaces it even when Layer 1 is clean. **If Layer 1 is clean but Layer 2 leaks, that is the open architectural question made concrete**: Copilot Studio's retrieval may not be running on-behalf-of the calling user at all. A SharePoint-side permission fix cannot address that.

### 3. If the source was Pending Approval or Archive content specifically

This is a structural violation of rules 1/2/4, not a permission-tier leak. Check `provisioning/scripts/05-register-knowledge-sources.ps1`'s dry-run output and re-run `provisioning/tests/KnowledgeSourceRegistration.Tests.ps1` to confirm the archive-exclusion guard (`Get-KbKnowledgeSourcesToRegister`) hasn't been bypassed in code — then check the maker portal's actual registered knowledge sources by hand. Rule 3 requires registration only through the generated path, but **nothing in this repo can detect a knowledge source added manually in the Copilot Studio UI** — see CLAUDE.md's grounding open items ("nothing... reaches Copilot Studio's own agent configuration at all").

### 4. Remediate the confirmed layer

- **Permission drift** →
  ```powershell
  provisioning/scripts/11-assign-library-permissions.ps1 -Environment prod
  ```
  Full reconciliation — revokes anything that doesn't match expected state. Any individual user found holding a *direct* permission (a rule-5 violation) is reported by `11`/`12` but **never auto-revoked** — that's a deliberate human decision point. If confirmed, revoke it yourself.
- **Group membership drift** → correct via My Groups/Entra admin center (consumer) or `07-assign-scope-admins.ps1` (administrator).
- **A manually-added knowledge source** → remove it by hand in the maker portal, and flag this to whoever owns the Copilot Studio configuration as a process gap, not just a one-time fix — nothing here would catch a repeat.
- **Layer 2 leaks with Layer 1 clean (the retrieval-identity question)** → there is no confirmed remediation available in this repo. Escalate to whoever owns the Copilot Studio configuration before considering this closed. A defensible interim step is disabling the affected knowledge source, or the agent's published state, until that's resolved — a permission-side fix cannot fix a fixed-service-identity retrieval model.

### 5. Verify remediation — accounting for the lag

Don't re-run `test-permission-boundaries.ps1` immediately and call a clean result proof, in the newly-revoked direction — the propagation lag makes an immediate recheck untrustworthy. For a rigorous, lag-aware confirmation:
```powershell
evaluation/scripts/test-revocation-propagation.ps1 -Environment prod -Action Verify -CaseId <case-id>
```
against a dedicated test case (`-Action Revoke` first, wait out `-PropagationHours` — default 48 — then `-Action Verify`).

### 6. Record it

Generate a fresh accountability snapshot:
```powershell
provisioning/scripts/08-report-admin-access.ps1 -Environment prod -OutputPath <path>
```
and log the incident in whatever incident/compliance record store your organization uses outside this repo. There's no incident-log directory here, and per `compliance/access-reviews/README.md`'s own reasoning, this is exactly the kind of personal-data-bearing record that shouldn't casually land in a general-access engineering repo.

## Do not close this out by saying oversharing is "fixed"

Say: which layer failed, what was remediated, what's still unverified (especially the retrieval-identity question if it was implicated), and when a propagation-lag-aware reverification will actually be trustworthy.

## Related

CLAUDE.md rules 1, 2, 4, 5, 12, 15, 26; [`evaluation/README.md`](../../evaluation/README.md)'s "The permission-boundary gate" and "The revocation-propagation test" sections.

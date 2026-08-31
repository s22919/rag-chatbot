# Runbook: Onboarding a new department (or team)

## When to use this

A new department needs its own knowledge-base scope (site, 4 libraries, 2 Entra groups), or an existing department is getting a new team under it.

## Preconditions

- A real, HR/org-system-derived code for the department (2-4 lowercase letters, not an abbreviation invented at provisioning time) — see [`naming-conventions.md`](../information-architecture/naming-conventions.md).
- If onboarding a team, its parent department scope must already exist in `ia-config.yaml` — the governance rule `every-team-has-a-department` will fail `01-validate-config.ps1` otherwise.

## Procedure

1. **Add the scope entry.** Edit [`docs/information-architecture/ia-config.yaml`](../information-architecture/ia-config.yaml)'s `scopes` list:
   ```yaml
   - type: department
     code: <code>
     display_name: "<Name>"
   ```
   or, for a team:
   ```yaml
   - type: team
     code: <code>
     dept_code: <parent-dept-code>
     display_name: "<Name>"
   ```
   This is the *only* hand-maintained, org-specific data (CLAUDE.md rule 7) — everything else (site, 4 libraries, 2 groups) is derived from this one entry.

2. **Add the scope to every admin-declaration file**, even with an empty list. `provisioning/environments/{dev,test,prod}-admins.yaml` ship with every scope present — add the new scope path (`dept-<code>` or `team-<parent>-<code>`) to all three now, even though you likely don't have a real administrator to name yet. A scope missing from these files entirely is different from (and worse than) one present with an empty list — the latter is a flagged, visible governance gap; the former just silently has no admin-assignment mechanism wired up for it at all.

3. **Validate locally before opening a PR:**
   ```powershell
   provisioning/scripts/01-validate-config.ps1
   ```
   This is the same governance check `validate-pr.yml` and `promote.yml`'s preflight will run — catching a violation (e.g. a team referencing a nonexistent department) here is faster than waiting for CI.

4. **Open a PR** with the `ia-config.yaml` and `*-admins.yaml` changes. `validate-pr.yml` runs config validation, the PowerShell/YAML lint sweep, and the Pester suite against it.

5. **Merge to `main`.** `docs/information-architecture/ia-config.yaml` is one of `promote.yml`'s trigger paths, so merging kicks off the real pipeline automatically:
   `validate-config` / `lint` / `provisioning-dry-run` (preflight) → `provision-test` (real) → `pack-solution` → `deploy-solution-test` → `eval-suite` + `red-team-suite` → `provision-prod` (gated on the `prod` GitHub Environment's required reviewer) → `deploy-solution-prod`.

6. **Inspect the `provisioning-dry-run` job's log** before approving the Prod reviewer gate — it shows exactly what `02`/`03`/etc. *would* create against Test. Confirm it's only new objects for the new scope, nothing touching an existing one.

7. **After Prod provisioning succeeds, name a real administrator** for the new scope — see [`adding-a-scope-administrator.md`](adding-a-scope-administrator.md). A newly onboarded scope has no administrator until this happens, and `07-assign-scope-admins.ps1`/`08-report-admin-access.ps1` will both flag that as a governance gap, not a neutral "nothing to do yet."

8. **Arrange for the consumer group to actually get members.** `grp-kb-<scope>-consumer` membership is self-service (My Groups), owned by the administrators added in step 7 (CLAUDE.md rule 12) — nothing in this repo populates it. Point whoever owns the department's roster at that group.

## Known gaps to expect, not treat as failures

- **`10-associate-content-types.ps1` may report the new libraries `NotYetSynced`** on the first run — hub content-type syndication "runs on a timer, not synchronously" (rule 13). Re-run `10` once syndication completes (or wait for the next `15-detect-drift.ps1` pass to catch it).
- **The new scope's libraries are not yet real Copilot Studio knowledge sources.** `05-register-knowledge-sources.ps1` is still a dry-run/print-only stub (`Register-KbKnowledgeSource` has no confirmed API yet — rule 3's open item). Don't tell anyone the new department's KB is "live" for agent Q&A until someone has separately, manually confirmed the library is registered in the maker portal.
- **`21-generate-scope-site-config.ps1` runs automatically** as part of the `01`-`21` sequence and will pick up the new scope once `02`/`03` resolve its object IDs — but this generator has never run against a populated `entra_group_object_ids` map in any environment yet (see CLAUDE.md's open items). Verify `deployment-settings.<env>.json`'s `kb_ScopeSiteConfigJson` actually lists the new scope before assuming the submission-workflow flows know about it.

## Related

[ADR 0004](../adr/0004-deployment-pipeline.md), [`provisioning/environments/README.md`](../../provisioning/environments/README.md), [`naming-conventions.md`](../information-architecture/naming-conventions.md).

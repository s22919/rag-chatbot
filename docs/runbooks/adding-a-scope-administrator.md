# Runbook: Adding a scope administrator

## Terminology note — read this first

This design has no per-folder or per-library administrator grant. Per CLAUDE.md rule 1, lifecycle libraries are siblings within a site, not nested folders one could grant partial access into, and per rule 5, permissions are only ever granted to one of two roles (`administrator`, `consumer`) at the level of an audience *scope* (org, department, or team) — never to an individual, never to one library in isolation. If what's actually wanted is "let this person manage one specific library," that unit doesn't exist here — the closest available grant is administrator over the whole scope that library belongs to, which also grants Full Control on the scope's other 3 libraries (including Pending Approval and Archive) and the ability to approve/reject submissions for that scope.

## When to use this

Someone needs to be able to approve/reject submissions, manage consumer-group membership (via My Groups — see rule 12), and have Full Control over a given audience scope's 4 libraries.

## Preconditions

- The target scope path already exists in `ia-config.yaml` (`org`, `dept-<code>`, or `team-<dept_code>-<team_code>`).
- You know which environment this is for. Consider landing the change in `test` first to verify before touching `prod`.

## Procedure

1. **Confirm this is really an administrator grant, not a consumer grant.** Administrator is a materially bigger grant than general read access — Full Control on all 4 libraries, approval-workflow access, and ownership of the scope's consumer group. If the person only needs to read approved content, they belong in the consumer group instead (self-service via My Groups — not managed by any file in this repo).

2. **Edit the correct `provisioning/environments/<env>-admins.yaml`** (`dev-admins.yaml` / `test-admins.yaml` / `prod-admins.yaml`), adding the person's UPN to the target scope's list:
   ```yaml
   dept-fin:
     - existing.admin@contoso.com
     - new.admin@contoso.com
   ```
   This file is a **full reconciliation source** (`provisioning/environments/README.md`) — `07-assign-scope-admins.ps1` removes anyone taken *out* of a scope's list, it doesn't just add newcomers. Touch only the target scope's entry. Never remove the last remaining name from a scope you don't intend to leave admin-less — `Sync-KbGroupOwners` refuses to strip a group's last owner, and a zero-admin scope is treated as a flagged governance gap, not a silently accepted empty state.

3. **Open a PR.** This is an access-control change and gets the same review discipline as any other — that's the explicit reason admin declarations live in a separate file from environment coordinates in the first place.

4. **Merge to `main`.** `provisioning/**` (which includes `provisioning/environments/<env>-admins.yaml`) is one of `promote.yml`'s trigger paths, so merging runs the full pipeline, which includes `07-assign-scope-admins.ps1` against Test then Prod as part of the existing `01`-`21` sequence.

   **For an urgent single-scope change** where waiting for the full preflight/eval/red-team pipeline isn't acceptable, you can run the script directly instead:
   ```powershell
   provisioning/scripts/07-assign-scope-admins.ps1 -Environment prod
   ```
   This is the exact same script and reconciliation logic the pipeline calls — running it by hand just skips the preflight/eval-suite/red-team-suite wrapper around a full run. Only do this if you understand that's what you're trading away, and still get the change reviewed via PR first.

5. **Generate an accountability record immediately after:**
   ```powershell
   provisioning/scripts/08-report-admin-access.ps1 -Environment prod -OutputPath <path>
   ```
   Store the output per [`compliance/access-reviews/README.md`](../../compliance/access-reviews/README.md) — it names real people, treat it as personal data, don't casually commit it.

## Verify

- The person should now be a **member** of `grp-kb-<scope_path>-administrator` and an **owner** of `grp-kb-<scope_path>-consumer` in Entra ID (rule 12) — confirm via the `08` report or directly in the Entra admin center.

## Caveat

The 24-48h Entra→SharePoint permission propagation lag (rule 15) applies here. Group membership updates instantly in Entra, but the new administrator's Full Control on the 4 SharePoint libraries — and their ability to actually approve a Pending Approval item — will lag behind that. Don't treat "can't approve anything yet" minutes after being added as a bug.

## Related

[`provisioning/environments/README.md`](../../provisioning/environments/README.md) (Admin declarations section), CLAUDE.md rules 5/12/15.

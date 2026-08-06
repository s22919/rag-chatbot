# Naming conventions — SharePoint knowledge base

Companion to [`sharepoint-ia-design.md`](sharepoint-ia-design.md) and [`ia-config.yaml`](ia-config.yaml). These patterns are what the provisioning script uses to derive every site, library, and group name from the `scopes` list — don't hand-name anything outside this grammar, or generated names stop matching what's actually in the tenant.

## Scope codes (you supply these)

- **Department code:** 2–4 lowercase letters, derived from your official HR/org system name for the department (not an ad hoc abbreviation someone invents at provisioning time). Examples used as placeholders in this design: `fin`, `mkt`, `eng`, `hr`, `ops` — replace with your real 5 departments.
- **Team code:** 2–4 lowercase letters, unique *within its department*, not globally. A team is always referenced as `<dept_code>-<team_code>` so two departments can reuse a short code (e.g., both Finance and Engineering could have an `ops` team) without colliding. Examples: `fin-ap` (Accounts Payable), `eng-plat` (Platform) — replace with your real 15 teams.

Put the real list in `ia-config.yaml`'s `scopes` section; this document only defines the *pattern*, not the values.

## Sites

| Scope | Pattern | Example |
|---|---|---|
| Org-wide | `kb-org` | `/sites/kb-org` |
| Department | `kb-dept-<dept_code>` | `/sites/kb-dept-fin` |
| Team | `kb-team-<dept_code>-<team_code>` | `/sites/kb-team-fin-ap` |

Site **display title** is a human-readable form of the same thing, e.g. "Knowledge Base — Finance" / "Knowledge Base — Finance / Accounts Payable". The URL slug is the authoritative machine-readable identity; the display title can be edited by scope admins without breaking provisioning, the URL cannot.

## Libraries

Same four internal names in every site, always — consistency here is what lets the provisioning script and any Copilot Studio registration logic be scope-agnostic:

| Lifecycle state | Internal (URL-safe) name | Display name |
|---|---|---|
| approved-static | `ApprovedStatic` | Approved – Static |
| approved-dynamic | `ApprovedDynamic` | Approved – Dynamic |
| pending-approval | `PendingApproval` | Pending Approval |
| archive | `Archive` | Archive |

Resulting library URL, e.g.: `/sites/kb-team-fin-ap/ApprovedStatic`.

**Never rename these per scope.** The whole point of the fixed template is that "the approved-static library for any scope" is a mechanical string substitution, not something a human has to look up per department.

## Entra ID security groups

Pattern: `grp-kb-<scope_path>-<role>`

- `<scope_path>` mirrors the site pattern minus the `kb-` prefix (avoids "kb" appearing twice): `org`, `dept-<code>`, `team-<dept_code>-<team_code>`
- `<role>` is one of `administrator`, `consumer` — see `docs/information-architecture/ia-config.yaml`'s `permission_roles` for why this is 2 roles, not the finer-grained set an earlier draft used

| Example | Meaning |
|---|---|
| `grp-kb-org-administrator` | Org-wide scope administrators |
| `grp-kb-dept-fin-consumer` | General read audience for Finance's approved content |
| `grp-kb-team-fin-ap-administrator` | Administrators for the Accounts Payable team — owns the approval workflow, only population with archive access |
| `grp-kb-team-eng-plat-consumer` | General read audience for the Platform team's approved content |

Groups are **Entra ID security groups**, not Microsoft 365 Groups — deliberately, since M365 Groups bring Teams-linked self-service membership semantics that work against a controlled, HR-driven membership model. Group membership should be owned by whatever system of record manages department/team rosters (or reviewed on a fixed cadence if managed manually); SharePoint should never grant access to an individual user directly, only to one of these groups.

## Content types and columns

Content types and site columns are **not scope-qualified** — they're defined once, tenant-wide, via a content type hub, and referenced by key (`kb_article`, `kb_archived_article`) rather than duplicated per site. Use plain, unprefixed names for these (`KB Article`, `Description`, `Content Owner`, etc.) since there's only ever one of each and a scope prefix would just be noise.

## What NOT to encode in a name

Don't put lifecycle state in a *group* name, and don't put audience scope in a *library's* internal name beyond what the site URL already carries. Each name should encode exactly one dimension redundantly at most (the group name repeats scope because groups aren't nested inside a site the way libraries are, so scope needs to be visible in the group name itself) — piling both dimensions into every object's name is how naming schemes rot once someone needs to rename a department.

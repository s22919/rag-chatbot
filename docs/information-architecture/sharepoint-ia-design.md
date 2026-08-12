# SharePoint information architecture — knowledge base

- **Status:** Draft
- **Date:** 2026-08-06
- **Companion files:** [`ia-config.yaml`](ia-config.yaml) (machine-readable source of truth), [`naming-conventions.md`](naming-conventions.md)

## The two dimensions

**Audience** (organisation-wide → department → team) is a **permission boundary**: it determines *who can ever possibly see a piece of content*, enforced by Entra ID security groups. Each audience scope owns its own group set and its own administrators.

**Lifecycle** (approved-static → approved-dynamic → pending-approval → archive) is a **knowledge-source scoping boundary**: it determines *whether Copilot Studio is even allowed to see a piece of content*, independent of who's allowed to see it as a human.

These compose, they don't nest one inside the other: "Finance's pending-approval content" and "Finance's approved-static content" share the same audience boundary (only Finance-scoped Entra groups can ever reach either) but differ in whether the agent can ground on them. That independence is why lifecycle can't be modeled as a subfolder of an audience-scoped library, or as an audience-scoped variant of a lifecycle library — each combination of (audience scope × lifecycle state) needs to be its own addressable container.

## Topology

**One SharePoint site per audience scope, containing four libraries — one per lifecycle state.**

```
/sites/kb-org/
    Approved-Static/
    Approved-Dynamic/
    Pending-Approval/
    Archive/

/sites/kb-dept-<code>/            (× 5 departments)
    Approved-Static/
    Approved-Dynamic/
    Pending-Approval/
    Archive/

/sites/kb-team-<dept>-<code>/     (× 15 teams)
    Approved-Static/
    Approved-Dynamic/
    Pending-Approval/
    Archive/
```

All sites associate to a single hub site for shared navigation/branding only — hub association carries **no permission inheritance**, so it doesn't weaken the audience boundary.

## Why folders are the wrong tool for the lifecycle dimension

Copilot Studio's SharePoint/OneDrive knowledge source is registered against a **URL**, and that URL's scope includes everything beneath it — a knowledge source pointed at a parent path pulls in every subpath under it, intentionally or not. That single mechanical fact rules out folders:

1. **A folder has no URL of its own that isn't also a subpath of its library.** If `Approved` and `Pending` are folders inside one `Documents` library, any knowledge source registered at the library root — the natural, simplest thing to configure, and the default a future admin reaches for — pulls in both. There is no way to register "just the approved folder" that is structurally protected from someone later widening the scope to the library root; it only holds as long as every person who ever touches the Copilot Studio configuration remembers the convention and gets the exact sub-path right, forever. That's a discipline-dependent control, not a structural one.
2. **The hard constraint — "archive must never be reachable" — cannot rely on discipline.** A library is a genuinely separate URL root: it is a *sibling* of the other libraries in the same site, not a subpath of any of them. A knowledge source scoped to `Approved-Static`'s library URL cannot pull in `Archive`'s contents, because `Archive` isn't beneath `Approved-Static` in the URL tree — it's beside it. That's a structural guarantee, not a naming convention someone has to remember. Folders inside a shared library can't offer that; libraries can.
3. **Retention/deletion policy targets containers, not metadata.** "Delete 3 months after being placed in archive" is a policy you attach to a library (a Purview retention label, or a scheduled flow scoped to that library) cleanly. Attaching the equivalent policy to "items where a status column says Archive, somewhere inside a shared library" reintroduces exactly the metadata-driven distinction this design is required to avoid, and makes the deletion boundary only as reliable as the metadata staying in sync with reality.
4. **Folders share their parent library's settings, versioning behavior, and content type gallery.** Anything you configure once for the library — its own content type, its own retention label, its own permission break — applies to everything inside it. A `pending-approval` document and an `approved-static` document should never be one accidental "reset to inherit permissions" click away from having the same access.

**The one residual risk this design still carries:** because sibling libraries in the same site are safe from each other's URL scope, but a *site-level* knowledge source URL would still sweep in every library in that site — archive included. Library-level separation is sufficient by construction; site-level separation is not required to satisfy the "must never be reachable" constraint, but it does mean the operating rule below is load-bearing, not optional:

> **Operating rule:** Copilot Studio knowledge sources are registered only at library-URL granularity, generated exclusively from `ia-config.yaml` by the provisioning script. Nobody adds a knowledge source by hand in the Copilot Studio UI, and nobody registers a site-level URL. This is a process control, not a structural one — flag it in any access review or maker-permissions audit for the Copilot Studio environment.

**If you'd rather not depend on that process control at all**, the stronger (and more expensive) alternative is to give Archive its own dedicated site per scope instead of a library in the shared site — that removes the site-level-registration failure mode entirely, at the cost of roughly doubling the site count (42 instead of 21; see object counts below). This design recommends the cheaper library-based approach with the operating rule enforced, but the tradeoff is worth stating explicitly since it changes the maintainability math you asked about.

## Archive specifics

- **Reachability:** `agent_reachable: false` is set structurally in `ia-config.yaml` for the archive library in every scope, with no override path. The provisioning script must refuse to generate a Copilot Studio knowledge-source entry for any library where this flag is false.
- **Deletion at 3 months:** implemented as a Microsoft Purview retention label auto-applied the moment an item lands in the Archive library, set to delete 90 days after label application. The `ArchivedDate` metadata column exists as an audit/visibility field (so a human can see at a glance when the clock started) — it is a record of the event, not the mechanism that drives deletion.
- **Read access:** `administrator` only — no separate archive-reader tier. See Permissions model below for why that population and the one running the approval workflow were folded together rather than kept as a third narrow role.

## Permissions model

Every scope gets exactly two Entra ID security groups, mapped to SharePoint permission levels — never a direct user grant:

| Role | Applies to | Typical use |
|---|---|---|
| `administrator` | All 4 libraries, Full Control | Site owners — "each scope has its own administrators." Also runs the approval workflow and is the only population with any reason to view Archive |
| `consumer` | Approved-Static, Approved-Dynamic only — Read | General audience for this scope |

Note `consumer` is deliberately **not** granted on Pending-Approval or Archive — unapproved content isn't broadly visible even to the same audience that can read approved content from that scope. This is lifecycle modulating audience's own groups, not a second permission boundary.

This replaced an earlier 4-role draft (admins/contributors/readers/archive_readers). The collapse: a separate `contributors` tier turned out to add a permission distinction without a corresponding access need, since every content change already flows through the Power Automate approval workflow (`docs/requirements/traceability-matrix.md` FR-6d/e/f) rather than a direct SharePoint edit grant — end users submit, they don't edit in place. `archive_readers` folded into `administrator` on the same logic: the population that runs the approval workflow and the population with any compliance reason to see archived content were never actually different people in this design, so a third narrow tier was distinguishing a difference that didn't exist.

## Known limitation: Entra → SharePoint permission propagation lag

Registering a library as a Copilot Studio knowledge source (rule 3) controls whether the agent can ever retrieve from it at all. It says nothing about whether a *specific* user can currently see a *specific* item inside an already-registered library — that's ordinary SharePoint permission trimming, driven by the same Entra ID security groups this Permissions model relies on (rule 5). Those two things fail independently, and this section is about the second one.

- Adding or removing a member from `grp-kb-<scope>-administrator` or `grp-kb-<scope>-consumer` (`07-assign-scope-admins.ps1`, rule 12) and reconciling a library's SharePoint role assignments (`11-assign-library-permissions.ps1`, rule 15) do not take effect in SharePoint Online's actual permission evaluation the instant the write succeeds. Group-based access in SharePoint is resolved against a cached/claims-based view of group membership, and Microsoft's own guidance is that this can take **up to 24–48 hours** to propagate after the underlying Entra group membership changes.
- **Operational consequence, both directions:**
  - **Newly granted access lags.** Someone just added to a `consumer` group (self-service via My Groups, since `administrator` owns `consumer` — rule 12) may get a "no answer found" or access-denied result from the agent for up to 24-48 hours after being added, even though `07`, `11`, and `12`'s verification all correctly report the group/permission state as reconciled. Verifying the *declared* state is not the same as verifying *currently effective* access.
  - **Revoked access lags too — the more consequential direction for this project's threat model.** Removing someone from a group does not immediately cut off their ability to retrieve grounded content through the agent; they can retain effective access for the same window after `07` removes them. Neither `15-detect-drift.ps1` nor `08-report-admin-access.ps1` (rule 12's periodic access review) can observe or shorten this — both report the group's *declared* membership at the time they run, not whether SharePoint has actually finished applying it.
- No provisioning script works around this delay; it's an Entra ID/SharePoint platform characteristic, not something `07`/`11`/`12`/`15` control. Treat any "I just changed a group and immediately re-tested access" result as unreliable for up to 48 hours in either direction, and don't read a clean `12`/`15` run as proof that access has actually changed yet for anyone affected. **Measuring** it (as opposed to working around it) is what `evaluation/scripts/test-revocation-propagation.ps1` does — see CLAUDE.md rule 26 and `evaluation/README.md`'s "The revocation-propagation test" section. It's a separately-scheduled test, not a pre-deployment gate, for the obvious reason that a real deployment can't pause for 48 hours.

See also `evaluation/scripts/test-permission-boundaries.ps1` (CLAUDE.md rule 26) — the closely related but distinct control verifying this Permissions model's cross-scope isolation actually holds for real users asking the agent questions, not just for someone browsing SharePoint directly. Meant to run before every production deployment.

## Content types and metadata — no lifecycle column, by design

Two content types, defined once and syndicated from a content type hub (not redefined per site — duplicating a content type definition 21 times is exactly the kind of drift risk this design is trying to avoid elsewhere), provisioned by `provisioning/scripts/09-provision-content-types.ps1` and attached to libraries by `10-associate-content-types.ps1`:

- **KB Article** (used by Approved-Static, Approved-Dynamic, Pending-Approval): Title, Description, Content Owner, Language, Source, Submission Date, Approval Date, Approving Admin, Review Due Date, Tags.
- **KB Archived Article** (used by Archive): the same set, plus Original Library and Archived Date.

Every document carries the 7 governance/reporting columns (Content Owner, Language, Source, Submission Date, Approval Date, Approving Admin, Review Due Date) regardless of which library it's in — including once it's archived, since the point is an audit trail spanning the document's whole life, not just its active phase. `Approval Date`/`Approving Admin` are simply blank for anything still sitting in Pending-Approval; that's the expected state, not a data quality problem. `Tags` (Managed Metadata) is defined but not yet provisioned — it needs a Term Store term set, a separate prerequisite `09` doesn't build.

**There is deliberately no "Lifecycle Stage" column anywhere, for two mechanical reasons, not a style preference:**

1. **It couldn't enforce anything even if it existed.** Copilot Studio's knowledge sources are scoped by library URL (see "Why folders are the wrong tool" above) — a "Status" column claiming a document is approved doesn't change what an indexed library actually exposes to the agent. Metadata describes; only location scopes.
2. **It would be a second source of truth for a fact the library location already states, with nothing keeping the two in sync.** A column saying "Approved" while the file is still physically sitting in Pending-Approval (or vice versa) is exactly the drift failure mode the whole library-not-folder design exists to prevent — see "Why folders are the wrong tool for the lifecycle dimension" above; a lifecycle-state *column* would reintroduce the identical problem one layer up.

`Original Library` and `Archived Date` on the archive content type are not exceptions to this: `Original Library` is written once, when an item moves into Archive, and never updated again — a historical stamp, not a live indicator that could drift. `Archived Date` drives nothing by itself (the retention label does); it's audit/visibility only.

## Object count at 5 departments / 15 teams

Audience scopes = 1 org-wide + 5 departments + 15 teams = **21 scopes**.

| Object type | Count per scope | Total | How it's produced |
|---|---|---|---|
| Sites | 1 | **21** | One per scope, generated from the `scopes` list |
| Libraries | 4 | **84** | Fixed lifecycle template × scopes |
| Entra security groups | 2 | **42** | Fixed role template × scopes (`administrator`, `consumer` — see Permissions model above) |
| Content type definitions | — | **2** | Defined once, hub-syndicated — not per scope |
| Custom metadata columns | — | **11** | Defined once as site columns — not per scope. 10 are actually buildable today; `Tags` (Managed Metadata) needs a Term Store term set that doesn't exist yet |

**Total provisioned objects: 147** (21 sites + 84 libraries + 42 groups), plus 13 shared definitions (2 content types + 11 columns) that exist exactly once regardless of scope count.

The number that actually matters for maintainability isn't 147 — it's that **the only hand-maintained input is the 21-row `scopes` list** plus the fixed lifecycle/role templates, which are written once. Adding a 16th team is a one-line addition to `ia-config.yaml`; the provisioning script derives the 4 new libraries and 2 new groups that follow from it. If growth is expected to go materially beyond ~20–30 teams, revisit whether every team needs its own full 4-library site versus grouping smaller teams under their department scope — at that point site-count (not config complexity) becomes the real maintainability constraint.

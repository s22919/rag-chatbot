# Operational runbooks

Procedures for the people who operate this knowledge base day to day, once it's provisioned — as opposed to `docs/adr/`, `docs/information-architecture/`, and `docs/requirements/`, which explain *why* the system is built the way it is. Each runbook here cites the exact script/flag it depends on rather than re-describing what that script does — read the script's own docstring and the relevant CLAUDE.md rule for the underlying design, this is just the "what to actually run, in what order" layer on top.

| Runbook | Use when |
|---|---|
| [`onboarding-a-department.md`](onboarding-a-department.md) | A new department or team needs its own knowledge-base scope |
| [`adding-a-scope-administrator.md`](adding-a-scope-administrator.md) | Someone needs administrator rights over one audience scope (there is no per-folder/per-library grant — see that file's terminology note) |
| [`handling-a-reported-bad-answer.md`](handling-a-reported-bad-answer.md) | A user reports the agent gave a wrong, fabricated, or unhelpful answer |
| [`suspected-oversharing-incident.md`](suspected-oversharing-incident.md) | Someone reports (or a gate reveals) the agent surfaced content to a user who shouldn't have access to it |
| [`quarterly-access-review.md`](quarterly-access-review.md) | The scheduled, calendar-driven access-review cadence — not incident-driven |

## Shared caveats every runbook here inherits

- **The 24-48h Entra→SharePoint permission propagation lag** (CLAUDE.md rule 15) — a group membership change, in either direction, is not immediately reflected in what a user can actually see. Every runbook that touches access says this explicitly at the relevant step rather than assuming you'll remember it.
- **Nothing in this repo automates a fix inside Copilot Studio's own agent configuration** — the maker-portal toggles (grounding settings, manually-added knowledge sources, topic edits) are outside every script here's reach. Several runbooks below end at "escalate to whoever owns the Copilot Studio configuration" for exactly this reason, not as a cop-out.
- **These runbooks assume the environment overlays, admin declarations, and Key Vault secrets already exist** for the environment you're operating against — see `provisioning/environments/README.md` if starting from nothing.

# CI/CD workflows

The implementation of [ADR 0004](../../docs/adr/0004-deployment-pipeline.md) — read that first for the design and its open items, especially "Authentication" (the OIDC wiring here is this repo's single least-confident CI/CD piece) before trusting any of this against a real tenant.

## What's here

| Workflow | Trigger | What it does |
|---|---|---|
| `validate-pr.yml` | Every PR against `main` | No tenant access. Runs `01-validate-config.ps1`, a PowerShell/YAML syntax sweep across the whole repo, and the Pester suite under `provisioning/tests/` (the first place those 14 test files actually execute — `provisioning/README.md` has always documented them as written-but-unexecuted, no PSGallery access in the environment this repo was scaffolded in) |
| `provision-environment.yml` | Reusable (`workflow_call`) + `workflow_dispatch` | Runs `provisioning/scripts/00` through `21` against ONE named environment, in their existing numeric order. Takes a `dry_run` boolean input — when true, forwards `-DryRun` to every script that declares it (a real diff against live tenant state, not an offline check; read-only scripts and the still-stubbed `05` run unchanged either way). Called three times from `promote.yml` (a dry-run preflight against test, then a real run against test, then prod); independently dispatchable for ad hoc Dev provisioning |
| `capture-dev-changes.yml` | Manual only | Exports the unmanaged `KnowledgeAssistant` solution from Dev, unpacks it, opens a PR against `main` if anything changed. Never pushes directly to `main` |
| `promote.yml` | Push to `main` (paths: `power-platform/**`, `provisioning/**`, `ia-config.yaml`) + manual | The real dev→test→prod pipeline: preflight (validate config, lint, provisioning dry-run against Test) → provision Test → pack the solution once → import to Test → run `eval-suite` (`run-eval.ps1`, informational, `continue-on-error: true`) and `red-team-suite` (`test-permission-boundaries.ps1` + `measure-hallucination-rate.ps1`, blocking) against Test → provision Prod (human-approval-gated via the `prod` GitHub Environment, and gated on `red-team-suite`'s exit code) → import the SAME packed artifact to Prod → an informational, non-blocking smoke test |
| `monitor-cost.yml` | Scheduled (daily) + manual | Ongoing production observability, not a deploy gate (CLAUDE.md rule 29). Runs `measure-cost-per-conversation.ps1` against `prod` (or the dispatched environment), alerting — `::error::` annotation, non-zero exit, optional webhook — when cost per conversation has jumped beyond its trailing baseline, which total spend alone would not necessarily show. The rolling baseline persists across runs via `actions/cache`, not the repo |

## Prerequisites — none of this is created by anything in this repo

**GitHub Environments** (repository Settings → Environments): `dev`, `test`, `prod`. Configure `prod` with a **required reviewers** protection rule — that's the actual human sign-off gate before a production deployment, layered on top of (not a replacement for) `promote.yml`'s automated `red-team-suite` gate. An unconfigured `prod` environment lets the pipeline proceed straight through with no pause at all.

**GitHub Secrets**, scoped per-Environment where the coordinate genuinely differs by environment (URLs), and at the repository level where the identity is shared across all three (the app registrations themselves):

| Secret | Scope | What it is |
|---|---|---|
| `KB_TENANT_ID` | Repository | Same value as `provisioning/config/.env.example`'s `KB_TENANT_ID` |
| `KB_APP_CLIENT_ID` | Repository | Same app registration `Connect-KbPnPAdmin`/`Connect-KbCompliance` already use. Needs BOTH a certificate (for `00-connect.ps1`'s `Connect-MgGraph` and PnP/Compliance) AND a federated credential trusting this GitHub repo/environment (for `azure/login`'s OIDC-based Key Vault access) |
| `KB_APP_CERT_THUMBPRINT` | Repository | Identifies the certificate above. The certificate itself must be installed on the runner by a step this repo does not provide — see the ADR's "Open items" |
| `KB_KEYVAULT_URI` | Repository | Same value as `.env.example` |
| `AZURE_SUBSCRIPTION_ID` | Repository | Needed by `azure/login` for the Key Vault OIDC path even though Power Platform itself isn't Azure-subscription-scoped |
| `KB_PAC_CLIENT_ID` | Repository | A SEPARATE, dedicated app registration for `pac`/Power Platform operations — deliberately not `KB_APP_CLIENT_ID`, same least-privilege reasoning already established for `KB_EVAL_ROPC_CLIENT_ID` in the evaluation harness. Needs a federated credential trusting this repo, and Power Platform admin/Dataverse scopes, not Graph/SharePoint ones |
| `KB_EVAL_ROPC_CLIENT_ID` | Environment (`test`, `prod`) | Same as `.env.example` — required by `test-permission-boundaries.ps1` |
| `KB_DEV_ENVIRONMENT_URL` | Environment (`dev`) | The Dev Power Platform environment's URL, used by `capture-dev-changes.yml` |
| `KB_TEST_ENVIRONMENT_URL` | Environment (`test`) | Used by `promote.yml`'s Test import step |
| `KB_PROD_ENVIRONMENT_URL` | Environment (`prod`) | Used by `promote.yml`'s Prod import step |

**Not a GitHub Secret at all, by design**: individual test-account passwords (`evaluation/testsets/permission-boundary/*.yaml`'s `test_user_password_secret_name` fields), the Direct Line channel secret (`evaluation.directline_secret_name` per environment overlay), and the Application Insights API key / alert webhook URL (`monitoring.app_insights_api_key_secret_name` / `monitoring.alert_webhook_secret_name` per environment overlay, used by `monitor-cost.yml`) — all resolved from Key Vault at runtime via `Get-KbSecret`, same as every other credential in this repo (CLAUDE.md rule 8). `monitor-cost.yml` needs no GitHub Secret beyond the repository-level ones already listed above (`KB_TENANT_ID`, `KB_APP_CLIENT_ID`, `KB_KEYVAULT_URI`, `AZURE_SUBSCRIPTION_ID`) — every pipeline here only ever needs enough auth to reach Key Vault itself.

## What still needs manual reconciliation before any of this is trustworthy

Everything CLAUDE.md rules 19/21/23/24 already flag as unverified against a real tenant is still unverified — this pipeline automates the *mechanics* of getting the hand-authored solution/Topics into an environment, it does not itself verify their *content* is correct. Do the reconciliation procedure in `power-platform/solutions/KnowledgeAssistant/README.md` first, in a disposable environment, before pointing `promote.yml` at anything that matters.

# Internal Knowledge Assistant (RAG on Microsoft 365)

[![last commit](https://img.shields.io/github/last-commit/s22919/rag-chatbot)](https://github.com/s22919/rag-chatbot/commits/main)
[![top language](https://img.shields.io/github/languages/top/s22919/rag-chatbot)](https://github.com/s22919/rag-chatbot)
[![tested with Pester](https://img.shields.io/badge/tested%20with-Pester-6A1B9A)](https://pester.dev)
![License: MIT](https://img.shields.io/badge/license-MIT-blue)

![Copilot Studio](https://img.shields.io/badge/Copilot_Studio-0078D4)
![Microsoft Teams](https://img.shields.io/badge/Microsoft_Teams-6264A7)
![SharePoint](https://img.shields.io/badge/SharePoint-0078D4)
![Entra ID](https://img.shields.io/badge/Entra_ID-0078D4)
![Power Automate](https://img.shields.io/badge/Power_Automate-0066FF)
![PowerShell 7](https://img.shields.io/badge/PowerShell_7-5391FE)
![GitHub Actions](https://img.shields.io/badge/GitHub_Actions-2088FF?logo=githubactions&logoColor=white)
![Azure Key Vault](https://img.shields.io/badge/Azure_Key_Vault-0078D4)

A chat assistant for Microsoft Teams that answers employees' questions only from approved
company documents, in Polish or English. It cites its sources, says plainly when it has no
answer, and shows each person only what their department or team is allowed to see.
Employees can submit new documents straight from the chat; administrators approve them before
the assistant can use them, and outdated content is archived and deleted on schedule.

The whole environment (access groups, document libraries, permissions and retention rules) is
defined in one configuration file and rolled out by an automated pipeline through test and
production.

> **Status:** implemented as code and unit-tested; not yet deployed to a live Microsoft 365
> environment.

## What it does

- **Answers from approved knowledge only.** General knowledge and web search are turned
  off, and every answer opens with an explicit "Yes, I found this" or "No answer found".
- **Respects permissions.** A user only gets answers from documents their department or team
  is allowed to see.
- **Bilingual.** It remembers each user's language and flags when the source is in the other
  language.
- **Document submission in the chat.** The file is validated, the user picks a target
  scope, and administrators approve, reject, redirect or return it for correction. SLA
  reminders and escalations run automatically.
- **Points to pending content.** If a document awaiting approval may answer the question,
  the assistant says so, without exposing its content.
- **Asks for contributions** when it has no answer, with limits so it does not nag.

## Architecture

```mermaid
flowchart LR
  User["Employee<br/>Microsoft Teams"] --> Agent["Copilot Studio agent"]
  Agent -->|"retrieval, only from<br/>registered libraries"| SP

  subgraph SP["SharePoint (per scope: org / department / team)"]
    Static["Approved – Static"]
    Dynamic["Approved – Dynamic"]
    Pending["Pending Approval"]
    Archive["Archive<br/>(never visible to the agent)"]
  end

  Agent -->|file submission| Flows["Power Automate<br/>approval workflow"]
  Flows --> Pending
  Entra["Entra ID<br/>security groups"] -. permissions .-> SP
  Purview["Purview<br/>retention labels"] -. 90-day deletion .-> Archive
```

### Delivery pipeline

```mermaid
flowchart LR
  PR["Pull request"] --> Validate["validate-pr<br/>config check · lint"]
  Validate --> Main["main"]
  Main --> Pre["Preflight<br/>validate · lint · dry run"]
  Pre --> Test["Test environment<br/>provision + import solution"]
  Test --> Gates["Red-team gates<br/>permission boundaries ·<br/>hallucination rate"]
  Gates --> Approval["Manual approval"]
  Approval --> Prod["Production"]
```

The managed Power Platform solution is packed **once** and the same artifact is promoted from
Test to Prod. CI authenticates with **OIDC (federated identity)**, so no client secrets are
stored in GitHub.

## Key design decisions

Each decision is recorded as an ADR in [`docs/adr/`](docs/adr/).

- **Lifecycle states are separate SharePoint libraries, not folders.** A knowledge source
  includes every subfolder of its URL, so separate libraries are what keeps unapproved and
  archived content out of the agent's reach.
- **Permissions only through Entra ID groups**, never for individual users. Scripts reconcile
  the actual state with the config and revoke anything that does not match.
- **One source of truth.** `ia-config.yaml` describes 21 scopes; sites, libraries and groups
  are generated from it. Environment-specific values live in separate dev/test/prod overlays.
- **No secrets in the repository.** Configuration holds Azure Key Vault references only.
- **Drift detection.** A scheduled read-only check reports missing groups, permission drift,
  retention label changes and administrator membership changes.
- **Auditability (GDPR).** Purview retention labels for archive content (90 days, unattended)
  and for workflow audit records (longer, with disposition review), plus periodic access-review
  reports.
- **Honest about hallucination.** Grounding reduces it but cannot eliminate it; the evaluation
  harness measures it instead of assuming it is solved.

## Tech stack

| Area | Technologies |
|---|---|
| AI & chat | Microsoft Copilot Studio, Microsoft Teams, Adaptive Cards |
| Content & identity | SharePoint Online, Entra ID, Microsoft Purview |
| Automation | Power Automate, Power Platform solutions (pac CLI) |
| Infrastructure as code | PowerShell 7, Microsoft Graph PowerShell, PnP.PowerShell, Exchange Online (Security & Compliance), YAML |
| CI/CD | GitHub Actions, microsoft/powerplatform-actions, OIDC |
| Secrets | Azure Key Vault |
| Testing & evaluation | Pester, Bot Framework Direct Line API |

## Repository layout

| Path | Contents |
|---|---|
| [`provisioning/`](provisioning/README.md) | 22 ordered PowerShell scripts (`00`–`21`), shared module, Pester tests, environment overlays |
| [`power-platform/`](power-platform/README.md) | Power Platform solution source: approval and reminder flows |
| [`copilot-studio/`](copilot-studio/README.md) | Agent configuration, topics, instructions (EN/PL) |
| [`adaptive-cards/`](adaptive-cards/README.md) | Adaptive Card templates and tests |
| [`evaluation/`](evaluation/README.md) | Evaluation harness: regression, permission-boundary and hallucination-rate tests |
| [`monitoring/`](monitoring/README.md) | Cost-per-conversation monitoring |
| [`compliance/`](compliance/access-reviews/README.md) | Access-review and drift reports (generated, not committed) |
| [`docs/`](docs/README.md) | ADRs, information architecture, requirements traceability, cost model, runbooks |
| [`.github/workflows/`](.github/workflows/README.md) | CI/CD pipelines |

## Getting started

Requirements: PowerShell 7+ and the modules listed in
[`provisioning/README.md`](provisioning/README.md#prerequisites).

Run the unit tests (no tenant needed):

```powershell
Install-Module Pester, powershell-yaml -Scope CurrentUser
Invoke-Pester provisioning/tests
Invoke-Pester adaptive-cards/tests
```

Provisioning a tenant runs the scripts in numeric order for one environment, for example:

```powershell
./provisioning/scripts/01-validate-config.ps1 -Environment dev
./provisioning/scripts/02-provision-entra-groups.ps1 -Environment dev -DryRun
```

In CI the same order runs automatically in
[`provision-environment.yml`](.github/workflows/provision-environment.yml).

## Documentation

- [Platform choice (ADR 0001)](docs/adr/0001-teams-knowledge-assistant-platform.md) · [Deployment pipeline (ADR 0004)](docs/adr/0004-deployment-pipeline.md)
- [SharePoint information architecture](docs/information-architecture/sharepoint-ia-design.md)
- [Requirements traceability matrix](docs/requirements/traceability-matrix.md)
- [Runbooks](docs/runbooks/README.md) · [Cost model](docs/cost-model/copilot-studio-agent-cost-model.md)

Developed with Claude Code as a coding assistant; [`CLAUDE.md`](CLAUDE.md) summarises the
project's hard constraints.

## License

[MIT](LICENSE)

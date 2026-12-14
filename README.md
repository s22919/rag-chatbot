Internal Knowledge Assistant (RAG on Microsoft 365)

last commit top language tested with Pester Show Image

Show Image Show Image Show Image Show Image Show Image Show Image Show Image Show Image

A chat assistant for Microsoft Teams that answers employees' questions only from approved company documents, in Polish or English. It cites its sources, says plainly when it has no answer, and shows each person only what their department or team is allowed to see. Employees can submit new documents straight from the chat; administrators approve them before the assistant can use them, and outdated content is archived and deleted on schedule.

The whole environment (access groups, document libraries, permissions and retention rules) is defined in one configuration file and rolled out by an automated pipeline through test and production.

Status: implemented as code and unit-tested; not yet deployed to a live Microsoft 365 environment.

What it does
Answers from approved knowledge only. General knowledge and web search are turned off, and every answer opens with an explicit "Yes, I found this" or "No answer found".
Respects permissions. A user only gets answers from documents their department or team is allowed to see.
Bilingual. It remembers each user's language and flags when the source is in the other language.
Document submission in the chat. The file is validated, the user picks a target scope, and administrators approve, reject, redirect or return it for correction. SLA reminders and escalations run automatically.
Points to pending content. If a document awaiting approval may answer the question, the assistant says so, without exposing its content.
Asks for contributions when it has no answer, with limits so it does not nag.
Architecture
SharePoint (per scope: org / department / team)
file submission
90-day deletion
retrieval, only from registered libraries
permissions
Employee Microsoft Teams
Copilot Studio agent
Approved – Static
Approved – Dynamic
Pending Approval
Archive (never visible to the agent)
Power Automate approval workflow
Entra ID security groups
Purview retention labels
Delivery pipeline
Pull request
validate-pr config check · lint
main
Preflight validate · lint · dry run
Test environment provision + import solution
Red-team gates permission boundaries · hallucination rate
Manual approval
Production

The managed Power Platform solution is packed once and the same artifact is promoted from Test to Prod. CI authenticates with OIDC (federated identity), so no client secrets are stored in GitHub.

Key design decisions

Each decision is recorded as an ADR in docs/adr/.

Lifecycle states are separate SharePoint libraries, not folders. A knowledge source includes every subfolder of its URL, so separate libraries are what keeps unapproved and archived content out of the agent's reach.
Permissions only through Entra ID groups, never for individual users. Scripts reconcile the actual state with the config and revoke anything that does not match.
One source of truth. ia-config.yaml describes 21 scopes; sites, libraries and groups are generated from it. Environment-specific values live in separate dev/test/prod overlays.
No secrets in the repository. Configuration holds Azure Key Vault references only.
Drift detection. A scheduled read-only check reports missing groups, permission drift, retention label changes and administrator membership changes.
Auditability (GDPR). Purview retention labels for archive content (90 days, unattended) and for workflow audit records (longer, with disposition review), plus periodic access-review reports.
Honest about hallucination. Grounding reduces it but cannot eliminate it; the evaluation harness measures it instead of assuming it is solved.
Tech stack
Area	Technologies
AI & chat	Microsoft Copilot Studio, Microsoft Teams, Adaptive Cards
Content & identity	SharePoint Online, Entra ID, Microsoft Purview
Automation	Power Automate, Power Platform solutions (pac CLI)
Infrastructure as code	PowerShell 7, Microsoft Graph PowerShell, PnP.PowerShell, Exchange Online (Security & Compliance), YAML
CI/CD	GitHub Actions, microsoft/powerplatform-actions, OIDC
Secrets	Azure Key Vault
Testing & evaluation	Pester, Bot Framework Direct Line API
Repository layout
Path	Contents
provisioning/	22 ordered PowerShell scripts (00–21), shared module, Pester tests, environment overlays
power-platform/	Power Platform solution source: approval and reminder flows
copilot-studio/	Agent configuration, topics, instructions (EN/PL)
adaptive-cards/	Adaptive Card templates and tests
evaluation/	Evaluation harness: regression, permission-boundary and hallucination-rate tests
monitoring/	Cost-per-conversation monitoring
compliance/	Access-review and drift reports (generated, not committed)
docs/	ADRs, information architecture, requirements traceability, cost model, runbooks
.github/workflows/	CI/CD pipelines
Getting started

Requirements: PowerShell 7+ and the modules listed in provisioning/README.md.

Run the unit tests (no tenant needed):

powershell
Install-Module Pester, powershell-yaml -Scope CurrentUser
Invoke-Pester provisioning/tests
Invoke-Pester adaptive-cards/tests

Provisioning a tenant runs the scripts in numeric order for one environment, for example:

powershell
./provisioning/scripts/01-validate-config.ps1 -Environment dev
./provisioning/scripts/02-provision-entra-groups.ps1 -Environment dev -DryRun

In CI the same order runs automatically in provision-environment.yml.

Documentation
Platform choice (ADR 0001) · Deployment pipeline (ADR 0004)
SharePoint information architecture
Requirements traceability matrix
Runbooks · Cost model

Developed with Claude Code as a coding assistant; CLAUDE.md summarises the project's hard constraints.

License

MIT

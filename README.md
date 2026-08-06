# Internal Knowledge Assistant (M365 / Teams)

Start with [`CLAUDE.md`](CLAUDE.md) — it's the compressed summary of every hard constraint this project has already settled (platform choice, IA rules, secrets model). Full reasoning behind each decision lives in [`docs/`](docs/README.md).

## Layout

| Path | Contents |
|---|---|
| [`docs/`](docs/README.md) | ADR, SharePoint IA design, requirements traceability, cost model |
| [`provisioning/`](provisioning/README.md) | PowerShell scripts that provision Entra groups, SharePoint sites/libraries, and retention policy from `docs/information-architecture/ia-config.yaml` plus per-environment overlays (`provisioning/environments/`) |
| [`power-platform/`](power-platform/README.md) | Unpacked Power Platform solution source (ALM via `pac` CLI, per ADR 0001) |
| [`copilot-studio/`](copilot-studio/README.md) | Agent-level config: knowledge source registration spec, topic inventory |
| [`adaptive-cards/`](adaptive-cards/README.md) | Adaptive Card JSON for bot-authored UI |
| [`evaluation/`](evaluation/README.md) | Grounding/hallucination sampling harness |
| [`compliance/`](compliance/access-reviews/README.md) | Access-review reports for admin group membership (GDPR accountability artifacts) |

## Secrets

No secrets are ever committed to this repo. Configuration is environment variables (non-secret values, Key Vault URIs, secret *names*) plus Azure Key Vault (actual credential material) — see [`provisioning/config/.env.example`](provisioning/config/.env.example) and rule 8 in `CLAUDE.md`.

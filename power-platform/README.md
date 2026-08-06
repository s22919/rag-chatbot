# Power Platform solution source

Per [ADR 0001](../docs/adr/0001-teams-knowledge-assistant-platform.md), ALM for the Copilot Studio agent and its supporting Power Automate flows goes through Power Platform solution export/unpack, not hand-authored XML.

## Workflow

1. Author/change the agent, topics, and flows in the Copilot Studio / Power Apps maker portal, inside the `KnowledgeAssistant` solution in the Dev environment.
2. Export the solution (unmanaged) and unpack it into source control:
   ```powershell
   pac solution unpack --zipfile KnowledgeAssistant.zip --folder solutions/KnowledgeAssistant/src --packagetype Unmanaged
   ```
3. Commit the unpacked source (`solutions/KnowledgeAssistant/src/`), PR-review it like any other text change.
4. Promotion to Test/Prod repacks (`pac solution pack`) and imports as a managed solution via Power Platform Build Tools (Azure DevOps) or the equivalent GitHub Actions task.

## Why this directory is currently empty

`solutions/KnowledgeAssistant/src/` is intentionally not pre-populated with placeholder `Solution.xml`/`Customizations.xml` — those are generated output from a real `pac solution unpack` run against an actual exported solution, and hand-fabricating content that merely *looks* like that output (fake GUIDs, fake schema) would be actively misleading to whoever unpacks the real thing here next. The directory is tracked via `.gitkeep` until the first real export lands.

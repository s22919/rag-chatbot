# Power Platform solution source

Per [ADR 0001](../docs/adr/0001-teams-knowledge-assistant-platform.md), ALM for the Copilot Studio agent and its supporting Power Automate flows goes through Power Platform solution export/unpack, not hand-authored XML — **with one deliberate, explicitly-flagged exception**, see below.

## Normal workflow (agent topics, and any change to the flows below going forward)

1. Author/change the agent, topics, and flows in the Copilot Studio / Power Apps maker portal, inside the `KnowledgeAssistant` solution in the Dev environment.
2. Export the solution (unmanaged) and unpack it into source control:
   ```powershell
   pac solution unpack --zipfile KnowledgeAssistant.zip --folder solutions/KnowledgeAssistant/src --packagetype Unmanaged
   ```
3. Commit the unpacked source (`solutions/KnowledgeAssistant/src/`), PR-review it like any other text change. **Automated**, as of [ADR 0004](../docs/adr/0004-deployment-pipeline.md): `.github/workflows/capture-dev-changes.yml` does steps 2-3 for you — export, unpack, open the PR — leaving only the review itself to a human.
4. Promotion to Test/Prod repacks (`pac solution pack`) once and imports the same managed artifact into both — **implemented**, GitHub Actions (`.github/workflows/promote.yml`), not Azure DevOps Build Tools; ADR 0001 left that choice open, ADR 0004 closed it. Both `evaluation/scripts/test-permission-boundaries.ps1` and `measure-hallucination-rate.ps1` (CLAUDE.md rules 26/27) run as required, blocking steps against Test before Prod is even attempted.

## Hand-authored solution source — the deliberate exception, and why

`solutions/KnowledgeAssistant/src/` used to be intentionally empty, on the reasoning that hand-fabricating content that merely *looks like* real `pac solution unpack` output (fake GUIDs, guessed schema) would be actively misleading to whoever unpacked the real thing here next.

That reasoning still holds in general — it's why the workflow above remains the default for everything else in this solution. It was **deliberately overridden once**, on 2026-08-07, for the 4 Power Automate flows implementing `docs/requirements/file-submission-workflow-design.md` (see [`solutions/KnowledgeAssistant/README.md`](solutions/KnowledgeAssistant/README.md) for what they are). The request was explicit: implement the workflow as flows in a solution, with the source committed and `pac`-deployable. Given that, the alternative to hand-authoring wasn't "wait for a real export" — it was not delivering what was asked for at all.

**What makes this different from just quietly ignoring the original caution:**

- Every placeholder GUID follows a visibly-artificial pattern (`00000000-aaaa-bbbb-cccc-0000000000NN`) rather than something that could pass for a real Dataverse-issued ID — nobody should mistake these for genuine identifiers.
- `src/Other/Solution.xml` and `src/Other/Customizations.xml` both carry an XML comment at the top stating plainly that they're hand-authored, not exported, and naming the specific parts that are least confidently correct (`Customizations.xml`'s `<Workflow>` element schema most of all).
- Each flow's `.json` file documents its own uncertain parts inline (connector `operationId` guesses, the child-flow call shape, the approval-timeout parameter name) rather than presenting them as settled.
- [`solutions/KnowledgeAssistant/README.md`](solutions/KnowledgeAssistant/README.md) has a **mandatory reconciliation procedure** — recreate one flow for real, unpack it, diff it against what's here, correct the drift — that must run before any of this is trusted against a real tenant. This is the same discipline this repo already applies to its least-verified PnP/Compliance PowerShell (`Get-KbClaimsLoginName`'s and `Connect-KbCompliance`'s docstrings): write the best-faith correct implementation, flag exactly what's unverified, require a real-environment check before production trust. Applied here to Dataverse solution XML instead of PnP cmdlets, for the first time in this repo.

**If you're extending this solution later:** go back to the normal maker-portal workflow above for anything new. Don't hand-author further flows the way these 4 were — this was a one-time, explicitly-requested exception with a documented reconciliation debt attached, not a new default way of working in this directory.

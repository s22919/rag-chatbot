# Copilot Studio agent config

Human-readable, hand-authored specs for what should be configured in the Copilot Studio maker portal — these are a source of truth to build against and keep in sync with, not an exported/importable artifact. The actual importable artifact is the unpacked solution under [`power-platform/solutions/KnowledgeAssistant/src/`](../power-platform/README.md).

- [`agent/agent-config.yaml`](agent/agent-config.yaml) — agent identity, languages, knowledge-source policy, actions.
- [`agent/instructions.en.md`](agent/instructions.en.md) / [`agent/instructions.pl.md`](agent/instructions.pl.md) — the agent-level system prompt (grounding, citation, no-answer, scope-boundary, language behavior), EN and PL.
- [`agent/instructions-design-note.md`](agent/instructions-design-note.md) — which of those behaviors a config setting actually guarantees versus which depend on the model following the wording, plus translation notes for the EN/PL pair.
- [`topics/README.md`](topics/README.md) — topic-by-topic requirement mapping.

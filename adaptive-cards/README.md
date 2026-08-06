# Adaptive Cards

Adaptive Card 1.5 JSON for bot-authored UI, per FR-9 (fixed conversation-start greeting, clickable options that also work when typed) and FR-5 (user-friendly interface for low-IT-literacy users — button-driven navigation over free-text-only prompts).

## Convention

- `Action.Submit` buttons carry a stable, language-independent `data.trigger` value matching a Copilot Studio Topic trigger phrase (see `copilot-studio/topics/README.md`) — so the button and typing the same keyword produce identical behavior.
- One file per language, `<card-name>.<lang>.json`, sharing the same `trigger` values across translations. Only display text (`text`, `title`) changes between language variants — never the trigger data.
- New static bot-authored cards follow this same EN/PL pairing pattern — see `copilot-studio/agent/agent-config.yaml`'s `languages.note`.

## Files

| File | Purpose |
|---|---|
| `greeting-card.en.json` | Conversation-start greeting, English |
| `greeting-card.pl.json` | Conversation-start greeting, Polish |

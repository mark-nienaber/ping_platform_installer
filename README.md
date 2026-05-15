# Ping Identity Skills Repository

This repository supports both Claude and Codex packaging without duplicating the underlying product documentation.

## Layout

- `claude-skills/`
  Canonical product documentation. These markdown files are the authoritative knowledge base. The Claude installer symlinks them into target projects and the Codex skill generator reads from here.

- `codex-skills/`
  Codex-native skill folders generated from `claude-skills/` by `scripts/generate_codex_skills.py`. Edit `claude-skills/` first, then regenerate.

- `plugins/`
  Shared plugins that carry both Claude metadata (`.claude-plugin/`) and Codex metadata (`.codex-plugin/`).
  - `plugins/architecture-diagrams/` — diagram creation plugin

- `scripts/`
  Repo automation, including Codex skill generation.

- `docs/agents/`
  Collaboration wrappers, prompt templates, and operator guidance for asking Claude or Codex narrow cross-check questions.

- `docs/`
  Source reference material used to build and maintain the skill content.

## Install Targets

### Claude

Install global Claude skills into `~/.claude/` and update `~/.claude/CLAUDE.md`:

```bash
./setup-claude.sh
./setup-claude.sh pingam pingone-aic
```

This makes the skills available in every Claude session on this machine.

Push skills to a directory (for remote servers or SSH sessions):

```bash
./setup-claude.sh --push /path/to/dir
./setup-claude.sh --push /path/to/dir pingam pingone-aic
```

This copies the actual files (not symlinks) and creates/updates a CLAUDE.md in the target directory.

### Codex Skills

Install global Codex skills into `~/.codex/skills`:

```bash
./setup-codex.sh list
./setup-codex.sh all
./setup-codex.sh pingam pingone-aic ping-identity-router
```

This makes the skills available in every Codex session that uses the default `~/.codex` home.

### Codex Plugins

Link repo plugins into `~/plugins` and register them in `~/.agents/plugins/marketplace.json`:

```bash
./setup-codex-plugin.sh list
./setup-codex-plugin.sh architecture-diagrams
```

## Collaboration Wrappers

Use the checked-in wrappers when you want one model to ask the other a bounded question.

```bash
scripts/ask-claude.sh --healthcheck
scripts/ask-codex.sh --healthcheck
```

Prompt templates:
- `docs/agents/prompts/CODEX_ASK_CLAUDE_PROMPT_TEMPLATE.md`
- `docs/agents/prompts/CLAUDE_ASK_CODEX_PROMPT_TEMPLATE.md`

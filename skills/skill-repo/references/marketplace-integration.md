<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Marketplace Integration

How skills reach the Lufox Claude Code Marketplace, and what to update there by hand.

## Separation from skill-repo rules

- **This document** explains what the catalogue holds and which of it is maintained by hand.
- **Discovery, SEO, catalog completeness, and orphan rules for the marketplace Hub** live only in the marketplace repository: **[`AGENTS.md` in `lufox-digital/claude-code-marketplace`](https://github.com/lufox-digital/claude-code-marketplace/blob/main/AGENTS.md)**.
- **Single skill repository quality** (README sections, `agents/openai.yaml`, GitHub Description/Topics, discovery YAML) lives here in **skill-repo-skill** — see [`repository-quality-rules.md`](repository-quality-rules.md), [`readme-template.md`](readme-template.md), [`skill-discovery-metadata.md`](skill-discovery-metadata.md).

Do **not** duplicate marketplace governance prose in skill-repo references; link instead.

## Overview

The [claude-code-marketplace](https://github.com/lufox-digital/claude-code-marketplace) is a catalogue of source references. It holds no copy of any skill: each entry in `.claude-plugin/marketplace.json` points at the skill repository, and Claude Code fetches the plugin (`SKILL.md`, `references/`, `scripts/`, `.claude-plugin/plugin.json` with its version) from that repository when a user installs or updates it.

There is no sync job. The scheduled `sync-skills.yml` workflow, `.sync-config.json`, the `skills/` copy and the `notify-marketplace.yml` trigger were removed in marketplace commit `5bbd2ba` (2026-01-19). Nothing in the marketplace changes when a skill repository changes.

## What the catalogue entry holds

```json
{
  "name": "my-skill",
  "description": "One short listing text, ≤ 300 characters (hard cap 500), unique.",
  "source": { "source": "github", "repo": "lufox-digital/my-skill" },
  "category": "development",
  "value_type": "..."
}
```

| Field | Origin | Kept up to date by |
|---|---|---|
| `source` | the skill repository | never changes unless the repository moves |
| `description` | written for the catalogue, usually shorter than `plugin.json`'s | **hand edit** in a marketplace PR |
| `category`, `value_type` | marketplace taxonomy (`AGENTS.md` there) | hand edit |
| plugin content and version | the skill repository | a release with a raised `plugin.json` version (see [`release-discipline.md`](release-discipline.md)); clients detect updates by that version |

Other marketplace surfaces with per-skill text, also maintained in the marketplace repository:

- the README catalogue row (`| <slug> | [repo](url) | short text |`), checked by `scripts/validate.sh`;
- the Codex catalogue `.agents/plugins/marketplace.json`, generated from the Claude catalogue by `scripts/sync-codex-marketplace.sh` (`--check` in CI);
- the Pages site under `site/`: per-slug data in `site/src/_data/` (see `site/AGENTS.md`, "Per-slug data") and the skill README, which the site fetches at build time (weekly rebuild, ADR-0004).

## When a skill's description or name changes

A change in the skill repository does not reach the catalogue on its own. In the same piece of work:

1. Open a PR in `lufox-digital/claude-code-marketplace` that updates `plugins[].description` (and the README catalogue row if its text changes). Keep the catalogue text short; it is a listing text, not a copy of `plugin.json`.
2. Run `scripts/sync-codex-marketplace.sh` and commit the regenerated Codex catalogue.
3. Run `./scripts/validate.sh` (description rules: present, ≤ 500, unique; README row; Codex catalogue in sync).
4. If the site shows the text (landing cards, German copy in `site/src/_data/descriptions_de.json`, social images), follow `site/AGENTS.md`; landing changes need refreshed visual baselines from CI.

The same applies to a renamed company or brand in descriptions: edit every affected entry by hand.

A changed plugin **name** has two cases:

- **Only the skill's manifest name changes** (`plugin.json` `name`): keep the catalogue `name`, so `/plugin install <name>@netresearch-claude-code-marketplace` keeps working, and map the new manifest name in the alias map (`codex_name`) of `scripts/sync-codex-marketplace.sh`, which the Codex catalogue needs to match the manifest (the existing `orocommerce` → `orocommerce-skills` entry is this case). Claude Code prefixes the plugin's skills and commands with the manifest name (`/<manifest-name>:<skill>`), so the namespace still changes; a changed `codex_name` also changes the Codex plugin identifier (`<codex_name>@<marketplace>`) that Codex configurations reference. Update documented command references and announce both the new prefix and the new Codex identifier.
- **The install identifier itself must change**: rename the catalogue `name`, the README row and the slug in every per-slug file under `site/src/_data/` that `site/AGENTS.md` ("Per-slug data") lists, e.g. `descriptions_de.json`, `details_de.json` and `outputs_en.json` (the site build fails on a missing key), adjust `codex_name` if the manifest name differs, and announce the new install command, because existing installs and documented commands break.

## Adding a skill to the marketplace

Prerequisites: the repository follows the standard structure, `.claude-plugin/plugin.json` has a valid version, and the repository is public.

In one marketplace PR: add the entry to `.claude-plugin/marketplace.json`, a README catalogue row, the regenerated Codex catalogue, and the per-slug site data listed in `site/AGENTS.md`. Run `./scripts/validate.sh`.

## User Installation

### Add Marketplace

```bash
/plugin marketplace add lufox-digital/claude-code-marketplace
```

### Browse Skills

```bash
/plugin
```

### Install Skill

```bash
/plugin install {plugin-name}@netresearch-claude-code-marketplace
```

`{plugin-name}` is the entry's `name` in the catalog, not necessarily the repo
name. `marketplace add` must point at the catalog repo — pointing it at an
individual skill repo fails, because a skill repo ships
`.claude-plugin/plugin.json`, not `.claude-plugin/marketplace.json`. See
[`installation-methods.md`](installation-methods.md) for the marketplace-free
skills-directory route.

## Benefits of Marketplace Distribution

| Benefit | Description |
|---------|-------------|
| Discoverability | All skills in one place |
| Curation | Quality-controlled collection |
| Versioning | The version is the one in the skill repository's `plugin.json` |
| Updates | Plugin content comes straight from the skill repository |
| Simplicity | One-command installation |

## Troubleshooting

### Skill not appearing

1. Check that `.claude-plugin/marketplace.json` in the marketplace has an entry for the skill and `./scripts/validate.sh` passes there.
2. Verify the source repository is public and `.claude-plugin/plugin.json` is valid.
3. Refresh the marketplace on the client (`/plugin marketplace update`).

### Outdated content or version

The client reads plugin content and version from the skill repository. First confirm that the skill repository released the change with a raised `.claude-plugin/plugin.json` version; then update the plugin on the client. Only the catalogue fields (description, category, value type) live in the marketplace and need a marketplace PR.

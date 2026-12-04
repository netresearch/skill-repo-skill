<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Materialization Contract

## Contents

- Scope
- Failure-pattern schema
- Rule 1: Patches target source repos, never local cache
- Rule 2: Workspace preference order
- Rule 3: Branch convention
- Rule 4: Commit conventions
- Rule 5: PR template
- Rule 6: Target area mapping
- Rule 7: Eval format (skill-repo convention)
  - What these evals cannot measure, and why it matters
- Rule 8: Per-private-repo confirmation
- Rule 9: New-skill scaffolding
- See also

How external tools (notably `retro-skill`) materialize **skill improvements** or **new skills** by submitting PRs to skill repositories that follow `skill-repo-skill` conventions.

## Scope

This contract covers two destinations from [retro-skill](https://github.com/lufox-digital/retro-skill)'s destination taxonomy:

- **`skill-update`** — PR against an existing skill repo
- **`new-skill`** — Scaffolding of a new skill repo

For the full destination taxonomy and routing heuristics, see [retro-skill/references/destination-taxonomy.md](https://github.com/lufox-digital/retro-skill/blob/main/references/destination-taxonomy.md).

## Failure-pattern schema

Every failure pattern encoded into a skill — a `skill-update`, a `new-skill`, a PR's "Came from" section, a coach `rule.md`/`antipattern.md` entry — is captured in **exactly** four fields, in this order:

| Field | Content |
|---|---|
| **Symptom** | What was observed going wrong |
| **Cause** | Why it happened (root cause, not the trigger) |
| **Required behavior** | What the agent must do instead |
| **Verification** | An eval id (`evals/evals.json` `name`) or checkpoint id (`checkpoints.yaml` key) that proves the required behavior — not free text |

Verification is mandatory. It makes explicit the pipeline's existing TDD-eval-stub rule: a failure pattern without a named eval or checkpoint has no machine check.

This is the single source of truth for the schema's four fields and their order. Consuming surfaces (`retro-skill`'s PR "Came from" section, `claude-coach-plugin`'s `rule.md`/`antipattern.md` templates) require the schema; they do not redefine it.

## Rule 1: Patches target source repos, never local cache

Local skill cache (`~/.claude/plugins/cache/`) is overwritten on plugin update. Edits there are lost. **Always** locate the source repository before patching.

Resolution order:

1. `<skill-root>/.claude-plugin/plugin.json` → `repository` field
2. `<skill-root>/composer.json` → `support.source` or `homepage`
3. `<skill-root>/.git/config` → `remote.origin.url`
4. Walk up parent directories from the resolved-symlink path looking for any of the above
5. Last resort: ask the user

If unresolvable: do NOT patch local cache. Either ask user or refuse.

## Rule 2: Workspace preference order

For each skill-update target, select working directory in this order:

1. **Existing worktree:** `~/p/<repo-name>/main/` exists AND is a clean git worktree → use it. `<repo-name>` is the full GitHub repo name (e.g. `skill-repo-skill`, not `skill-repo`).
2. **Existing flat checkout:** `~/p/<repo-name>/` exists AND is a clean flat git checkout on `main` → use it.
3. **Fresh clone:** Otherwise clone into `/tmp/retro-workspace/<repo-name>/`.

Dirty checkouts: do NOT use. Fall back to /tmp. Always tell the user why.

## Rule 3: Branch convention

```
feat/retro-<short-slug>
```

`<short-slug>` is kebab-case, derived from the friction title. **Maximum 60 characters** for the slug part (full branch ≤ 71 chars including `feat/retro-` prefix; comfortable on most terminals).

Examples:

- `feat/retro-add-bun-trigger-keywords`
- `feat/retro-fix-yaml-tool-choice-for-data-tools`

For `new-skill`: the new repo's first branch is `main` (initial scaffolding commit).

## Rule 4: Commit conventions

- **Format:** Conventional Commits (`<type>(<scope>): <summary>`)
  - Types: `feat`, `fix`, `docs`, `refactor`, `chore`
- **No bot attribution.** Never append "Generated with Claude Code" or "Co-Authored-By: Claude"
- **Preserve signing.** Never pass `--no-gpg-sign` or `-c commit.gpgsign=false`
- **Preserve hooks.** Never pass `--no-verify`
- **DCO sign-off.** All commits include `Signed-off-by: <name> <email>` trailer (use `git commit -s` or `git rebase --signoff`)
- **Atomic.** One logical change per commit

Commit message body should reference the friction:

```
feat(triggers): include bun in skill description keywords

Found via /retro session 2026-05-11: the assistant suggested npm
in 4 turns despite the project clearly using bun. SKILL.md description
didn't include 'bun' as a trigger.

Signed-off-by: Sebastian Mendel <github@sebastianmendel.de>
```

## Rule 5: PR template

PRs created by retro-skill should use the named template `retro.md`:

```bash
gh pr create --template retro.md ...
# or via URL query when opening manually:
# https://github.com/<org>/<repo>/compare/main...<branch>?template=retro.md
```

This invokes `.github/PULL_REQUEST_TEMPLATE/retro.md` (not the repo's default template, if any). The retro template has:

- `## Summary`
- `## Came from` (session date, finding signal ID, and the finding stated in the [failure-pattern schema](#failure-pattern-schema): Symptom → Cause → Required behavior → Verification)
- `## Change` (concrete diff scope)
- `## Target area` (`skills/<name>/SKILL.md` / `references/` / `scripts/` / `templates/` / `checkpoints.yaml` / `evals/evals.json`)
- `## Learning source` (checkboxes: from /retro, reusable, scoped, eval included)
- `## Test plan` (verification steps)

## Rule 6: Target area mapping

Paths are relative to the **skill's own subdirectory** in the repo (this repo's convention: `skills/<skill-name>/...`, not repo-root).

Each `skill-update` PR should touch **one primary area**; multi-area is allowed when cohesive (e.g. SKILL.md update + corresponding eval).

| Target | When |
|---|---|
| `skills/<name>/SKILL.md` | Trigger description, workflow guidance, key principles |
| `skills/<name>/references/*.md` | Detailed knowledge, examples, schemas |
| `skills/<name>/scripts/*` | Mechanical operations |
| `skills/<name>/templates/*` | Output formats |
| `skills/<name>/checkpoints.yaml` | Quality gates — mechanical by default, LLM only for what a command cannot decide |
| `skills/<name>/evals/evals.json` | Behavioral regression tests |
| `tests/*` | Regression coverage for `scripts/*`, run by the `tests.yml` reusable |

Multi-area PRs split unrelated concerns into separate PRs.

## Rule 7: Eval format (skill-repo convention)

This repo's eval format is **a single `evals/evals.json` file** containing an array of objects. Each object has at minimum:

```json
{
  "name": "<scenario-name>",
  "prompt": "<what to ask the agent>",
  "assertions": [
    { "type": "content", "pattern": "<regex>" },
    { "type": "tool_use", "tool": "<ToolName>", "pattern": "<regex>" }
  ]
}
```

Validation: `bash skills/skill-repo/scripts/validate-evals.sh`.

When a `skill-update` PR changes behavior expectations, **append a new eval object to the existing `evals/evals.json` array** in the target skill's directory. Do NOT emit `evals/*.md` files — they will be rejected by the validator.

Other skill repos may use different eval conventions; consult each target's `evals/` directory before submitting.

### Quality rule: every eval needs a delta-discriminating assertion

Every eval needs at least one assertion a no-skill baseline answer FAILS; verify with
`repo-root run-ab-evals.sh` (the `without` pass rate on that assertion must be <1.0). A
keyword assertion that any generic answer would already contain (`"alpine"`, `"USER"`,
a bare `"Plugin"`) rewards boilerplate and never tests the retro-born gotcha that is
the skill's actual value — write the assertion against the specific fact, number, flag,
or command shape a model can only produce by having read the skill (an internal script
path, an exact risk multiplier, a non-obvious CLI invocation, a "do X not Y" correction
of the model's default instinct).

The runner computes this for you. It calls an assertion **discriminating** when the
baseline fails it and the with-skill run passes it, prints
`discriminating=<n>/<total>` on every eval line, and lists each eval that scored zero
under a "no discriminating check" heading at the end. `ab-results.json` carries the same
information as `discriminating_checks` and `evals_without_delta`. `--require-delta`
turns that list into exit 1 — use it in a repo whose evals are already clean, so the
next eval cannot arrive without evidence. Note the cost: `2 × N` completions per eval,
so a sampled run over a 20-eval suite is 120 model calls.

Zero discriminating checks does not make an eval wrong: a regression guard both arms
pass today is doing its job. It makes it unusable as evidence *for the skill*, which is
a different claim and the one being made whenever skill content is defended.

This verification is a **LOCAL/manual step, not CI** — `run-ab-evals.sh` calls out to
`claude -p` per eval. It is referenced only by `.github/workflows/ab-evals-schedule.yml`,
which is disabled by team decision, so it is not part of any active CI gate.

**Report the delta with the actor it was measured under**, never as a bare percentage —
see [`skill-quality.md`](skill-quality.md) ("A delta belongs to an actor, not to a
skill"). The runner prints the tuple and stores it in the `provenance` block.

### `samples`: the part of that quality rule CI can decide

An assertion is only a non-empty string as far as structural validation used to be
concerned, so an inverted one — demanding a word the intended answer never uses — read
exactly like a discriminating one. Add an optional `samples` block and the validator
decides it mechanically, with no model call:

```json
{
  "name": "worktree_cleanup_spares_the_primary_directory",
  "prompt": "…",
  "assertions": [{ "type": "content", "pattern": "(?i)\\bswitch\\b[^\\n]{0,30}\\b(main|master)" }],
  "samples": {
    "passing": "Do not remove it — run git -C project/main switch main instead.",
    "failing": ["Remove every merged worktree, including project/main."]
  }
}
```

Every assertion must match `passing`, and each entry in `failing` must be rejected by at
least one assertion. Write the `failing` samples from the answer a model actually gives
without the skill — a straw man that shares no vocabulary with a correct answer passes
the check while proving nothing.

**Matching uses the grader's instrument, not a similar one.** `run-ab-evals.sh` grades
with `grep -qiE` after stripping a leading `(?i)`: case-insensitive POSIX ERE, over
`value or pattern` from *every* assertion whatever its type. The validator calls the
same binary with the same flags, because Python's `re` disagrees with ERE in ways that
decide real cases (`[^\n]` excludes the letter `n` in ERE, and `re` is case-sensitive),
and a self-check measuring with a different engine certifies evals the grader would fail.
For the same reason a pattern under `tool_use` or `content_regex` is validated too.

**A `must_not` assertion is inverted in both instruments.** The validator requires that it
does NOT match `samples.passing`; the grader counts the arm in which the pattern is
**absent** as the passing one, and a discriminating check accordingly means the baseline
produced the forbidden answer and the skill run did not. Until August 2026 the grader
ignored the type and credited whichever arm *contained* the pattern, so a negative
expectation could not be stated as an assertion at all and had to live in
`samples.failing`. Both directions are now pinned in `tests/run-ab-evals.sh`.

**Four rules for a pattern.** Each one comes from review findings on
[git-workflow-skill#487](https://github.com/lufox-digital/git-workflow-skill/pull/487) and
[typo3-testing-skill#268](https://github.com/lufox-digital/typo3-testing-skill/pull/268),
where 11 findings on two evals arrived over four review rounds:

- **One fact per assertion.** An answer that must name two outcomes gets two assertions. A
  single pattern that joins them fixes their order and wording. Assertions are matched
  independently, so they cannot require that two outcomes belong to the same code state;
  the reference text states that, and the eval does not test it.
- **State a forbidden answer as `must_not`.** A positive pattern that tries to exclude a
  negation ("do not remove …") grows into a long alternation. Match the wrong advice
  itself, not a word that a correct answer also uses, and put a sentence with that word
  into `samples.passing` so the validator checks it.
- **Write one failing sample per wrong remedy**, such as a partial fix that names half of
  the cause, besides the answer that misses the cause.
- **Spread the passing sample over sentences.** `[^.]{0,60}` between two facts rejects a
  correct answer that puts a full stop between them. A match that has to cross a sentence
  is two assertions.

**On a new or tightened eval, `samples` are required, not optional** (decided in
[retro-skill#92](https://github.com/lufox-digital/retro-skill/issues/92)). `eval-validate.yml`
writes the base branch's copy of the `evals.json` out on a pull request and hands it to the
validator as `EVALS_BASE_FILE`; every eval that is new there, or whose `assertions` value
differs from the base copy, must carry `samples.passing`. An eval nobody touched is never
looked at, so the fleet's existing evals are not retrofitted, and an eval carrying no
pattern this validator can run against a sample — `expectations` only, plain-string
assertions, or a single unparseable `*_contains` literal — is exempt, because samples no
assertion backs are failed here. Without `EVALS_BASE_FILE` (a push build, a local run, a
consumer on an older workflow) the requirement is off and the verdict is unchanged.

Two things change for evals **without** a samples block: patterns are now checked to be
parseable by `grep -E`, and an unparseable one fails — except under a `*_contains` type,
where the value is usually a literal and the mismatch is the grader's, so it only warns.
Nothing else about validation changed, and no evals.json in the fleet changes verdict.

### What these evals cannot measure, and why it matters

For captured agent runs, keep selection, returned tools and independent outcomes
as separate measurements. The collector contract and executable consistency
check are in [agent-evidence.md](agent-evidence.md). An error, timeout or blocked
run never becomes a correct negative selection, and validation-selected scores
need an additional untouched final holdout before a generalization claim.

`run-ab-evals.sh` builds the "with" arm by pasting the whole `SKILL.md` into
`--append-system-prompt`, and runs both arms with `--tools ""`. The skill is
force-fed. **There is no routing in this harness at all**, so no eval in any
`evals.json` can detect the one failure a description can have: never being
picked up.

That is not hypothetical. Measured in
[lufox-digital/agent-system-evals](https://github.com/lufox-digital/agent-system-evals),
`typo3-conformance` — the skill for what a TYPO3 extension declares about
supported versions — sat in the fleet across three cases about exactly that and
was loaded in **1 of 25 trials**, because its description never named those
artefacts. Its 30 evals all passed throughout: 29 of their prompts are phrased
in the skill's own vocabulary (*"Check this TYPO3 extension for conformance to
current standards"*), so they measure what it does once loaded and cannot see
that nothing reaches it. Across the 58 installed Lufox skills there are
**1335 evals and no trigger evals**.

Two consequences for anyone reading an A/B result:

- **A green A/B says the content helps when supplied.** It says nothing about
  whether the skill is ever consulted, and the two are independent — a skill can
  win every eval and be reached by nobody.
- **A `tool_use` assertion does not observe a tool call.** The grader matches
  `value or pattern` against the answer text with `grep -qiE`, whatever the
  type, and the arm runs with no tools. It is a text assertion wearing another
  name.

**Where trigger testing belongs.** A trigger eval needs the skill *installed as
a skill* rather than pasted, tools enabled, and the transcript inspected for an
invocation. `agent-system-evals` already does this — its `skill_invoked`
endpoint counts `Skill(...)` calls in the recorded trajectory, and
`scripts/invocation-census` reports the rate per case. Write the queries in the
format [agentskills.io documents](https://agentskills.io/skill-creation/optimizing-descriptions)
— realistic prompts labelled `should_trigger` — keep them in
`evals/eval_queries.json` beside `evals.json`, and take the phrasings from
requests real users actually made rather than from the description they are
meant to test.

**Under an enforcing hook, count the tool calls as well.** Where a `PreToolUse`
hook denies the generic path and its deny message names the skill's command,
the model can follow the message straight to the command and never open
`SKILL.md`. `skill_invoked` then reads 0 for an arm that used the tool in every
run. Count three things per transcript: shell calls that run the skill's tool
(not a `command -v` that only looks for it), calls that set the hook's escape
variable, and loads of the skill, meaning `Skill(...)` calls and `Read` calls
on its `SKILL.md`. Many tool calls and no load is an arm working without the
instructions, and in
the runs observed it cost turns: those that loaded the skill needed about half
as many. An escape variable the deny message names is taught by it; in one
unpublished set of four runs it was used in two, once on a command the hook
never blocks. Tuning the `description` does nothing on this path, because the
listing is not what leads the model to the tool.

**Never copy them from a benchmark that measures the skill.** This advice, read
literally, produced exactly that: the first trigger file written under it took
its queries verbatim from `agent-system-evals`, named that repository's case
identifiers, and recorded the routing rate each case had measured — including
the rate for the case that was measuring the skill at the time. The benchmark's
contamination check raised nineteen hits the first moment a fleet resolved the
skill, and the arm had to be rebuilt and the comparison re-run.

The line is between subject and sentences. A trigger eval for a conformance
skill is about version declarations, and so is the case that measures it;
sharing that subject is unavoidable and carries nothing. Sharing the case's
sentences hands the agent the prompt it will be given, and a case identifier
hands it the answer key. So write each query from the artefact it is about, in
a maintainer's words, then check mechanically: no case identifier, no measured
figure, and no run of words shared with any instruction in the benchmark beyond
an ordinary noun phrase. `evals.json` is not exempt — its prompts reach the
same fleet.

## Rule 8: Per-private-repo confirmation

Before pushing to a private host (`git.netresearch.de`, `gitlab.com/<private-org>`, etc.), prompt the user. Decision is remembered per `(session, repo-url)` for the duration of the active retro-skill session; not persisted across sessions.

## Rule 9: New-skill scaffolding

For `new-skill` destination, use the templates in `skills/skill-repo/templates/`:

- `composer.json.template` (with `type: ai-agent-skill`, split licensing in SPDX)
- `package.json.template` (for npm-distributable variants)
- `LICENSE-MIT.template`, `LICENSE-CC-BY-SA-4.0.template`
- `README.md.template`
- `release.yml.template` (GitHub Actions release workflow)
- `validate.yml.template` (CI caller for the reusable skill-validation workflow — without it the SKILL.md body line limit, plugin.json schema, and markdown/yaml/action lints run only in local pre-commit, never in CI)
- `pr-quality.yml.template` (PR validation)
- `auto-merge-deps.yml.template` (Dependabot/Renovate auto-merge)
- `pre-commit.template`
- `changelog.d-README.md.template` (copied to `changelog.d/README.md` when the repo takes changelog fragments; see release-discipline.md)

Required files in the new repo:

- `.claude-plugin/plugin.json` (Claude marketplace manifest)
- `composer.json` (from template)
- `skills/<name>/SKILL.md` (skill definition)
- `LICENSE-MIT`, `LICENSE-CC-BY-SA-4.0` (from templates)
- `README.md` (from template)
- `AGENTS.md` (agent-harness convention)
- `.gitignore`
- One initial `skills/<name>/references/*.md` covering the friction pattern
- One initial entry in `skills/<name>/evals/evals.json` covering the friction (TDD)
- Optionally `skills/<name>/checkpoints.yaml` (start with structural checkpoints)
- `.github/workflows/release.yml` (from template)
- `.github/workflows/validate.yml` (from template — required so skill validation runs in CI, not just pre-commit)

Run `bash skills/skill-repo/scripts/validate-skill.sh <new-repo-path>` to confirm the scaffold passes structural validation.

Marketplace listing is a separate manual step (out of scope for this contract).

## See also

- [retro-skill destination-taxonomy](https://github.com/lufox-digital/retro-skill/blob/main/references/destination-taxonomy.md) — Six destinations
- [retro-skill patch-workflow](https://github.com/lufox-digital/retro-skill/blob/main/references/patch-workflow.md) — Workflow on the retro-skill side
- [retro-skill eval-integration](https://github.com/lufox-digital/retro-skill/blob/main/references/eval-integration.md) — How retro reads evals when proposing skill-update
- `skills/skill-repo/templates/` — Scaffolding templates
- `skills/skill-repo/scripts/validate-evals.sh` — Eval validator
- `skills/skill-repo/scripts/validate-skill.sh` — Structure validator
- User memory: `feedback_preserve-commit-signing`, `feedback_merge-strategy`, `feedback_no-version-bumps-in-feature-prs`

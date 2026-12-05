#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# validate-skill.sh - Validate Lufox skill repository structure
# Usage: ./validate-skill.sh [--license-model=split|declared] [repo-root-path]
#
# Checks: SKILL.md frontmatter, body line count, composer.json, plugin.json,
#          cross-file consistency, required files
# Env:    STRICT_README=1 (also true/yes, case-insensitive) promotes README heading misses from warnings to errors
#         LICENSE_MODEL=declared (internal repos) accepts any licence file instead of LICENSE-MIT + LICENSE-CC-BY-SA-4.0;
#         --license-model=declared does the same where no environment can be set (a pre-commit hook's args)
# Exit: 0 = valid, 1 = errors found

set -euo pipefail

if [[ "${1:-}" == --license-model=* ]]; then
    LICENSE_MODEL="${1#--license-model=}"
    shift
fi
REPO_DIR="${1:-.}"
ERRORS=0
WARNINGS=0
NAME=""

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

error() { echo -e "${RED}ERROR:${NC} $1"; ((ERRORS++)) || true; }
warning() { echo -e "${YELLOW}WARNING:${NC} $1"; ((WARNINGS++)) || true; }
success() { echo -e "${GREEN}OK:${NC} $1"; }

# Check python3 availability (required for JSON parsing)
if ! command -v python3 &>/dev/null; then
    echo -e "${RED}ERROR:${NC} python3 is required for JSON parsing but not found in PATH"
    exit 1
fi

echo "Validating skill repository: $REPO_DIR"
echo "========================================"

# --- Discover every SKILL.md ---
# A repo may ship several skills. Validating only the first one meant the rest
# had no frontmatter check, no "Use when" check and no word count: matrix-skill
# reported a single 498-word line for skills/matrix-administration while
# matrix-communication sat at 896 words, over the cap, for as long as the repo
# existed (issue #214). Every skill found is validated and every finding counts
# toward the exit code.
SKILL_FILES=()
if [[ -f "$REPO_DIR/SKILL.md" ]]; then
    SKILL_FILES+=("$REPO_DIR/SKILL.md")
fi
for f in "$REPO_DIR"/skills/*/SKILL.md; do
    if [[ -f "$f" ]]; then
        # A skills/<name>/SKILL.md that is the root file (symlink or hardlink)
        # would otherwise be reported twice under two names.
        if [[ ${#SKILL_FILES[@]} -gt 0 && "$f" -ef "${SKILL_FILES[0]}" ]]; then
            continue
        fi
        SKILL_FILES+=("$f")
    fi
done

# --- Python floor: 3.11 through uv ---
# `python3` names whatever interpreter the host has first on PATH; on macOS
# with the Command Line Tools that is 3.9, and a script using
# itertools.pairwise or datetime.UTC crashed there (retro-skill#201). An
# executable scripts/*.py declares `requires-python = ">=3.11"` (3.11 is the
# oldest Python upstream still supports) in a PEP 723 block and starts with
# the shebang `#!/usr/bin/env -S uv run --script`, and the docs that start it
# write `uv run <path>.py`. uv reads the block only when the script path
# follows `uv run`; `uv run python x.py` takes the interpreter from
# `.python-version` or the system unless `--python` names one. Non-executable
# .py files are modules loaded by path and are not checked, and a call is
# reported only when it names a script the repository ships, so example code
# in a reference stays quiet. Errors since every netresearch skill repository
# on GitHub that calls this validator was migrated (2026-10-25). The parser is
# regex-only: the validator itself runs on any python3.
#
# The repository-level run also reads hooks/hooks.json for a path placeholder
# (`${CLAUDE_PLUGIN_ROOT}`, `${CLAUDE_PLUGIN_DATA}`, `${CLAUDE_PROJECT_DIR}`)
# outside double quotes in a shell-form command: Claude Code runs it through `sh -c`,
# a space in the install path splits it, and the hook cannot open its script.
# A guard then fails with uv's exit 2, which blocks the tool call. A warning,
# reported as `QUOTE <path>: <command>`.
#
# py_floor_scan <repo-dir> <skill-dir|""> <doc>... prints one line per finding,
# `HEADER <path>: <spec>`, `SHEBANG <path>` or `CALL <path>:<line>: <call>`,
# paths relative to the repository. With a skill dir it checks that skill's
# scripts/; without one (the repository-level run over commands/*.md and
# hooks/hooks.json) it checks the root scripts/ and hooks/ files that
# hooks.json names, since a hook starts them on every matching tool call.
# Calls count when they name any script the repository ships.
py_floor_scan() {
    python3 - "$@" <<'PYEOF' 2>/dev/null || true
import os, re, sys
from pathlib import Path

repo = Path(sys.argv[1])
skill = Path(sys.argv[2]) if sys.argv[2] else None
SHEBANG = "#!/usr/bin/env -S uv run --script"
block = re.compile(r"(?m)^# /// script$\s((?:^#(?:| .*)$\s)+)^# ///$")
floor = re.compile(r"(?:>=|~=|==)\s*3\.(\d+)")
hooks = repo / "hooks" / "hooks.json"
named = set(re.findall(r"[\w-]+\.py", hooks.read_text(encoding="utf-8", errors="replace"))) if hooks.is_file() else set()
root_dirs = {(repo / "scripts").resolve(), (repo / "hooks").resolve()}
if skill:
    checked = sorted((skill / "scripts").glob("*.py"))
else:
    # A root SKILL.md makes repo/scripts that skill's scripts/: already checked.
    dirs = [repo / "hooks"] + ([] if (repo / "SKILL.md").is_file() else [repo / "scripts"])
    checked = sorted(p for d in dirs for p in d.glob("*.py") if p.name in named)
for path in checked:
    executable = os.access(path, os.X_OK)
    # A root scripts/ or hooks/ file that hooks.json names is an entry point
    # whatever its mode: a hook starts it as `uv run <path>`, which needs no
    # executable bit. That holds in the root-SKILL.md layout too.
    hook_named = path.name in named and path.parent.resolve() in root_dirs
    if not path.is_file() or not (executable or hook_named):
        continue
    text = path.read_text(encoding="utf-8", errors="replace")
    m = block.search(text)
    spec = None
    if m:
        r = re.search(r'(?m)^#\s*requires-python\s*=\s*["\']([^"\']*)["\']', m.group(1))
        spec = r.group(1) if r else None
    minor = [int(x) for x in floor.findall(spec or "")]
    if not minor or min(minor) < 11:
        print(f"HEADER {path.relative_to(repo)}: {spec or 'no requires-python'}")
    # A file that is not executable is never run directly; its shebang is moot.
    elif executable and text.split("\n", 1)[0].rstrip("\r") != SHEBANG:
        print(f"SHEBANG {path.relative_to(repo)}")

if not skill and hooks.is_file():
    import json

    def unquoted(cmd):
        # Track shell quoting; only double quotes make a placeholder safe. In
        # single quotes `sh -c` passes it on unexpanded: as a literal path, or
        # to an inner `sh -c '…'` that expands and splits it.
        quote, i = None, 0
        while i < len(cmd):
            c = cmd[i]
            if quote != '"' and cmd.startswith("${CLAUDE_", i) and re.match(
                r"\$\{CLAUDE_(?:PLUGIN_ROOT|PLUGIN_DATA|PROJECT_DIR)\}", cmd[i:]
            ):
                return True
            if c == "\\" and quote != "'":
                i += 2
                continue
            if c in "\"'" and quote in (None, c):
                quote = None if quote else c
            i += 1
        return False

    try:
        config = json.loads(hooks.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        config = {}
    for groups in (config.get("hooks") or {}).values() if isinstance(config, dict) else ():
        for group in groups if isinstance(groups, list) else ():
            for h in (group.get("hooks") or []) if isinstance(group, dict) else ():
                # Exec form (`args` set) passes each element as one argument.
                if isinstance(h, dict) and isinstance(h.get("command"), str) and "args" not in h and unquoted(h["command"]):
                    print(f"QUOTE {hooks.relative_to(repo)}: " + h["command"].replace("\\", "\\\\"))

shipped = {p.name for p in repo.glob("skills/*/scripts/*.py")}
for d in (skill / "scripts" if skill else None, repo / "scripts", repo / "hooks"):
    if d:
        shipped |= {p.name for p in d.glob("*.py")}

# Disjoint alternatives (`$(` only as a substitution; `-X`/`-W` with their
# argument or any other option): no exponential backtracking.
arg = r"(?:\$\([^)]*\)|\$(?!\()|\"|[^\s\"$])*?"
# Any directory counts, also one kept in a variable (`python3 "$S"/x.py`), but
# there must be one: a bare `python3 x.py` is usually prose about a call. The
# file name must be one the repository ships.
call = re.compile(
    r"(?<![\w.-])(?:python3?|py\s+-3)(?:\s+-(?:[XW]\s+[^\s-]\S*|(?![XW]\s)[\w-]+))*\s+"
    + arg + r"[/\\](?P<name>[\w-]+\.py)\b"
)
for doc in map(Path, sys.argv[3:]):
    if not doc.is_file():
        continue
    # Join shell continuations (a trailing `\`) into one logical line and
    # report the line it starts on.
    logical, first, buf = [], None, ""
    for n, line in enumerate(doc.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        first = first or n
        if line.endswith("\\"):
            buf += line[:-1] + " "
            continue
        logical.append((first, buf + line))
        first, buf = None, ""
    if buf:
        logical.append((first, buf))
    for n, line in logical:
        for m in call.finditer(line):
            if m.group("name") not in shipped:
                continue
            # `python3 -c "…x.py…"` runs inline code that merely mentions the file.
            if re.search(r"\s-c\b", m.group(0)):
                continue
            # The command this interpreter belongs to starts after the last
            # `;`, `&` or `|`. `uv run --python X python …` is fine there;
            # `uv run python …` without --python is not.
            segment = re.split(r"[;&|]", line[: m.start()])[-1]
            if re.search(r"\buv run\b", segment) and re.search(r"--python\b", segment):
                continue
            # `\"` is a quote escaped inside a JSON string (hooks.json).
            shown = m.group(0).replace('\\"', "").replace('"', "")
            # warning() prints with `echo -e`; a Windows path's `\c` would end it.
            print(f"CALL {doc.relative_to(repo)}:{n}: " + shown.replace("\\", "\\\\"))
PYEOF
}

# py_floor_report <py_floor_scan output>
py_floor_report() {
    local line
    while IFS= read -r line; do
        case "$line" in
            "HEADER "*) error "${line#HEADER } - declare requires-python = \">=3.11\" in a PEP 723 block and the shebang '#!/usr/bin/env -S uv run --script'; see repository-quality-rules.md, section \"Python-Skripte\"" ;;
            "SHEBANG "*) error "${line#SHEBANG } - start the file with '#!/usr/bin/env -S uv run --script'; run directly, it otherwise starts the host python3 (macOS python3 is 3.9)" ;;
            "CALL "*) error "${line#CALL } - start Python scripts with 'uv run <path>.py' (or 'uv run --python 3.11 python ...'), not python3 (macOS python3 is 3.9)" ;;
            "QUOTE "*) warning "${line#QUOTE } - put the placeholder in double quotes (\"\${CLAUDE_PLUGIN_ROOT}/...\") or use exec form with args; unquoted, a space in the install path splits it; see plugin-hooks.md" ;;
        esac
    done <<<"$1"
}

# --- Per-skill checks ---
# Every message names the file it is about, so a finding in a multi-skill repo
# is attributable without counting output lines.
validate_skill_md() {
    local skill_file="$1"
    local rel="${skill_file#"$REPO_DIR"/}"
    local skill_name=""
    # Declared local so nothing carries over from the previous skill in the loop.
    local closing_line frontmatter extra_fields field_names desc compat
    local desc_chars body_lines skill_body base unnamed linked_from ref_lines
    local relative_paths count skill_dir skill_dir_rel checkpoints_justified
    local untested misclassified f s base dangling token rel
    # After the local declarations, not before them: `local skill_dir` resets a
    # value assigned above it, so an earlier assignment silently becomes unset
    # and `set -u` then aborts the run mid-way -- which prints no summary and
    # reads as a repository that passed.
    skill_dir="$(dirname "$skill_file")"
    skill_dir_rel="${skill_dir#"$REPO_DIR"}"
    skill_dir_rel="${skill_dir_rel#/}"
    skill_dir_rel="${skill_dir_rel:-.}"
    success "SKILL.md found: $rel"

    # Frontmatter delimiter
    if [[ "$(head -n 1 "$skill_file")" == "---" ]]; then
        # Verify closing --- delimiter exists (within first 30 lines)
        # One process, no pipe: under pipefail `sed ... | head -1` dies with
        # 141 when sed writes a second match after head has exited, which
        # BusyBox sed (alpine CI images) does for most SKILL.md files with a
        # horizontal rule in their first 30 lines.
        closing_line=$(awk 'NR > 1 && NR <= 30 && /^---$/ { print NR; exit }' "$skill_file")
        if [[ -z "$closing_line" ]]; then
            error "$rel frontmatter has opening --- but no closing --- delimiter"
        else
            success "$rel has frontmatter"
        fi

        # Extract frontmatter fields (between first two --- lines)
        frontmatter=$(sed -n '2,/^---$/{ /^---$/d; p; }' "$skill_file")

        # Check frontmatter fields match Agent Skills spec
        # Allowed: name, description, license, compatibility, metadata, allowed-tools
        extra_fields=$(echo "$frontmatter" | grep -E "^[a-z_-]+:" | grep -vE "^(name|description|license|compatibility|metadata|allowed-tools):" || true)
        if [[ -z "$extra_fields" ]]; then
            success "$rel frontmatter fields are valid per Agent Skills spec"
        else
            field_names=$(echo "$extra_fields" | sed 's/:.*//' | tr '\n' ', ' | sed 's/,$//')
            error "$rel frontmatter has non-spec fields: $field_names (allowed: name, description, license, compatibility, metadata, allowed-tools)"
        fi

        # allowed-tools: a skill that ships scripts should name the scripts, not
        # the interpreter. Bash(bash:*) pre-approves every bash command the skill
        # issues for the whole turn; a bare Bash covers every shell command there
        # is. ${CLAUDE_SKILL_DIR} is substituted in the frontmatter Bash rules as
        # well as in the body, so a rule can name the shipped scripts without
        # pinning an install path. See references/repository-quality-rules.md,
        # section "allowed-tools".
        # Warning, not error: the field is optional, the narrower form is a
        # judgement call for tools the agent runs itself, and a skill may have
        # reasons to keep an interpreter listed.
        if [[ -d "$(dirname "$skill_file")/scripts" ]]; then
            # The spec accepts a plain scalar, a folded or literal block and a
            # YAML list, in block or flow style, quoted or not, space- or
            # comma-separated. Rather than widen a pattern per shape -- each
            # review round found another legal spelling -- take the whole value
            # and split it into entries.
            #
            # Collect: key line plus every continuation. Only a new top-level key
            # ends the value, so a blank line inside a folded scalar keeps it
            # open. Comment lines and trailing comments are dropped; they are not
            # part of the value.
            #
            # Split: on whitespace, comma, bracket and quote, but only at
            # parenthesis depth 0 -- Bash(git:*,make:*,bash:*) is one entry with
            # commas inside it, and Bash(bash ${CLAUDE_SKILL_DIR}/scripts/*)
            # carries a space.
            at_tokens=$(echo "$frontmatter" | awk '
                /^allowed-tools:/ { found = 1; sub(/^allowed-tools:/, ""); }
                !found { next }
                found && NR > 1 && !/^[[:space:]]/ && !/^-[[:space:]]/ && !/^$/ && !/^allowed-tools:/ { exit }
                {
                    sub(/^[[:space:]]*#.*$/, "")
                    # A " #" outside quotes starts a YAML comment; the rest
                    # of the line is not part of the value, parentheses included.
                    sub(/[[:space:]]#.*$/, "")
                    depth = 0
                    for (i = 1; i <= length($0); i++) {
                        c = substr($0, i, 1)
                        if (c == "(") depth++
                        else if (c == ")") depth--
                        if (depth == 0 && (c == " " || c == "\t" || c == "," || \
                                           c == "[" || c == "]" || c == "\"" || c == "'"'"'"))
                            printf "\n"
                        else
                            printf "%s", c
                    }
                    printf "\n"
                }
            ' | sed -e 's/^-$//' -e '/^$/d')
            if [[ -n "$at_tokens" ]] && grep -qE '^(Bash$|Bash\(([^)]*[^.[:alnum:]_])?(bash|sh|python3?|uv|node|perl|ruby):\*)' <<<"$at_tokens"; then
                warning "$rel ships scripts/ but allowed-tools grants an interpreter (or bare Bash) - name the scripts instead, e.g. Bash(\${CLAUDE_SKILL_DIR}/scripts/*); see repository-quality-rules.md"
            fi
        fi

        # Check name field
        if grep -q "^name:" <<<"$frontmatter"; then
            skill_name=$(awk '/^name:/ { sub(/^name: */, ""); print; exit }' <<<"$frontmatter" | tr -d '"')
            # The plugin.json comparison further down uses one name. Single-skill
            # repos keep the behaviour they had; multi-skill repos skip that
            # comparison anyway, since plugin.json names the plugin, not a skill.
            if [[ -z "$NAME" ]]; then
                NAME="$skill_name"
            fi
            # The spec forbids more than the character class does: no leading
            # or trailing hyphen, and no consecutive hyphens. A name that only
            # passes the class still fails a spec-conformant loader.
            if [[ ! "$skill_name" =~ ^[a-z0-9-]{1,64}$ ]]; then
                error "$rel name invalid (lowercase, hyphens, max 64): $skill_name"
            elif [[ "$skill_name" == -* || "$skill_name" == *- ]]; then
                error "$rel name must not start or end with a hyphen: $skill_name"
            elif [[ "$skill_name" == *--* ]]; then
                error "$rel name must not contain consecutive hyphens: $skill_name"
            else
                success "$rel name valid: $skill_name"
            fi
        else
            error "$rel missing 'name' field"
        fi

        # Check description field and prefix
        if grep -q "^description:" <<<"$frontmatter"; then
            # Parse the *YAML value* of description so every valid scalar style
            # (plain, single/double-quoted, block) is accepted as long as the
            # parsed value starts with "Use when". Uses PyYAML when available,
            # otherwise a stdlib-only fallback covering the common scalar styles,
            # so the script keeps running with just python3 (no yq/PyYAML needed).
            # When PyYAML is present it is authoritative: invalid YAML is
            # reported (sentinel __PARSE_ERROR__), not silently re-parsed by the
            # fallback. The stdlib-only fallback runs solely when PyYAML is
            # absent, so the script still works with just python3.
            desc=$(FRONTMATTER="$frontmatter" python3 <<'PYEOF' 2>/dev/null || echo "__PARSE_ERROR__"
import os, re, sys

fm = os.environ["FRONTMATTER"]

try:
    import yaml
except Exception:
    yaml = None

if yaml is not None:
    # PyYAML available: trust it fully so semantics match CI exactly.
    try:
        data = yaml.safe_load(fm)
    except Exception:
        print("__PARSE_ERROR__")
        sys.exit(0)
    desc = data.get("description") if isinstance(data, dict) else None
    print(desc if desc is not None else "")
    sys.exit(0)

# Fallback without PyYAML: best-effort for the common scalar styles
# (plain, single/double-quoted, block). description: is a column-0 key.
desc = None
lines = fm.splitlines()
for i, line in enumerate(lines):
    m = re.match(r"description:[ \t]*(.*)$", line)
    if not m:
        continue
    val = m.group(1).strip()
    if val[:1] in ("|", ">"):
        # Block scalar: first non-blank line that is indented into the block.
        # A column-0 (non-indented) line is the next sibling key -> empty body.
        for nxt in lines[i + 1:]:
            if not nxt.strip():
                continue
            if not nxt[:1].isspace():
                break
            desc = nxt.strip()
            break
    else:
        dq = re.match(r'"((?:[^"\\]|\\.)*)"[ \t]*(?:#.*)?$', val)
        sq = re.match(r"'((?:[^']|'')*)'[ \t]*(?:#.*)?$", val)
        if dq:
            desc = dq.group(1)
        elif sq:
            desc = sq.group(1).replace("''", "'")
        else:
            # Plain scalar: strip a trailing ' #' comment (YAML needs the space).
            desc = re.sub(r"[ \t]+#.*$", "", val)
    break

print(desc if desc is not None else "")
PYEOF
)
            if [[ "$desc" == "__PARSE_ERROR__" ]]; then
                error "$rel frontmatter is not valid YAML (could not parse 'description')"
            elif [[ "$desc" == Use\ when* ]]; then
                success "$rel description starts with 'Use when'"
            else
                error "$rel description must start with 'Use when': ${desc:0:60}..."
            fi

            # The description is a ROUTER, not documentation. It is the only
            # thing loaded at startup for every skill, so it decides whether
            # this skill is ever consulted -- a gap here is the one failure
            # that cannot be recovered later. The spec sets a hard 1024.
            #
            # The soft 500 is a nudge, not a defect: the official guidance is
            # "a few sentences to a short paragraph" and explicitly says to
            # err on the side of being pushy about listing contexts. Long is
            # not automatically wrong; long AND full of workflow steps is.
            if [[ "$desc" != "__PARSE_ERROR__" ]]; then
                desc_chars=${#desc}
                if (( desc_chars > 1024 )); then
                    error "$rel description is $desc_chars chars (spec hard limit 1024) - cut process detail, keep capability and trigger"
                elif (( desc_chars > 500 )); then
                    warning "$rel description is $desc_chars chars - past 500 it is usually workflow narration; the description should say WHAT and WHEN, not HOW"
                else
                    success "$rel description is $desc_chars chars"
                fi
            fi
        else
            error "$rel missing 'description' field"
        fi

        # compatibility: spec caps it at 500 characters, and most skills should
        # not carry the field at all.
        if grep -q "^compatibility:" <<<"$frontmatter"; then
            # Octal escapes for the two quote characters: a literal quote here
            # would terminate the string it lives in (the same trap the awk
            # programs in this file avoid the same way).
            compat=$(awk '/^compatibility:/ { sub(/^compatibility: */, ""); print; exit }' <<<"$frontmatter" \
                     | tr -d '\42\47')
            if (( ${#compat} > 500 )); then
                error "$rel compatibility is ${#compat} chars (spec max 500)"
            fi
        fi
    else
        error "$rel missing frontmatter (must start with ---)"
    fi

    # Body size. The spec recommends "Keep your main SKILL.md under 500 lines"
    # and "< 5000 tokens recommended" for the instructions loaded on activation.
    # This used to count 500 WORDS over the WHOLE file -- a much tighter and
    # differently shaped budget, and one that charged the frontmatter to the
    # body. That inversion is the expensive part: the description is the
    # routing surface, so making it compete with the instructions for one
    # allowance buys a shorter description at the price of an undocumented
    # capability. Lines, body only.
    #
    # 300 is the WARN, not the target: past it, ask which lines are control
    # flow and which are reference material that belongs in references/.
    body_lines=$(awk 'BEGIN{d=0} /^---$/{d++; next} d>=2{print}' "$skill_file" | wc -l)
    if (( body_lines > 500 )); then
        error "$rel body is $body_lines lines (spec recommends under 500) - move reference material into references/"
    elif (( body_lines > 300 )); then
        warning "$rel body is $body_lines lines - past 300, split reference material out and keep SKILL.md the control plane"
    else
        success "$rel body is $body_lines lines"
    fi
    # Check for relative script paths that should use ${CLAUDE_SKILL_DIR}
    # Matches: uv run scripts/, python3 scripts/, python scripts/, bash scripts/, ./scripts/, sh scripts/
    # But ignores lines already using ${CLAUDE_SKILL_DIR}
    relative_paths=$(grep -nE '(uv run|python3?|bash|sh|\./)([ ]+)scripts/' "$skill_file" | grep -v 'CLAUDE_SKILL_DIR' || true)
    if [[ -n "$relative_paths" ]]; then
        count=$(echo "$relative_paths" | wc -l)
        warning "$rel has $count script reference(s) using relative paths instead of \${CLAUDE_SKILL_DIR}/scripts/"
    fi

    # --- Python floor: 3.11 through uv ---------------------------------------
    # See py_floor_scan above. SKILL.md and references/ are this skill's docs,
    # checked also without a scripts/ of its own (they may start root scripts);
    # commands/*.md and hooks/hooks.json are checked once at repository level.
    if [[ -n "$skill_dir" ]]; then
        local -a py_docs=("$skill_dir/SKILL.md")
        for f in "$skill_dir"/references/*.md; do [[ -f "$f" ]] && py_docs+=("$f"); done
        py_floor_report "$(py_floor_scan "$REPO_DIR" "$skill_dir" "${py_docs[@]}")"
    fi

    # --- Flat discovery ------------------------------------------------------
    # Agent Skills spec: "Keep file references one level deep from SKILL.md.
    # Avoid deeply nested reference chains." The rule exists because each hop is
    # a decision the agent may not make. SKILL.md is read in full on activation;
    # a reference is read only if SKILL.md said what it holds and when to open
    # it. A file reachable only through a second hop sits behind an unmarked
    # door. These are warnings, not errors: a chain is a smell, not a breach.
    if [[ -n "$skill_dir" && -d "$skill_dir" ]]; then
        skill_body=$(awk 'BEGIN{d=0} /^---$/{d++; next} d>=2{print}' "$skill_file")

        # Scripts are executed, never loaded into context, so naming one costs a
        # line and is the only chance the agent has of knowing it exists.
        if [[ -d "$skill_dir/scripts" ]]; then
            unnamed=""
            for f in "$skill_dir"/scripts/*; do
                [[ -f "$f" ]] || continue
                base="$(basename "$f")"
                case "$base" in *.md|*.txt|README*) continue ;; esac
                # Non-executable files are sourced libraries, not capabilities
                # the agent invokes; their caller is what belongs in SKILL.md.
                [[ -x "$f" ]] || continue
                grep -qF "$base" <<<"$skill_body" || unnamed="$unnamed $base"
            done
            if [[ -n "$unnamed" ]]; then
                warning "${skill_dir_rel}: script(s) not named in SKILL.md:${unnamed} - a script reachable only through a reference is found only if that reference is opened"
            fi
        fi

        if [[ -d "$skill_dir/references" ]]; then
            for f in "$skill_dir"/references/*.md; do
                [[ -f "$f" ]] || continue
                base="$(basename "$f")"

                if ! grep -qF "$base" <<<"$skill_body"; then
                    linked_from=""
                    for other in "$skill_dir"/references/*.md; do
                        [[ -f "$other" && "$other" != "$f" ]] || continue
                        if grep -qF "$base" "$other"; then
                            linked_from="$(basename "$other")"
                            break
                        fi
                    done
                    if [[ -n "$linked_from" ]]; then
                        warning "${skill_dir_rel}: references/${base} is reachable only via references/${linked_from} - the spec asks for one level; link it from SKILL.md too"
                    else
                        warning "${skill_dir_rel}: references/${base} is not named in SKILL.md - nothing tells the agent it exists or when to read it"
                    fi
                fi

                # Agents preview long files rather than reading them whole, so a
                # contents list is what makes the rest of a long reference
                # visible at all.
                ref_lines=$(grep -c "" "$f")
                if (( ref_lines > 100 )) && ! grep -qiE '^#{1,3} +(contents|table of contents|overview|in this (file|document))' "$f"; then
                    warning "${skill_dir_rel}: references/${base} is $ref_lines lines with no Contents section - agents preview long files; add one so the rest is discoverable"
                fi
            done
        fi
    fi

    # --- Dangling references -------------------------------------------------
    # The mirror image of flat discovery: a path SKILL.md names must exist under
    # the skill directory. A reference that resolves to nothing is a door the
    # agent opens onto a wall -- it costs a tool call and returns an error where
    # the skill promised content. retro-skill#19 hit this in production: the
    # skill shipped with scripts/ and references/ outside the declared skill
    # directory, so every path in SKILL.md was dead on a faithful install.
    # Skill-relative directories per the Agent Skills spec (scripts/,
    # references/, assets/) plus evals/; shared ../references/ paths are
    # checked too, so validating the unpacked skill catches a source-only
    # dependency lost during installation. `${CLAUDE_SKILL_DIR}/` resolves to
    # the skill directory and is accepted as a prefix. Globs, placeholders and
    # other variables are not paths and are skipped. An error since the fleet
    # was measured clean (skill-repo-skill#267): 40 GitHub and 37 GitLab skill
    # repositories, every finding fixed at its source first.
    #
    # Both spellings count: a backticked span and a Markdown link target. A
    # SKILL.md that names its references as links only -- the common shape --
    # would otherwise pass this check without a single path being looked at.
    if [[ -n "$skill_dir" && -d "$skill_dir" ]]; then
        dangling=""
        while IFS= read -r token; do
            token="${token#\`}"
            token="${token%\`}"
            token="${token#](}"
            token="${token%)}"
            # `[x](<references/y.md>)` is a valid link. Only a wholly wrapped
            # target is unwrapped, so the `references/<topic>.md` placeholder
            # keeps its angle brackets and stays filtered out below.
            if [[ "$token" == "<"*">" ]]; then
                token="${token#<}"
                token="${token%>}"
            fi
            token="${token%[.,;:)]}"
            rel="${token#\$\{CLAUDE_SKILL_DIR\}/}"
            # A link may point into a file: references/x.md#section is x.md.
            rel="${rel%%#*}"
            resource_rel="$rel"
            while [[ "$resource_rel" == ../* ]]; do
                resource_rel="${resource_rel#../}"
            done
            case "$resource_rel" in
                scripts/*|references/*|assets/*|evals/*) ;;
                *) continue ;;
            esac
            # A bare directory name is prose about a kind of place ("keep
            # fixtures under `assets/`", a project's own `assets/`), not a file
            # the agent is told to open; dxp-frontend-license was flagged for a
            # project directory this way.
            case "$rel" in scripts/|references/|assets/|evals/) continue ;; esac
            case "$rel" in *'*'*|*'<'*|*'>'*|*'{'*|*'}'*|*'$'*|*' '*|*'?'*) continue ;; esac
            [[ -e "$skill_dir/$rel" ]] && continue
            case " $dangling " in *" $rel "*) continue ;; esac
            dangling="$dangling $rel"
        done < <(
            grep -oE "\`[^\`]+\`" <<<"$skill_body" || true
            grep -oE '\]\([^) ]+\)' <<<"$skill_body" || true
        )
        if [[ -n "$dangling" ]]; then
            error "${skill_dir_rel}: SKILL.md names path(s) that do not exist under the skill directory:${dangling} - fix the path or ship the file"
        fi
    fi

    # checkpoints.yaml presence (warning only — many skills legitimately lack
    # one; a documented justification marker suppresses the warning per
    # add-checkpoints' suitability criteria, e.g. purely conceptual skills)
    checkpoints_justified=0
    for f in "$skill_file" "$REPO_DIR/README.md"; do
        if [[ -f "$f" ]] && grep -qiE "^[[:space:]]*([*-][[:space:]]+)?checkpoints:[[:space:]]*none[[:space:]]*\(justified" "$f"; then
            checkpoints_justified=1
            break
        fi
    done
    if [[ -f "$skill_dir/checkpoints.yaml" ]]; then
        success "checkpoints.yaml exists"
    elif [[ $checkpoints_justified -eq 1 ]]; then
        success "checkpoints.yaml absence is justified"
    else
        warning "checkpoints.yaml not found in ${skill_dir_rel} — add checkpoints (see add-checkpoints skill) or document opt-out with 'Checkpoints: none (justified — <reason>)' in SKILL.md or README.md"
    fi

    # --- Shipped scripts without a test ---
    # A skill's scripts are its executable surface, and until this check existed
    # nothing noticed when they had no test: across the fleet, 27 of 33 repos
    # that ship scripts had no test file at all. Referenced-by-name is a coarse
    # signal on purpose — it costs nothing and catches the "no test whatsoever"
    # case, which is the one that actually occurs.
    #
    # Tests live in the root tests/ directory or next to the scripts, under
    # skills/*/scripts/tests/ (github-release-skill) -- the two places the
    # tests.yml reusable runs by default. Looking only at tests/ warned about
    # every script of a repository that uses the second layout.
    if [[ -d "$skill_dir/scripts" ]]; then
        untested=$(
            shopt -s nullglob
            test_dirs=()
            [[ -d "$REPO_DIR/tests" ]] && test_dirs+=("$REPO_DIR/tests")
            for d in "$REPO_DIR"/skills/*/scripts/tests; do
                [[ -d "$d" ]] && test_dirs+=("$d")
            done
            for s in "$skill_dir"/scripts/*; do
                [[ -f "$s" ]] || continue
                base="$(basename "$s")"
                if [[ ${#test_dirs[@]} -gt 0 ]] && grep -rqF -- "$base" "${test_dirs[@]}" 2>/dev/null; then
                    continue
                fi
                printf '%s ' "$base"
            done
        )
        untested="${untested% }"
        if [[ -z "$untested" ]]; then
            success "every script under ${skill_dir_rel}/scripts is referenced by a test"
        else
            warning "no test references these script(s): ${untested} — add a test under tests/ or skills/*/scripts/tests/ (both run by the tests.yml reusable) or the script ships unexercised"
        fi
    fi

    # --- LLM checkpoints that are mechanically verifiable ---
    # add-checkpoints reserves llm_reviews for "subjective requirements that
    # can't be mechanically verified". A prompt that opens a line with a
    # runnable command is describing a mechanical check in prose — GW-21 in
    # git-workflow shipped a whole shell pipeline inside an llm_review, so the
    # rule was never executable and never regressed visibly. Prose that merely
    # mentions a command inline ("Use `git log …` to analyze") does not match:
    # the command must start the line.
    #
    # An entry that legitimately keeps both halves — a mechanical checkpoint for
    # the decidable part, an LLM prompt for the judgement — declares it with a
    # `# mechanical-counterpart: <ID>` comment anywhere in its block, and is
    # then exempt.
    if [[ -f "$skill_dir/checkpoints.yaml" ]]; then
        misclassified=$(awk '
            /^llm_reviews:/ { in_llm = 1; next }
            /^[a-z_]+:/     { in_llm = 0 }
            !in_llm         { next }
            # A marker above the entry (2-space comment) belongs to the entry
            # that follows; one inside the block belongs to the current entry.
            /^  #.*mechanical-counterpart:/     { pending = 1; next }
            /^ {3,}#.*mechanical-counterpart:/  { if (id != "") exempt[id] = 1; next }
            /^  - id:/ { id = $3; if (pending) { exempt[id] = 1; pending = 0 } ; next }
            /^[[:space:]]+(git|gh|grep|sed|awk|test|jq|yq|find|ls|python3?|composer|npm|curl)[[:space:]]/ {
                if (id != "") hit[id] = 1
            }
            END { n = 0; for (i in hit) if (!(i in exempt)) ids[n++] = i
                  for (a = 0; a < n; a++) for (b = a + 1; b < n; b++)
                      if (ids[b] < ids[a]) { t = ids[a]; ids[a] = ids[b]; ids[b] = t }
                  for (a = 0; a < n; a++) printf "%s ", ids[a] }
        ' "$skill_dir/checkpoints.yaml")
        misclassified="${misclassified% }"
        if [[ -n "$misclassified" ]]; then
            warning "${skill_dir_rel}/checkpoints.yaml: llm_reviews checkpoint(s) contain a runnable command: ${misclassified} — if the command decides the outcome, move it to mechanical (type: command); keep the LLM entry only for the judgement the command cannot make"
        fi
    fi
}

if [[ ${#SKILL_FILES[@]} -gt 0 ]]; then
    for skill_file in "${SKILL_FILES[@]}"; do
        validate_skill_md "$skill_file"
    done
else
    error "SKILL.md not found (checked root and skills/*/)"
fi

# A plugin's slash commands and hooks start the scripts too (retro-skill#201
# crashed from commands/retro.md; a hook runs on every matching tool call).
# Repo-wide, so a multi-skill repo reports each once.
py_repo_docs=()
for f in "$REPO_DIR"/commands/*.md "$REPO_DIR"/hooks/hooks.json; do
    [[ -f "$f" ]] && py_repo_docs+=("$f")
done
py_floor_report "$(py_floor_scan "$REPO_DIR" "" ${py_repo_docs[@]+"${py_repo_docs[@]}"})"

# --- Shebang without the committed executable bit ---
# Repo-wide, so it runs once rather than once per skill.
#
# ruff's EXE001 covers the Python case, but it does not fire on every developer
# machine: the same pinned ruff, same command, same mode-0644 file passes
# locally and fails on the runner (issue #235, mechanism unestablished). A local
# "clean" is therefore not evidence, and the first signal is a red CI job on
# someone else's push.
#
# This reads the INDEX rather than the working tree, so it answers the same
# everywhere regardless of what the filesystem reports. Severity follows what CI
# already enforces: an error for *.py, because ruff fails the build on exactly
# these; a warning for *.sh, where nothing fails today and a shebang on a file
# only ever invoked as `bash file` is merely decorative.
if git -C "$REPO_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    shebang_no_exec() { # shebang_no_exec <pathspec...>
        git -C "$REPO_DIR" ls-files -s -- "$@" 2>/dev/null \
            | awk '$1=="100644"{ sub(/^[0-9]+ [0-9a-f]+ [0-9]+\t/, ""); print }' \
            | while IFS= read -r f; do
                [[ -n "$f" ]] || continue
                case "$(head -c 2 "$REPO_DIR/$f" 2>/dev/null)" in
                    '#!') printf '%s ' "$f" ;;
                esac
            done
    }

    PY_NOT_EXEC="$(shebang_no_exec '*.py')"; PY_NOT_EXEC="${PY_NOT_EXEC% }"
    SH_NOT_EXEC="$(shebang_no_exec '*.sh')"; SH_NOT_EXEC="${SH_NOT_EXEC% }"

    if [[ -n "$PY_NOT_EXEC" ]]; then
        error "committed 100644 but carries a shebang: ${PY_NOT_EXEC} — ruff EXE001 fails the build on this, and a local ruff run does not reproduce it (issue #235). Fix: chmod +x <file> && git update-index --chmod=+x <file>, or drop the shebang if the file is only ever imported — a module is not a script, and making it executable settles the mismatch from the wrong side"
    elif [[ -z "$SH_NOT_EXEC" ]]; then
        success "every committed script with a shebang is mode 100755"
    fi
    if [[ -n "$SH_NOT_EXEC" ]]; then
        warning "committed 100644 but carries a shebang: ${SH_NOT_EXEC} — either make it executable (chmod +x && git update-index --chmod=+x) or drop the shebang if it is only ever run as \`bash <file>\`"
    fi
fi

# --- Python bytecode is build output, not source ---
# Running a skill's scripts or evals leaves __pycache__/ beside them, and a
# broad `git add` takes it along: coding-ai/ecom-phpstorm-index-skill shipped
# evals/__pycache__/answerable_search.cpython-315.pyc on main until !26 removed
# it. Every install then carries a cache for one interpreter version. Reads the
# index, like the shebang check, so an untracked cache on disk is no finding.
if git -C "$REPO_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    bytecode_rc=0
    # core.quotePath=false prints a non-ASCII path as itself, so the path in
    # the message can be copied into the `git rm` it suggests.
    BYTECODE="$(git -c core.quotePath=false -C "$REPO_DIR" ls-files -- '*.pyc' '*.pyo' ':(glob)**/__pycache__/**')" || bytecode_rc=$?
    if [[ $bytecode_rc -ne 0 ]]; then
        warning "could not list the committed files to look for Python bytecode (git ls-files exit $bytecode_rc)"
    elif [[ -n "$BYTECODE" ]]; then
        bytecode_count="$(grep -c '' <<<"$BYTECODE")"
        bytecode_list="${BYTECODE//$'\n'/, }"
        warning "Python bytecode is committed (${bytecode_count} file(s)): ${bytecode_list} — it is build output for one interpreter version. Fix: git rm -r --cached <path>, and add __pycache__/ and *.py[co] to .gitignore"
    else
        success "no Python bytecode is committed"
    fi
fi

# --- Organisation reusable workflows are called at @main ---
# First-party reusables (lufox-digital/<repo>/.github/workflows/<name>.yml) are
# referenced at @main, never at a commit hash: they are maintained together with
# their callers, and a hash freezes a caller on an old copy while Renovate opens
# digest PRs for it. A hash pin of netresearch/.github's script-check.yml slipped
# into a skill repository next to eighteen @main callers, and only a
# Renovate PR exposed it. Third-party
# actions stay SHA-pinned; this check reads lufox-digital/* reusables only.
if [[ -d "$REPO_DIR/.github/workflows" ]]; then
    PINNED_INTERNAL="$(grep -n -H -E '^[[:space:]]*(-[[:space:]]+)?uses[[:space:]]*:[[:space:]]*["'\'']?lufox-digital/[^/@[:space:]]+/\.github/workflows/[^@[:space:]]+@[0-9a-f]{40}' \
        "$REPO_DIR"/.github/workflows/*.yml "$REPO_DIR"/.github/workflows/*.yaml 2>/dev/null \
        | sed "s|^$REPO_DIR/||" || true)"
    if [[ -n "$PINNED_INTERNAL" ]]; then
        while IFS= read -r hit; do
            error "organisation reusable workflow pinned to a commit hash: ${hit%%:*}:$(cut -d: -f2 <<<"$hit") — call lufox-digital/* reusables at @main"
        done <<<"$PINNED_INTERNAL"
    else
        success "lufox-digital reusable workflows are called at @main"
    fi
fi

# --- Required files ---
# LICENSE_MODEL=split (default) demands the split licence files of the public
# repositories. LICENSE_MODEL=declared is for internal repositories, which keep
# whatever licence their author chose (proprietary, AGPL, plain MIT): they need
# a licence file, not this one. The GitLab CI component sets it for projects
# whose visibility is not public.
LICENSE_MODEL="${LICENSE_MODEL:-split}"
case "$LICENSE_MODEL" in
    split)    REQUIRED_FILES=(README.md LICENSE-MIT LICENSE-CC-BY-SA-4.0 .gitignore) ;;
    declared) REQUIRED_FILES=(README.md .gitignore) ;;
    *)        error "LICENSE_MODEL must be 'split' or 'declared', got: $LICENSE_MODEL"
              LICENSE_MODEL="split"
              REQUIRED_FILES=(README.md LICENSE-MIT LICENSE-CC-BY-SA-4.0 .gitignore) ;;
esac
for file in "${REQUIRED_FILES[@]}"; do
    if [[ -f "$REPO_DIR/$file" ]]; then
        success "$file exists"
    else
        error "$file not found"
    fi
done

if [[ "$LICENSE_MODEL" == declared ]]; then
    license_files=""
    for f in "$REPO_DIR"/LICENSE* "$REPO_DIR"/LICENCE* "$REPO_DIR"/COPYING*; do
        [[ -f "$f" ]] && license_files+="${f##*/} "
    done
    if [[ -n "$license_files" ]]; then
        success "licence file(s) present (LICENSE_MODEL=declared): ${license_files% }"
    else
        # A warning, not an error: an internal repository keeps whatever its
        # author set, and some set no licence at all ("internal repo, no
        # license"). The validator names the gap; it does not decide it.
        warning "no licence file found (LICENSE_MODEL=declared looks for LICENSE, LICENSE-*, LICENCE* or COPYING*)"
    fi
# Warn about old single LICENSE file
elif [[ -f "$REPO_DIR/LICENSE" ]] && [[ -f "$REPO_DIR/LICENSE-MIT" ]]; then
    warning "Old LICENSE file still exists alongside LICENSE-MIT — remove it"
elif [[ -f "$REPO_DIR/LICENSE" ]] && [[ ! -f "$REPO_DIR/LICENSE-MIT" ]]; then
    warning "Single LICENSE file found — migrate to LICENSE-MIT + LICENSE-CC-BY-SA-4.0"
fi

# Release path. A GitHub repository releases through .github/workflows/release.yml.
# A GitLab repository has no such file and must not have one: the claude-code-skill
# CI component included from .gitlab-ci.yml creates the Release from the tag
# pipeline (references/release-discipline.md, "GitLab (git.netresearch.de) skill
# repos release on tag too").
# Demanding release.yml there is an error nobody can act on.
if [[ -f "$REPO_DIR/.gitlab-ci.yml" ]]; then
    # A `component:` entry naming it, outside a comment. A bare text match
    # would accept `# claude-code-skill component removed`.
    if grep -qE '^[^#]*component:[^#]*claude-code-skill' "$REPO_DIR/.gitlab-ci.yml"; then
        success "release path: the claude-code-skill CI component creates the Release from the tag pipeline"
    else
        error ".gitlab-ci.yml does not include the claude-code-skill CI component — nothing creates a Release when a tag is pushed"
    fi
elif [[ -f "$REPO_DIR/.github/workflows/release.yml" ]]; then
    success "release.yml exists"
else
    error ".github/workflows/release.yml not found"
fi

# No composer.lock
if [[ -f "$REPO_DIR/composer.lock" ]]; then
    error "composer.lock must not exist in skill repos"
else
    success "No composer.lock"
fi

# --- composer.json checks ---
if [[ -f "$REPO_DIR/composer.json" ]]; then
    success "composer.json exists"

    # Type
    if grep -q '"type".*"ai-agent-skill"' "$REPO_DIR/composer.json"; then
        success "composer.json type is ai-agent-skill"
    else
        error "composer.json type must be 'ai-agent-skill'"
    fi

    # License SPDX expression
    COMP_LICENSE=$(python3 - "$REPO_DIR" <<'PYEOF' 2>/dev/null || echo ""
import json, sys
with open(f'{sys.argv[1]}/composer.json', 'r') as f:
    lic = json.load(f).get('license', '')
# A string, or composer's list form; null, [] and other shapes print nothing.
if isinstance(lic, list) and lic and all(isinstance(x, str) and x for x in lic):
    lic = ' OR '.join(lic)
print(lic if isinstance(lic, str) else '')
PYEOF
)
    if [[ "$COMP_LICENSE" == "(MIT AND CC-BY-SA-4.0)" ]]; then
        success "composer.json license is correct SPDX expression"
    elif [[ "$LICENSE_MODEL" == declared && -n "$COMP_LICENSE" ]]; then
        success "composer.json license declared: $COMP_LICENSE (LICENSE_MODEL=declared)"
    else
        warning "composer.json license should be '(MIT AND CC-BY-SA-4.0)', got: $COMP_LICENSE"
    fi

    # Name must match GitHub repo name (netresearch/{repo-name})
    COMP_NAME=$(python3 - "$REPO_DIR" <<'PYEOF' 2>/dev/null || echo ""
import json, sys
with open(f'{sys.argv[1]}/composer.json', 'r') as f:
    print(json.load(f).get('name', ''))
PYEOF
)
    REPO_NAME=""
    if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
        REPO_NAME="${GITHUB_REPOSITORY#*/}"
    elif git -C "$REPO_DIR" remote get-url origin &>/dev/null; then
        REMOTE_URL=$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null)
        REPO_NAME=$(basename "$REMOTE_URL" .git)
    fi
    if [[ -n "$REPO_NAME" ]]; then
        EXPECTED_NAME="netresearch/$REPO_NAME"
        if [[ "$COMP_NAME" == "$EXPECTED_NAME" ]]; then
            success "composer.json name matches repo: $COMP_NAME"
        else
            error "composer.json name must match repo name: expected '$EXPECTED_NAME', got '$COMP_NAME'"
        fi
    elif [[ "$COMP_NAME" =~ ^netresearch/.*-skill$ ]]; then
        success "composer.json name: $COMP_NAME (repo name check skipped - no git remote)"
    else
        error "composer.json name must match netresearch/{repo-name}: $COMP_NAME"
    fi

    # Plugin dependency
    if grep -q "composer-agent-skill-plugin" "$REPO_DIR/composer.json"; then
        success "composer.json requires skill plugin"
    else
        warning "composer.json should require netresearch/composer-agent-skill-plugin"
    fi

    # ai-agent-skill extra path(s) exist (supports both string and array values)
    SKILL_PATH_ERRORS=$(python3 - "$REPO_DIR" <<'PYEOF' 2>/dev/null || echo "ERROR"
import json, os, sys
repo_dir = sys.argv[1]
data = json.load(open(os.path.join(repo_dir, 'composer.json')))
val = data.get('extra', {}).get('ai-agent-skill', '')
paths = val if isinstance(val, list) else [val] if val else []
if not paths:
    print('MISSING')
else:
    for p in paths:
        if not os.path.isfile(os.path.join(repo_dir, p)):
            print('NOTFOUND:' + p)
        else:
            print('OK:' + p)
PYEOF
)
    if [[ "$SKILL_PATH_ERRORS" == "MISSING" ]]; then
        error "composer.json missing extra.ai-agent-skill"
    elif [[ "$SKILL_PATH_ERRORS" == "ERROR" ]]; then
        error "composer.json extra.ai-agent-skill could not be parsed"
    else
        while IFS= read -r line; do
            case "$line" in
                OK:*) success "composer.json skill path exists: ${line#OK:}" ;;
                NOTFOUND:*) error "composer.json skill path missing: ${line#NOTFOUND:}" ;;
            esac
        done <<< "$SKILL_PATH_ERRORS"
    fi
else
    error "composer.json not found"
fi

# --- package.json: the placeholder version is never published ---
# A skill repo's package.json carries the placeholder version 0.0.0-source and
# must set "private": true, so an accidental `npm publish` is refused instead of
# shipping the placeholder (references/installation-methods.md). Measured
# 2026-11-09: 17 of the netresearch/*-skill repositories on GitHub lacked the
# key; it was a warning until each of them carried it, and is an error since.
# An unparseable package.json stays a warning: npm itself refuses to publish it.
if [[ -f "$REPO_DIR/package.json" ]]; then
    PKG_PRIVATE=$(python3 - "$REPO_DIR/package.json" <<'PYEOF' 2>/dev/null || echo "UNREADABLE"
import json, sys
try:
    with open(sys.argv[1], encoding='utf-8') as f:
        data = json.load(f)
except ValueError:
    print('INVALID')
    sys.exit(0)
if not isinstance(data, dict) or data.get('version') != '0.0.0-source':
    print('NOT-PLACEHOLDER')
elif data.get('private') is True:
    print('PRIVATE')
else:
    print('PUBLIC')
PYEOF
)
    case "$PKG_PRIVATE" in
        PRIVATE) success "package.json version 0.0.0-source is marked \"private\": true" ;;
        PUBLIC) error "package.json has the placeholder version 0.0.0-source but no \"private\": true — an accidental npm publish would ship the placeholder; add \"private\": true (see skills/skill-repo/references/installation-methods.md)" ;;
        NOT-PLACEHOLDER) ;;
        INVALID) warning "package.json could not be parsed as JSON" ;;
        *) error "package.json: the private-flag check could not run (python3 failed reading the file)" ;;
    esac
fi

# --- plugin.json checks ---
PLUGIN_FILE="$REPO_DIR/.claude-plugin/plugin.json"
if [[ -f "$PLUGIN_FILE" ]]; then
    success "plugin.json exists"

    # Name matches SKILL.md name (only for single-skill repos)
    PLUGIN_NAME=$(python3 - "$PLUGIN_FILE" <<'PYEOF' 2>/dev/null || echo ""
import json, sys
with open(sys.argv[1], 'r') as f:
    print(json.load(f).get('name', ''))
PYEOF
)
    SKILL_COUNT=$(python3 - "$PLUGIN_FILE" <<'PYEOF' 2>/dev/null || echo "1"
import json, sys
with open(sys.argv[1], 'r') as f:
    print(len(json.load(f).get('skills', [])))
PYEOF
)
    if [[ "$SKILL_COUNT" -le 1 ]]; then
        if [[ -n "$NAME" ]] && [[ "$PLUGIN_NAME" == "$NAME" ]]; then
            success "plugin.json name matches SKILL.md: $PLUGIN_NAME"
        elif [[ -n "$NAME" ]]; then
            error "plugin.json name '$PLUGIN_NAME' does not match SKILL.md name '$NAME'"
        fi
    else
        success "plugin.json is multi-skill ($SKILL_COUNT skills), name check skipped"
    fi

    # Skills is array
    SKILLS_TYPE=$(python3 - "$PLUGIN_FILE" <<'PYEOF' 2>/dev/null || echo "unknown"
import json, sys
with open(sys.argv[1], 'r') as f:
    s = json.load(f).get('skills')
print('array' if isinstance(s, list) else type(s).__name__)
PYEOF
)
    if [[ "$SKILLS_TYPE" == "array" ]]; then
        success "plugin.json skills is array"

        # Check each skill path exists as directory
        MISSING_PATHS=$(python3 - "$PLUGIN_FILE" "$REPO_DIR" <<'PYEOF' 2>/dev/null || true
import json, os, sys
with open(sys.argv[1], 'r') as f:
    data = json.load(f)
for path in data.get('skills', []):
    full = os.path.join(sys.argv[2], path)
    if not os.path.isdir(full):
        print(path)
PYEOF
)
        if [[ -z "$MISSING_PATHS" ]]; then
            success "All plugin.json skill paths exist"
        else
            while IFS= read -r p; do
                error "plugin.json skill path missing: $p"
            done <<< "$MISSING_PATHS"
        fi
    else
        error "plugin.json skills must be an array (got: $SKILLS_TYPE)"
    fi

    # Author URL
    AUTHOR_URL=$(python3 - "$PLUGIN_FILE" <<'PYEOF' 2>/dev/null || echo ""
import json, sys
with open(sys.argv[1], 'r') as f:
    print(json.load(f).get('author', {}).get('url', ''))
PYEOF
)
    if [[ -z "$AUTHOR_URL" ]]; then
        error "plugin.json author.url is missing or empty; it must be https://www.lufox.de or https://www.netresearch.de"
    else
        AUTHOR_URL_CLEAN="${AUTHOR_URL%/}"
        # Netresearch DTT GmbH was renamed Lufox Digital GmbH. Both URLs pass
        # until every skill repository carries the new one; then the former
        # one is dropped.
        case "$AUTHOR_URL_CLEAN" in
            https://www.lufox.de|https://www.netresearch.de)
                success "plugin.json author.url is correct" ;;
            *)
                error "plugin.json author.url must be https://www.lufox.de or https://www.netresearch.de (got: $AUTHOR_URL)" ;;
        esac
    fi

    # support is a Composer field, not a Claude Code manifest field. The
    # claude.ai marketplace import strips it and warns once per plugin, and a
    # reviewer re-added it once after it was removed (see
    # references/agent-plugins-compat.md). It belongs in composer.json only.
    HAS_SUPPORT=$(python3 - "$PLUGIN_FILE" <<'PYEOF' 2>/dev/null || echo "unreadable"
import json, sys
with open(sys.argv[1], 'r') as f:
    data = json.load(f)
print("yes" if isinstance(data, dict) and "support" in data else "no")
PYEOF
)
    case "$HAS_SUPPORT" in
        no)  success "plugin.json has no support field" ;;
        yes) error "plugin.json has a 'support' field, which is no Claude Code manifest field; keep it in composer.json only (the claude.ai marketplace import strips it with a warning)" ;;
        *)   error "plugin.json could not be read for the support check" ;;
    esac
else
    error ".claude-plugin/plugin.json not found"
fi

# --- No top-level bin/ ---
# Claude Code puts a plugin's bin/ on PATH, and the claude.ai organization
# marketplace import skips a plugin that has one ("Plugin contains a top-level
# bin/ directory"); the plugin then stays at its last synced version. The
# checklist named the rule without a check, and php-ast-edit-skill shipped a
# bin/ until 2026-12-05 (see references/validation-checklist.md).
if [[ -e "$REPO_DIR/bin" ]]; then
    error "top-level bin/ found; the claude.ai marketplace import skips a plugin with one - move the executables to scripts/ (or another directory) and call them by full path"
else
    success "no top-level bin/ directory"
fi

# --- Portable manifest checks (Agent Plugins 1.0.0) ---
# Root ./plugin.json is the portable manifest every Agent Plugins client reads.
# It is the source of truth for shared metadata; .claude-plugin/plugin.json is
# generated from it by sync-plugin-manifest.sh. Its absence is an error: the
# fleet finished adopting it on 2026-08-07, so a repo without one is a new gap,
# not a repo still waiting its turn.
PORTABLE_FILE="$REPO_DIR/plugin.json"
if [[ -f "$PORTABLE_FILE" ]]; then
    PORTABLE_REPORT=$(python3 - "$PORTABLE_FILE" "$PLUGIN_FILE" "$REPO_DIR" <<'PYEOF' 2>&1 || true
import json
import os
import re
import sys

portable_path, claude_path, repo_dir = sys.argv[1], sys.argv[2], sys.argv[3]

SCHEMA_URL = "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json"
# Closed schema: agent-plugins.org/schemas/1.0.0/plugin.schema.json
ALLOWED = ["$schema", "name", "version", "description", "author",
           "homepage", "repository", "license", "keywords", "extensions"]
SHARED = ["name", "version", "description", "author",
          "homepage", "repository", "license", "keywords"]
NAME_RE = re.compile(r"^(?!.*(?:--|\.\.))[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$")

out = []


def err(msg):
    out.append("ERROR:" + msg)


def ok(msg):
    out.append("OK:" + msg)


try:
    with open(portable_path, encoding="utf-8") as fh:
        data = json.load(fh)
except ValueError as exc:
    err(f"plugin.json is not valid JSON: {exc}")
    data = None
except OSError as exc:
    err(f"plugin.json could not be read: {exc}")
    data = None

if isinstance(data, dict):
    ok("plugin.json (portable Agent Plugins manifest) exists")

    if data.get("$schema") != SCHEMA_URL:
        err(f'plugin.json $schema must be "{SCHEMA_URL}" (got: {data.get("$schema")!r})')
    else:
        ok("plugin.json targets Agent Plugins 1.0.0")

    name = data.get("name")
    if not isinstance(name, str) or not name:
        err("plugin.json is missing the required 'name' field")
    elif len(name) > 64 or not NAME_RE.match(name):
        err(f"plugin.json name is invalid: {name!r} "
            "(1-64 chars, lowercase a-z0-9 . -, must start and end alphanumeric, no -- or ..)")
    else:
        ok(f"plugin.json name valid: {name}")

    unknown = [k for k in data if k not in ALLOWED]
    if unknown:
        err("plugin.json has fields outside the Agent Plugins schema: "
            + ", ".join(sorted(unknown))
            + " (client-specific data belongs in 'extensions' or in .claude-plugin/plugin.json)")
    else:
        ok("plugin.json has no fields outside the Agent Plugins schema")

    for key in ("version", "description", "homepage", "repository", "license"):
        if key in data and not isinstance(data[key], str):
            err(f"plugin.json {key} must be a string")
    if "keywords" in data and (not isinstance(data["keywords"], list)
                               or not all(isinstance(k, str) for k in data["keywords"])):
        err("plugin.json keywords must be an array of strings")
    if "author" in data:
        author = data["author"]
        if not isinstance(author, dict):
            err("plugin.json author must be an object with name/email/url")
        else:
            extra = [k for k in author if k not in ("name", "email", "url")]
            if extra:
                err("plugin.json author allows only name, email, url — got: "
                    + ", ".join(sorted(extra)))
            for k, v in author.items():
                if not isinstance(v, str):
                    err(f"plugin.json author.{k} must be a string")
    if "extensions" in data:
        ext = data["extensions"]
        if not isinstance(ext, dict) or not all(isinstance(v, dict) for v in ext.values()):
            err("plugin.json extensions must be an object of reverse-domain "
                "namespace keys mapping to objects")

    # Parity with the generated Claude Code manifest.
    if os.path.isfile(claude_path):
        try:
            with open(claude_path, encoding="utf-8") as fh:
                claude = json.load(fh)
        except (OSError, ValueError):
            claude = None
        if isinstance(claude, dict):
            drift = [k for k in SHARED if k in data and claude.get(k) != data[k]]
            if drift:
                err(".claude-plugin/plugin.json is out of sync with plugin.json on: "
                    + ", ".join(drift)
                    + " — run skills/skill-repo/scripts/sync-plugin-manifest.sh")
            else:
                ok(".claude-plugin/plugin.json is in sync with plugin.json")

    # Agent Plugins clients discover skills only under skills/<name>/SKILL.md.
    skills_dir = os.path.join(repo_dir, "skills")
    found = []
    if os.path.isdir(skills_dir):
        found = sorted(d for d in os.listdir(skills_dir)
                       if os.path.isfile(os.path.join(skills_dir, d, "SKILL.md")))
    if found:
        ok(f"skills/ holds {len(found)} portable skill(s): " + ", ".join(found))
    else:
        err("no skills/<name>/SKILL.md found — Agent Plugins clients do not "
            "discover a SKILL.md at the repository root")

print("\n".join(out))
PYEOF
)
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        case "$line" in
            OK:*) success "${line#OK:}" ;;
            ERROR:*) error "${line#ERROR:}" ;;
            *) error "portable manifest check produced unexpected output: $line" ;;
        esac
    done <<< "$PORTABLE_REPORT"
else
    error "plugin.json (portable Agent Plugins 1.0.0 manifest) not found at repo root — Agent Plugins clients (Cursor, Copilot, …) cannot load this plugin; see skill-repo skills/skill-repo/references/agent-plugins-compat.md"
fi

# --- README.md quality checks (warnings by default) ---
# Heading misses are warnings unless STRICT_README=1 promotes them to errors.
# The default must stay warnings-only: consumer repos run this script from
# main via the reusable validate.yml, so flipping the default would break
# their CI. Opt in per repo (or org-wide, later) by exporting STRICT_README=1.
readme_heading_miss() { case "${STRICT_README:-0}" in 1|[Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]) error "$1" ;; *) warning "$1" ;; esac; }

# Required level-2 headings (whole-line match) per skills/skill-repo/references/readme-template.md
README_REQUIRED_HEADINGS=(
    "What this skill solves"
    "Why this is a skill (model delta)"
    "Use when"
    "Expected outputs"
    "Context requirements"
    "Example prompts"
    "Related skills"
    "Installation"
    "Contributing"
    "License"
)

if [[ -f "$REPO_DIR/README.md" ]]; then
    # Either company name passes while the fleet moves from Netresearch to Lufox.
    if grep -qE "Lufox|Netresearch" "$REPO_DIR/README.md"; then
        success "README.md names the company (Lufox or Netresearch)"
    else
        warning "README.md should contain Lufox credits"
    fi

    for heading in "${README_REQUIRED_HEADINGS[@]}"; do
        # Whole-line match only (avoids substring hits inside ### headings or prose)
        if grep -Fxq "## ${heading}" "$REPO_DIR/README.md"; then
            success "README.md has ## ${heading}"
        else
            readme_heading_miss "README.md missing section (exact line ## ${heading}) — see skill-repo-skill skills/skill-repo/references/readme-template.md"
        fi
    done

    # --- Hand-typed version badge ------------------------------------------
    # No release step reads README.md (bump-version.sh, check-version-parity.sh),
    # so a static shields.io version badge is never updated. Measured
    # 2026-09-26: 2 of 39 netresearch/*-skill repos carried one, and
    # typo3-testing-skill showed 3.0.0 while the latest release was v5.22.1.
    # Warning only: a stale badge misleads readers but breaks nothing.
    if grep -qF -- 'img.shields.io/badge/version-' "$REPO_DIR/README.md"; then
        warning "README.md has a static version badge (img.shields.io/badge/version-…) that no release step updates — use the live form https://img.shields.io/github/v/release/lufox-digital/<repo>?sort=semver linked to https://github.com/lufox-digital/<repo>/releases (see readme-template.md)"
    fi

    # Every documented slash-command should be enumerated in the README so the
    # command (and mode) list does not silently drift when one is added. Warning
    # only: the name match is heuristic and a skill may intentionally omit one.
    if [[ -d "$REPO_DIR/commands" ]]; then
        for cmd_file in "$REPO_DIR"/commands/*.md; do
            [[ -e "$cmd_file" ]] || continue
            cmd_name="$(basename "$cmd_file" .md)"
            # -F: match the command name literally (a filename with regex
            # metacharacters can't break or mis-match). -w: require word
            # boundaries, so `/work-update` does not match inside
            # `commands/work-update.md` or a URL like `netresearch/work-update`.
            if grep -qFw -- "/${cmd_name}" "$REPO_DIR/README.md"; then
                success "README.md references /${cmd_name}"
            else
                warning "README.md does not mention command /${cmd_name} (commands/${cmd_name}.md) — keep the README command/mode list in sync when adding commands or modes"
            fi
        done
    fi

    # --- Install instructions must be runnable -------------------------------
    # A README documented steps that fail on the first command for as long as it
    # existed, and no gate could see it: an outside user reported it
    # (netresearch/retro-skill#90). Only FENCED command lines are considered — a
    # README may legitimately quote the wrong form in prose to warn against it,
    # and this one does.
    README_CMDS=$(awk '/^ {0,3}(```|~~~)/ { infence = !infence; next } infence' \
        "$REPO_DIR/README.md")
    MP_ADD=$(grep -E '^[[:space:]]*/plugin[[:space:]]+marketplace[[:space:]]+add[[:space:]]' \
        <<< "$README_CMDS" || true)
    if [[ -n "$MP_ADD" ]]; then
        # The ARGUMENT, not the line: a substring test makes
        # `add netresearch/foo-catalog` match the slug `netresearch/foo`, and
        # splitting on a single space mis-parses `install  <two spaces>`.
        MP_ADD_TARGETS=$(awk '{ for (i = 1; i <= NF; i++) if ($i == "add") { print $(i + 1); break } }' \
            <<< "$MP_ADD")
        SELF_SLUG=""
        if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
            SELF_SLUG="$GITHUB_REPOSITORY"
        elif SELF_URL=$(git -C "$REPO_DIR" remote get-url origin 2> /dev/null); then
            # owner/repo from any remote form, including the scp-style
            # git@host:group/repo.git and a GitLab subgroup path.
            SELF_URL="${SELF_URL%.git}"
            SELF_SLUG=$(awk -F'[:/]' '{ print $(NF - 1) "/" $NF }' <<< "$SELF_URL")
        fi
        # `marketplace add` resolves .claude-plugin/marketplace.json in the
        # TARGET repo. Pointing it at a repo that ships only plugin.json fails
        # with "Marketplace file not found" — provable locally when the target
        # is this repo.
        if [[ -n "$SELF_SLUG" && ! -f "$REPO_DIR/.claude-plugin/marketplace.json" ]] \
            && grep -Fxq -- "$SELF_SLUG" <<< "$MP_ADD_TARGETS"; then
            error "README.md: '/plugin marketplace add $SELF_SLUG' cannot work — the target must be a catalog repo shipping .claude-plugin/marketplace.json, and this repo ships .claude-plugin/plugin.json. Point it at netresearch/claude-code-marketplace (its entry names this repo as the source, so the code still comes from here)."
        else
            success "README.md marketplace-add target is not this repo"
        fi
        # The add line alone registers a marketplace and installs nothing.
        MP_INSTALL=$(grep -E '^[[:space:]]*/plugin[[:space:]]+install[[:space:]]' \
            <<< "$README_CMDS" || true)
        if [[ -z "$MP_INSTALL" ]]; then
            warning "README.md documents '/plugin marketplace add' but no '/plugin install <plugin>@<marketplace>' line — following it leaves the reader with a registered marketplace and no plugin"
        else
            MP_INSTALL_TARGETS=$(awk '{ for (i = 1; i <= NF; i++) if ($i == "install") { print $(i + 1); break } }' \
                <<< "$MP_INSTALL")
            while IFS= read -r target; do
                [[ -n "$target" ]] || continue
                case "$target" in
                    *@*/* | */*@*)
                        error "README.md: '/plugin install $target' — the part after @ is the marketplace NAME (e.g. netresearch-claude-code-marketplace), not owner/repo"
                        ;;
                    *@*) success "README.md install target names a marketplace: $target" ;;
                    *)
                        warning "README.md: '/plugin install $target' has no @<marketplace> suffix — ambiguous once more than one marketplace is configured"
                        ;;
                esac
            done <<< "$MP_INSTALL_TARGETS"
        fi
        # Not checkable here: whether the named catalog actually lists this
        # plugin. That needs the catalog fetched at validation time — see the
        # scheduled-job option in netresearch/skill-repo-skill#292.
    fi
fi

# --- Summary ---
echo ""
echo "========================================"
echo "Validation Summary"
echo "========================================"
echo -e "Errors:   ${RED}$ERRORS${NC}"
echo -e "Warnings: ${YELLOW}$WARNINGS${NC}"

if [[ $ERRORS -eq 0 ]]; then
    echo -e "${GREEN}Skill repository is valid!${NC}"
    exit 0
else
    echo -e "${RED}Skill repository has $ERRORS error(s) that must be fixed.${NC}"
    exit 1
fi

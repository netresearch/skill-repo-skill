#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/validate-python-lint.sh — the "Python lint" step of the validate.yml
# reusable, run against fixture repositories.
#
# The step is EXTRACTED from .github/workflows/validate.yml and executed, the
# way tests/tests-workflow.sh does it for tests.yml: a copy of the step in this
# file would pass after a revert. The cases pin the ty type check: a type error
# in the caller's code fails the step, the same error inside the vendored
# .skill-repo-tools checkout does not.
#
# WORKFLOW may point at another copy of validate.yml (for example the one on
# origin/main) to show which assertions an older version fails.
# Needs uv on PATH and network access to PyPI.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="${WORKFLOW:-$ROOT/.github/workflows/validate.yml}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail=0
check() { # check <name> <expected> <actual>
    local name="$1" expected="$2" actual="$3"
    if [[ "$expected" = "$actual" ]]; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: expected '$expected', got '$actual'"
        fail=1
    fi
    return 0
}

# step_body <step name> — prints the `run: |` block of that step, or nothing
step_body() {
    local step="$1"
    python3 - "$WORKFLOW" "$step" <<'PY'
import sys

path, step = sys.argv[1], sys.argv[2]
lines = open(path).read().splitlines()
start = next((i for i, l in enumerate(lines) if l.strip() == f"- name: {step}"), None)
if start is None:
    sys.exit(0)
for i in range(start + 1, len(lines)):
    if lines[i].strip().startswith("- name:"):
        break
    if lines[i].strip() == "run: |":
        indent = len(lines[i]) - len(lines[i].lstrip()) + 2
        body = []
        for line in lines[i + 1:]:
            if line.strip() and len(line) - len(line.lstrip()) < indent:
                break
            body.append(line[indent:] if len(line) >= indent else line)
        print("\n".join(body))
        break
PY
}

STEP="$WORK/python-lint.sh"
step_body "Python lint" > "$STEP"
if [[ ! -s "$STEP" ]]; then
    echo "  FAIL the \"Python lint\" step was not found in $WORKFLOW"
    echo "validate-python-lint: FAILED"
    exit 1
fi

# run_step <fixture dir> — runs the extracted step there, prints its exit code
run_step() {
    local dir="$1"
    (cd "$dir" && env -u VIRTUAL_ENV bash -e "$STEP" > "$dir.log" 2>&1)
    echo $?
}

# A line ruff accepts and formats unchanged, and ty rejects (invalid-assignment)
TYPE_ERROR='x: int = "not an int"'

echo "Python lint step of $WORKFLOW"

# 1. A type error in the caller's own code fails the step
mkdir -p "$WORK/caller"
printf '%s\n' "$TYPE_ERROR" > "$WORK/caller/module.py"
rc=$(run_step "$WORK/caller")
check "a type error in the caller's code fails the step" 1 "$rc"
check "the failure is ty's diagnostic" yes "$(grep -q 'invalid-assignment' "$WORK/caller.log" && echo yes || echo no)"

# 2. The same error inside the vendored tools checkout is not checked
mkdir -p "$WORK/vendored/.skill-repo-tools"
printf 'X = 1\n' > "$WORK/vendored/module.py"
printf '%s\n' "$TYPE_ERROR" > "$WORK/vendored/.skill-repo-tools/tool.py"
rc=$(run_step "$WORK/vendored")
check "a type error inside .skill-repo-tools does not fail the step" 0 "$rc"

# 3. Clean code passes, and ty ran
mkdir -p "$WORK/clean"
printf 'X: int = 1\n' > "$WORK/clean/module.py"
rc=$(run_step "$WORK/clean")
check "clean code passes the step" 0 "$rc"
check "the step ran ty" yes "$(grep -q '=== ty check ===' "$WORK/clean.log" && echo yes || echo no)"

if [[ $fail -ne 0 ]]; then
    for f in "$WORK"/*.log; do echo "--- $f"; cat "$f"; done
    echo "validate-python-lint: FAILED"
    exit 1
fi
echo "validate-python-lint: all checks passed"

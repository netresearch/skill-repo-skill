#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/migrate-licensing.sh — exercises scripts/migrate-licensing.sh, which
# rewrites a repo's licensing in place (creates the split files, deletes the
# bare LICENSE, rewrites the README's License section).
#
# A script that deletes a file and rewrites a README had no test at all. The
# fixtures below are throwaway directories, never the repo itself.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$(cd "$HERE/.." && pwd)/skills/skill-repo/scripts/migrate-licensing.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail=0
NOW="$(date +%Y)"
check() { # check <name> <expected> <actual>
    if [ "$2" = "$3" ]; then
        echo "  ok   $1"
    else
        echo "  FAIL $1: expected '$2', got '$3'"
        fail=1
    fi
}

# fixture <name> <license-kind: mit|gpl>
fixture() {
    local d="$WORK/$1"
    mkdir -p "$d"
    if [ "$2" = "gpl" ]; then
        printf 'GNU GENERAL PUBLIC LICENSE\nVersion 3, 29 June 2007\n' > "$d/LICENSE"
    else
        printf 'MIT License\n\nCopyright (c) 2024 Someone\n' > "$d/LICENSE"
    fi
    cat > "$d/README.md" <<'EOF'
# Demo

## License

MIT — see LICENSE.

## Something else

Untouched.
EOF
    echo "$d"
}

echo "migrate-licensing.sh"

# --- 1. an MIT repo keeps its MIT text and gains the split ------------------
repo=$(fixture mit mit)
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "exits cleanly on an MIT repo" 0 "$?"
check "LICENSE-MIT created"          yes "$([ -f "$repo/LICENSE-MIT" ] && echo yes || echo no)"
check "LICENSE-CC-BY-SA-4.0 created" yes "$([ -f "$repo/LICENSE-CC-BY-SA-4.0" ] && echo yes || echo no)"
check "the bare LICENSE is gone"     yes "$([ -f "$repo/LICENSE" ] && echo no || echo yes)"
# The holder is preserved and only the year is extended — a foreign copyright
# notice must never be replaced by Lufox's.
check "the original copyright holder survives" yes \
    "$(grep -q 'Someone' "$repo/LICENSE-MIT" && echo yes || echo no)"
check "the year range is extended to the current year" yes \
    "$(grep -q "Copyright (c) 2024-$NOW Someone" "$repo/LICENSE-MIT" && echo yes || echo no)"
check "the unrelated README section survives" yes \
    "$(grep -q '## Something else' "$repo/README.md" && echo yes || echo no)"

# A copyright line in the README's License section (the README template puts
# one there) survives the rewrite of that section, holder and all.
repo=$(fixture readme_copyright mit)
python3 - "$repo/README.md" <<'PYEOF'
import sys
p = sys.argv[1]
t = open(p).read().replace("MIT — see LICENSE.\n", "MIT — see LICENSE.\n\nCopyright (c) 2024 [Someone](https://example.com/)\n")
open(p, "w").write(t)
PYEOF
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "the README copyright line survives the License rewrite" yes \
    "$(grep -qF 'Copyright (c) 2024 [Someone](https://example.com/)' "$repo/README.md" && echo yes || echo no)"
check "the License section is still rewritten" yes \
    "$(grep -q 'This project uses split licensing' "$repo/README.md" && echo yes || echo no)"

# --- 2. a GPL repo gets MIT written from scratch, not copied ----------------
repo=$(fixture gpl gpl)
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "exits cleanly on a GPL repo" 0 "$?"
check "GPL text is not carried into LICENSE-MIT" yes \
    "$(grep -q 'GNU GENERAL PUBLIC' "$repo/LICENSE-MIT" && echo no || echo yes)"
check "LICENSE-MIT is an MIT licence" yes \
    "$(grep -q 'MIT License' "$repo/LICENSE-MIT" && echo yes || echo no)"

# --- 3. rerunning is not destructive ----------------------------------------
before=$(cat "$repo/LICENSE-MIT")
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "a second run leaves LICENSE-MIT unchanged" "$before" "$(cat "$repo/LICENSE-MIT")"

# A rerun on a migrated MIT repo must keep the holder the first run preserved.
# The bare LICENSE is gone by then, and the from-scratch branch used to rewrite
# LICENSE-MIT with Lufox as the copyright holder.
repo=$(fixture rerun_mit mit)
bash "$SCRIPT" "$repo" >/dev/null 2>&1
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "a rerun keeps a foreign copyright holder" yes \
    "$(grep -q 'Someone' "$repo/LICENSE-MIT" && echo yes || echo no)"

# --- 4. --help prints usage and touches nothing (issue #341) ----------------
# The flag used to be taken as the repository path: the script got as far as
# writing into a directory named `--help`.
cd "$WORK" || exit 1
out=$(bash "$SCRIPT" --help 2>&1); rc=$?
check "--help exits 0"                 0   "$rc"
check "--help prints the usage line"   yes "$(grep -q 'Usage:' <<<"$out" && echo yes || echo no)"
check "--help does not start a migration" yes "$(grep -q 'Migrating licensing' <<<"$out" && echo no || echo yes)"
bash "$SCRIPT" --bogus >/dev/null 2>&1
check "an unknown option exits 2"      2   "$?"
bash "$SCRIPT" "$WORK/does-not-exist" >/dev/null 2>&1
check "a missing directory exits 2"    2   "$?"

# --- 5. the years come from the repository (issue #341) ---------------------
# A repository whose first commit is from 2023 gets 2023-<now>, not a literal.
repo=$(fixture history gpl)
git -C "$repo" init -q
git -C "$repo" -c user.name=t -c user.email=t@example.invalid \
    commit -q --allow-empty --date='2023-05-01T12:00:00' -m first
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "LICENSE-MIT carries the repository's own years" yes \
    "$(grep -q "Copyright (c) 2023-$NOW Lufox Digital GmbH" "$repo/LICENSE-MIT" && echo yes || echo no)"
check "LICENSE-CC-BY-SA-4.0 carries the same years" yes \
    "$(grep -q "Copyright (c) 2023-$NOW Lufox Digital GmbH" "$repo/LICENSE-CC-BY-SA-4.0" && echo yes || echo no)"

# An existing range is extended, not nested.
repo=$(fixture range mit)
printf 'MIT License\n\nCopyright (c) 2021-2022 Someone\n' > "$repo/LICENSE"
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "an existing year range is extended, not nested" "Copyright (c) 2021-$NOW Someone" \
    "$(grep -o 'Copyright (c) [0-9-]* Someone' "$repo/LICENSE-MIT")"

# Every notice is extended on its own: one already current must not stop the
# others. And a notice that starts this year stays one year, not "now-now".
repo=$(fixture two_notices mit)
printf 'MIT License\n\nCopyright (c) 2019 Someone\nCopyright (c) %s Other\n' "$NOW" > "$repo/LICENSE"
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "a stale notice beside a current one is still extended" yes \
    "$(grep -q "Copyright (c) 2019-$NOW Someone" "$repo/LICENSE-MIT" && echo yes || echo no)"
check "a notice from this year stays a single year" yes \
    "$(grep -qx "Copyright (c) $NOW Other" "$repo/LICENSE-MIT" && echo yes || echo no)"

# A shallow clone hides the first commit, so the years cannot be derived. The
# script refuses and writes nothing rather than stamping a wrong year.
src=$(fixture shallow_src gpl)
git -C "$src" init -q
git -C "$src" -c user.name=t -c user.email=t@example.invalid \
    commit -q --allow-empty --date='2020-01-01T12:00:00' -m first
git -C "$src" -c user.name=t -c user.email=t@example.invalid \
    commit -q --allow-empty -m second
git clone -q --depth 1 "file://$src" "$WORK/shallow" 2>/dev/null
cp "$src/LICENSE" "$src/README.md" "$WORK/shallow/"
bash "$SCRIPT" "$WORK/shallow" >/dev/null 2>&1
check "a shallow clone exits 2"        2  "$?"
check "a shallow clone gets no LICENSE-MIT" yes \
    "$([ -f "$WORK/shallow/LICENSE-MIT" ] && echo no || echo yes)"

# --- 6. the source-of-truth manifest is edited, at its own indent (#341) ----
repo=$(fixture manifest mit)
mkdir -p "$repo/.claude-plugin"
printf '{\n  "name": "demo",\n  "version": "1.0.0",\n  "license": "MIT"\n}\n' > "$repo/plugin.json"
printf '{\n  "name": "demo",\n  "version": "1.0.0",\n  "license": "MIT",\n  "skills": ["./skills/demo"]\n}\n' \
    > "$repo/.claude-plugin/plugin.json"
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "the root plugin.json carries the new licence" '(MIT AND CC-BY-SA-4.0)' \
    "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["license"])' "$repo/plugin.json")"
check "the generated copy is regenerated to match" '(MIT AND CC-BY-SA-4.0)' \
    "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["license"])' "$repo/.claude-plugin/plugin.json")"
check "the root plugin.json keeps its 2-space indent" yes \
    "$(grep -q '^  "name"' "$repo/plugin.json" && echo yes || echo no)"

# --- 7. the README template's commented block survives (issue #494) --------
# The template ends its License section with a commented-out "## German
# summary" block. The rewrite used to stop at that heading inside the comment,
# delete the opening "<!--" line and leave a stray "-->" behind.
TEMPLATE="$(cd "$HERE/.." && pwd)/skills/skill-repo/templates/README.md.template"
contains() { # contains <file> <text>: yes when <text> occurs in <file> verbatim
    local path="$1" text="$2"
    python3 -c 'import sys; print("yes" if sys.argv[2] in open(sys.argv[1]).read() else "no")' "$path" "$text"
}
comment_block() { # the template's comment block, from "<!-- Optional" to "-->"
    local path="$1"
    python3 - "$path" <<'PYEOF'
import re, sys
m = re.search(r"<!-- Optional.*?-->", open(sys.argv[1]).read(), re.S)
print(m.group(0) if m else "MISSING")
PYEOF
}
repo=$(fixture template mit)
cp "$TEMPLATE" "$repo/README.md"
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "the template run exits cleanly" 0 "$?"
check "the template's comment block is unchanged" "$(comment_block "$TEMPLATE")" "$(comment_block "$repo/README.md")"
check "every <!-- in the template README is still closed" "$(grep -c -- '<!--' "$TEMPLATE")/$(grep -c -- '-->' "$TEMPLATE")" \
    "$(grep -c -- '<!--' "$repo/README.md")/$(grep -c -- '-->' "$repo/README.md")"
check "the template's License section is rewritten" yes \
    "$(grep -q 'This project uses split licensing' "$repo/README.md" && echo yes || echo no)"
check "the template's copyright line survives" yes \
    "$(grep -qF 'Copyright (c) {YEAR} [Lufox Digital GmbH](https://www.lufox.de/)' "$repo/README.md" && echo yes || echo no)"
check "the heading after the template's License section keeps its blank line" yes \
    "$(contains "$repo/README.md" $'-->\n\n## Repository layout')"

# Step 5 rewrites any README, so a rerun on a migrated repository goes through
# the same rewrite and must leave the README as the first run wrote it.
first=$(cat "$repo/README.md")
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "a rerun leaves the template README unchanged" "$first" "$(cat "$repo/README.md")"

# Without a comment block the section still ends at the next heading, and the
# blank line before that heading stays.
repo=$(fixture blank_line mit)
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "the heading after the License section keeps its blank line" yes \
    "$(contains "$repo/README.md" $'full terms.\n\n## Something else')"

# The README keeps its final newline when the License section is the last one.
repo=$(fixture last_section mit)
printf '# Demo\n\n## License\n\nMIT — see LICENSE.\n' > "$repo/README.md"
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "a README ending in the License section keeps its final newline" yes \
    "$(contains "$repo/README.md" $'full terms.\n')"

# Every License section is rewritten, each from its own text: the second one is
# replaced first, so the offsets of the first stay valid.
repo=$(fixture two_sections mit)
printf '# Demo\n\n## License\n\nCopyright (c) 2020 First\n\n## Usage\n\nText.\n\n## License\n\nCopyright (c) 2021 Second\n\n## End\n' > "$repo/README.md"
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "both License sections are rewritten" 2 "$(grep -c 'This project uses split licensing' "$repo/README.md")"
check "each License section keeps its own copyright line" yes \
    "$(contains "$repo/README.md" $'full terms.\n\nCopyright (c) 2020 First\n\n## Usage\n\nText.\n\n## License\n\nThis project')"

# A comment on the copyright line is kept, and no trailing blanks are left where
# it stood.
repo=$(fixture inline_comment mit)
printf '# Demo\n\n## License\n\nCopyright (c) 2024 Foo <!-- bump yearly -->\n\n## End\n' > "$repo/README.md"
bash "$SCRIPT" "$repo" >/dev/null 2>&1
check "a copyright line with an inline comment has no trailing blanks" yes \
    "$(contains "$repo/README.md" $'Copyright (c) 2024 Foo\n\n<!-- bump yearly -->\n\n## End')"

echo
if [ "$fail" -eq 0 ]; then
    echo "All migrate-licensing tests passed"
else
    echo "Some migrate-licensing tests FAILED"
fi
exit "$fail"

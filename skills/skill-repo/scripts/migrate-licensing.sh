#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# migrate-licensing.sh - Migrate a skill repo from single LICENSE to split licensing
# Usage: ./migrate-licensing.sh [<repo-root-path>]
#        ./migrate-licensing.sh --help
set -euo pipefail

usage() { grep -v '^# SPDX-' "$0" | sed -n '2,4p' | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
esac

REPO_DIR="${1:-.}"
if [[ ! -d "$REPO_DIR" ]]; then
    echo "not a directory: $REPO_DIR" >&2
    exit 2
fi

# The copyright years come from the repository, not from this file: the year of
# its first commit through the current year, or the current year alone when the
# two are the same or the directory has no history.
#
# A shallow clone's oldest reachable commit is not the repository's first, so
# the year would be wrong without anything saying so. Refuse rather than guess;
# fetching the history is the caller's decision, not a side effect of this one.
CURRENT_YEAR="$(date +%Y)"
if [[ "$(git -C "$REPO_DIR" rev-parse --is-shallow-repository 2>/dev/null || true)" == "true" ]]; then
    echo "shallow clone: the first commit is not available, so the copyright years cannot be derived." >&2
    echo "Run: git -C $REPO_DIR fetch --unshallow" >&2
    exit 2
fi
FIRST_YEAR="$(git -C "$REPO_DIR" log --reverse --format=%ad --date=format:%Y 2>/dev/null | head -n 1 || true)"
FIRST_YEAR="${FIRST_YEAR:-$CURRENT_YEAR}"
if [[ "$FIRST_YEAR" == "$CURRENT_YEAR" ]]; then
    YEAR="$CURRENT_YEAR"
else
    YEAR="$FIRST_YEAR-$CURRENT_YEAR"
fi

echo "Migrating licensing in: $REPO_DIR"

# 1. Create LICENSE-MIT
if [[ -f "$REPO_DIR/LICENSE" ]]; then
    if grep -q "GNU GENERAL PUBLIC LICENSE" "$REPO_DIR/LICENSE"; then
        echo "INFO: Repo has GPL license — creating MIT from scratch"
        cat > "$REPO_DIR/LICENSE-MIT" << MITEOF
MIT License

Copyright (c) $YEAR Lufox Digital GmbH

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
MITEOF
    else
        # Existing MIT — copy it and extend its own year range to the current
        # year. The holder and the start year are the licence's, never ours. A
        # range already present is extended, not nested: 2024-2025 becomes
        # 2024-<current>, not 2024-<current>-2025.
        cp "$REPO_DIR/LICENSE" "$REPO_DIR/LICENSE-MIT"
        # Each notice on its own: a licence can carry several, and one that is
        # already current must not stop the others from being extended. A
        # notice that starts in the current year stays a single year.
        python3 - "$REPO_DIR/LICENSE-MIT" "$CURRENT_YEAR" << 'PYEOF'
import re, sys
path, now = sys.argv[1], sys.argv[2]
def extend(m):
    start = m.group(1)
    return m.group(0) if start == now else f"Copyright (c) {start}-{now}"
with open(path) as f:
    text = f.read()
with open(path, "w") as f:
    f.write(re.sub(r"Copyright \(c\) (\d{4})(?:-\d{4})?", extend, text))
PYEOF
    fi
    # Stage removal of old LICENSE
    git -C "$REPO_DIR" rm -f LICENSE 2>/dev/null || rm -f "$REPO_DIR/LICENSE"
elif [[ -f "$REPO_DIR/LICENSE-MIT" ]]; then
    # Already migrated. Writing it again from scratch would replace a copyright
    # holder the first run deliberately preserved with Lufox's.
    echo "INFO: LICENSE-MIT already exists — leaving it untouched"
else
    echo "INFO: No LICENSE found — creating LICENSE-MIT from scratch"
    cat > "$REPO_DIR/LICENSE-MIT" << MITEOF
MIT License

Copyright (c) $YEAR Lufox Digital GmbH

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
MITEOF
fi

# 2. Create LICENSE-CC-BY-SA-4.0
cat > "$REPO_DIR/LICENSE-CC-BY-SA-4.0" << CCEOF
Creative Commons Attribution-ShareAlike 4.0 International

Copyright (c) $YEAR Lufox Digital GmbH

This work is licensed under the Creative Commons Attribution-ShareAlike 4.0
International License. To view a copy of this license, visit
https://creativecommons.org/licenses/by-sa/4.0/ or send a letter to
Creative Commons, PO Box 1866, Mountain View, CA 94042, USA.

You are free to:
- Share: copy and redistribute the material in any medium or format
- Adapt: remix, transform, and build upon the material for any purpose,
  even commercially

Under the following terms:
- Attribution: You must give appropriate credit, provide a link to the
  license, and indicate if changes were made.
- ShareAlike: If you remix, transform, or build upon the material, you
  must distribute your contributions under the same license as the original.
CCEOF

# 3. Update composer.json and the plugin manifest.
#
# The root plugin.json is the source of truth; .claude-plugin/plugin.json is
# generated from it by sync-plugin-manifest.sh, which would overwrite an edit
# made to the copy. So the root is edited and the copy regenerated. Only a
# repository that has no root manifest yet gets the copy edited directly.
# Each file keeps its own indentation, so the edit is one line and not a
# reformat of the whole document.
python3 - "$REPO_DIR" << 'PYEOF'
import json, os, re, sys
repo_dir = sys.argv[1]

manifests = ["composer.json"]
if os.path.isfile(os.path.join(repo_dir, "plugin.json")):
    manifests.append("plugin.json")
elif os.path.isfile(os.path.join(repo_dir, ".claude-plugin", "plugin.json")):
    manifests.append(os.path.join(".claude-plugin", "plugin.json"))

for rel_path in manifests:
    full_path = os.path.join(repo_dir, rel_path)
    if not os.path.isfile(full_path):
        continue
    with open(full_path) as f:
        text = f.read()
    m = re.search(r'^([ \t]+)"', text, re.M)
    indent = m.group(1) if m else "  "
    data = json.loads(text)
    data['license'] = '(MIT AND CC-BY-SA-4.0)'
    with open(full_path, 'w') as f:
        json.dump(data, f, indent=indent, ensure_ascii=False)
        f.write('\n')
    print(f"Updated {rel_path} license")
PYEOF

SYNC="$(dirname "$0")/sync-plugin-manifest.sh"
if [[ -f "$REPO_DIR/plugin.json" && -f "$REPO_DIR/.claude-plugin/plugin.json" ]]; then
    if [[ -f "$SYNC" ]]; then
        bash "$SYNC" --repo "$REPO_DIR"
    else
        echo "WARN: .claude-plugin/plugin.json not regenerated — run sync-plugin-manifest.sh"
    fi
fi

# 5. Update README.md license section
if [[ -f "$REPO_DIR/README.md" ]]; then
    python3 - "$REPO_DIR" << 'PYEOF'
import re, sys

repo_dir = sys.argv[1] if len(sys.argv) > 1 else "."
readme_path = f"{repo_dir}/README.md"

with open(readme_path, 'r') as f:
    content = f.read()

# Replace license section
new_license = """## License

This project uses split licensing:

- **Code** (scripts, workflows, configs): [MIT](LICENSE-MIT)
- **Content** (skill definitions, documentation, references): [CC-BY-SA-4.0](LICENSE-CC-BY-SA-4.0)

See the individual license files for full terms."""

# Match ## License section until next ## heading or --- or end of file.
# A copyright line already in the section (the README template puts one
# there) is kept below the new text: the holder is the repository's, as in
# LICENSE-MIT, and the script must not drop or replace it.
#
# The boundary is searched in a copy whose HTML comments are blanked out,
# character for character, so a heading inside a comment (the template's
# commented "## German summary") does not end the section. A complete comment
# inside the section is kept verbatim after the copyright lines, and the
# whitespace before the next heading stays as it was (issue #494).
pattern = r'## License\n.*?(?=\n## |\n---|\Z)'
comment = re.compile(r'<!--.*?-->', re.DOTALL)
masked = comment.sub(lambda c: re.sub(r'[^\n]', ' ', c.group(0)), content)
def replace_license(start, end):
    section = content[start:end]
    kept = [k.rstrip() for k in re.findall(r'^Copyright \(c\) .*$', masked[start:end], flags=re.M)]
    comments = comment.findall(section)
    trailing = section[len(section.rstrip()):]
    return (new_license
            + ("\n\n" + "\n".join(kept) if kept else "")
            + ("\n\n" + "\n\n".join(comments) if comments else "")
            + trailing)
for m in reversed(list(re.finditer(pattern, masked, flags=re.DOTALL))):
    content = content[:m.start()] + replace_license(m.start(), m.end()) + content[m.end():]

# Fix structure diagrams
content = re.sub(
    r'├── LICENSE\s+# (?:MIT|GPL[^\n]*)',
    '├── LICENSE-MIT           # Code license (MIT)\n├── LICENSE-CC-BY-SA-4.0  # Content license (CC-BY-SA-4.0)',
    content
)

with open(readme_path, 'w') as f:
    f.write(content)
PYEOF
    echo "Updated README.md license section"
fi

echo "Done! Review changes with: git -C $REPO_DIR diff"

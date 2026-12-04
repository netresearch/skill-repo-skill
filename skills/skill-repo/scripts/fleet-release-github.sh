#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# fleet-release-github.sh — fleet release driver for the PUBLIC GitHub skill
# repos (github.com/<org>, default lufox-digital).
#
# Mechanizes references/release-discipline.md so a sweep stops hand-writing
# driver scripts and re-earning their bugs (issue #218). Fleets on other hosts
# ship their own driver in their own (private) infrastructure — the API shapes
# differ enough that one script serving several hosts is how jq filters
# silently return empty. Everything host-independent lives in
# fleet-release-common.sh; a foreign-host driver vendors that engine and
# defines the host_* callbacks documented in its header.
#
# Usage:
#   fleet-release-github.sh repos    [--org ORG]          (print the discovered fleet)
#   fleet-release-github.sh survey   --workdir DIR [--repos "r1 r2"|--repos-file F] [--org ORG]
#   fleet-release-github.sh manifest --workdir DIR
#   fleet-release-github.sh bump     --workdir DIR [--plan F]
#   fleet-release-github.sh finish   --workdir DIR [--plan F] [--continue]
#
# Flow: survey (read-only API) -> manifest (offline classification; STOPS for
# human approval) -> bump (worktree, bump-version.sh, changelog roll, PR,
# auto-merge arm) -> finish (merge gate, parity from origin/<default>, signed
# tag on the remote tip, Release verification, cleanup). Re-running any phase
# is resumable: remote reality, not local state, decides what is left to do.
#
# The driver never merges a PR this sweep did not open, never unarchives,
# never clones, never invents versions or PR bodies, never touches CI files,
# and only releases the default-branch tip.
#
# Environment:
#   FR_COMMIT_TRAILERS  Newline-separated `Key: value` lines appended to every
#                       bump commit as git trailers (requires git >= 2.32).
#                       Where a policy requires agent/tool disclosure on every
#                       commit, set it — the driver appends the lines verbatim
#                       and interprets none of them, so which keys a fleet uses
#                       stays the operator's decision:
#                         export FR_COMMIT_TRAILERS='Assisted-by: <agent>:<model>
#                         Agent-Session: <url>'
#                       Unset, bump commits keep `--signoff` alone.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=fleet-release-common.sh
# shellcheck disable=SC1091  # resolved at runtime relative to this script
source "$SCRIPT_DIR/fleet-release-common.sh"

FR_HOST=github
# shellcheck disable=SC2034  # consumed by the sourced engine's epilogues
FR_DRIVER="$0"
FR_ORG="${FR_ORG:-lufox-digital}"

usage() {
    grep -v '^# SPDX-' "$0" | sed -n '2,33p' | sed 's/^# \{0,1\}//'
    exit "${1:-1}"
}

# ---------------------------------------------------------------------------
# Host callbacks (see the contract in fleet-release-common.sh)
# ---------------------------------------------------------------------------
host_display() { echo "$FR_ORG/$1"; }
host_origin_suffix() { echo "github.com/$FR_ORG/$1"; }

host_remote_tip() { # REPO BRANCH
    gh api "repos/$FR_ORG/$1/commits/$2" --jq .sha
}

gh_json() { # ARGS... — gh api that NEVER leaks an HTTP error body as data:
    # on 403/404/5xx gh prints the JSON error to STDOUT (verified with gh
    # 2.97), so every `$(gh api ... || echo "")` capture is poisoned. Output
    # only reaches the caller when the call succeeded.
    # Exit 4 when the server ANSWERED 404: that is a read with a result, "no
    # such object". The error body gh prints to STDOUT says so (gh 2.102:
    # {"message":"Not Found",…,"status":"404"}), so no temp file for stderr
    # is needed. Exit 1 for every other failure — rate limit, 5xx, network —
    # where nothing was read at all. Callers that only test for success see
    # no difference; host_release_verify needs it to keep "not there yet"
    # apart from "could not look".
    local out rc=0
    out=$(gh api "$@" 2> /dev/null) || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    if jq -e '(.status // "") == "404" or .message == "Not Found"' <<< "$out" > /dev/null 2>&1; then
        return 4
    fi
    # Every other failure names its cause in the log: the 404 above is the
    # expected answer while a Release is queued and stays quiet, but an auth
    # failure, a 5xx or a rate limit must not vanish behind "cannot read".
    # REST errors are {"message":…}; a GraphQL error is {"errors":[{"message":…}]},
    # and --paginate --slurp wraps either in an array — the merge gate's
    # rate limit (#393) arrives in exactly that shape.
    printf 'gh api failed: %s\n' \
        "$(jq -r '(if type == "array" then .[0] else . end) | .message // .errors[0].message // empty' \
            <<< "$out" 2> /dev/null | grep . || echo 'no response body (network?)')" >&2
    return 1
}

fr_resolve_self_login() { # set FR_SELF_LOGIN, or die — never leave it poisoned.
    # `gh api user --jq .login` applies the filter to the ERROR body too, so an
    # expired token yields the string "null". The author gate then compares
    # every PR author against "null" and classifies the sweep's own PRs as
    # BLOCKED-FOREIGN-PR. Failing here says why; a statement, not a $( ), so
    # fr_die ends the run instead of a subshell.
    [[ -n "$FR_SELF_LOGIN" ]] && return 0
    FR_SELF_LOGIN=$(gh_json user | jq -r '.login // empty') || FR_SELF_LOGIN=""
    [[ -n "$FR_SELF_LOGIN" ]] \
        || fr_die "cannot resolve the authenticated gh login — check 'gh auth status'"
}

gh_ci_status() { # check-runs JSON on stdin -> the "CI on default" value.
    # One verdict per check NAME, from its newest run: the same check can run
    # on one commit several times (a merge_group run before the merge, the push
    # run after it, a re-run). Counting every run reported a failure that a
    # later run of the same check had already replaced
    # (a skill repository, WCAG AA contrast, 2026-11-18). A run with
    # no start time yet is queued, so it counts as the newest.
    jq -r '[.check_runs[]] as $all
        | [$all | group_by(.name)[] | max_by(.started_at // "9999")] as $r
        | ([$r[] | select(.status != "completed")] | length) as $pending
        | ([$r[] | select(.status == "completed"
            and (.conclusion | IN("success","skipped","neutral") | not)) | .name]) as $failed
        | if ($all | length) == 0 then "none"
          elif .total_count > 100 then "truncated(\(.total_count) runs)"
          elif ($failed | length) > 0 then "failed: " + ($failed | join(","))
          elif $pending > 0 then "pending(\($pending))"
          else "success" end'
}

gh_inert_files() { # compare JSON on stdin -> JSON array of the files whose
    # patch proves they ship nothing. Today one shape: the root package.json
    # where every changed line is the "private" key, plus trailing-comma edits
    # that each touch one member in place (a removed line directly followed by
    # its added twin). "private" only makes npm publish
    # refuse; no release job runs npm publish (release-discipline.md). A file
    # without a patch (too large, binary) is never inert: unknown releases.
    jq -c '
        def private_key: test("^\\s*\"private\"\\s*:\\s*(true|false)\\s*,?\\s*$");
        def nocomma: sub(",\\s*$"; "");
        [.files[]
         | select(.filename == "package.json" and .status == "modified"
                  and ((.patch // "") != ""))
         # Changed lines with their position in the patch. Positions matter: a
         # line moved from dependencies to devDependencies is a removed and an
         # added line with equal text, and only adjacency tells it from a comma
         # edit on the same member.
         | [.patch | split("\n") | to_entries[]
            | select(.value | test("^[-+]") and (test("^(\\+\\+\\+|---)") | not))
            | {at: .key, op: .value[0:1], text: .value[1:]}] as $changed
         | ($changed | map(select(.text | private_key | not))) as $rest
         | select(($changed | map(select(.text | private_key)) | length) > 0
                  and ($rest | length) % 2 == 0
                  and ([range(0; $rest | length; 2) as $i
                        | $rest[$i] as $old | $rest[$i + 1] as $new
                        | $old.op == "-" and $new.op == "+" and $new.at == $old.at + 1
                          and ($old.text | nocomma) == ($new.text | nocomma)]
                       | all))
         | .filename]'
}

host_survey_repo() { # REPO — one normalized row on stdout, or exit 1
    local r="$1" meta resolved archived def
    meta=$(gh_json "repos/$FR_ORG/$r") || return 1
    resolved=$(jq -r '.full_name' <<< "$meta")
    archived=$(jq -r '.archived' <<< "$meta")
    def=$(jq -r '.default_branch' <<< "$meta")

    local head
    head=$(gh_json "repos/$FR_ORG/$r/commits/$def" | jq -r '.sha // empty' || echo "")

    local rel last_tag tags
    rel=$(gh_json "repos/$FR_ORG/$r/releases/latest" | jq -r '.tag_name // empty' || echo "")
    # releases/latest 404s for never-released AND for tag-without-Release repos
    # (a release workflow that ran and died). The tags list tells them apart —
    # and it is NOT date-ordered, so pick the max by version, never .[0].
    # --paginate: one page would hide the newest tag of a >100-tag repo.
    # Same poisoned-capture class as host_release_verify: on 403/404 gh prints
    # the error body to STDOUT, and `[.[][]]` happily flattens {"message":…}
    # into ["Not Found", …]. The map(.name) below then fails, last_tag comes
    # back empty, and a rate-limited repo classifies FIRST-RELEASE — the survey
    # would offer to tag v1.0.0 over an existing history.
    local tags_failed=false
    if tags=$(gh_json --paginate "repos/$FR_ORG/$r/tags?per_page=100"); then
        tags=$(jq -s '[.[][]]' <<< "$tags" 2> /dev/null) || { tags='[]'; tags_failed=true; }
    else
        tags='[]'
        tags_failed=true
    fi
    # A failed query is NOT an empty tag list. Conflating them is how a
    # rate-limited repo reaches FIRST-RELEASE, so the failure travels in the row
    # and fr_classify turns it into SURVEY-INCOMPLETE — the same convention the
    # negative ahead/nonci sentinels already use for a failed compare.
    last_tag=$(jq -r "$FR_JQ_VPARSE"' map(.name) | max_by(vparse) // empty' <<< "$tags")

    # Every contents read: 404 is "absent", any other failure is recorded in
    # failed_reads and makes the row SURVEY-INCOMPLETE. Taken as absent, a
    # failed read would turn into "no release job", "no version", "no
    # composer version field" or "no changelog" and drop or misplan the repo.
    local rootv="" cpv="" composer_has_version=false release_gate=false raw rc
    local -a failed_reads=()
    rc=0; raw=$(gh_json -H "Accept: application/vnd.github.raw" "repos/$FR_ORG/$r/contents/plugin.json?ref=$def") || rc=$?
    case "$rc" in 0) rootv=$(jq -r '.version // empty' <<< "$raw" 2> /dev/null || echo "") ;; 4) ;; *) failed_reads+=("plugin.json") ;; esac
    rc=0; raw=$(gh_json -H "Accept: application/vnd.github.raw" "repos/$FR_ORG/$r/contents/.claude-plugin/plugin.json?ref=$def") || rc=$?
    case "$rc" in 0) cpv=$(jq -r '.version // empty' <<< "$raw" 2> /dev/null || echo "") ;; 4) ;; *) failed_reads+=(".claude-plugin/plugin.json") ;; esac
    # bump-version.sh refuses a composer version field mid-bump with a
    # half-written tree — surface it as a manifest row instead.
    rc=0; raw=$(gh_json -H "Accept: application/vnd.github.raw" "repos/$FR_ORG/$r/contents/composer.json?ref=$def") || rc=$?
    case "$rc" in
        0) jq -e 'has("version")' <<< "$raw" > /dev/null 2>&1 && composer_has_version=true ;;
        4) ;;
        *) failed_reads+=("composer.json") ;;
    esac
    rc=0; gh_json "repos/$FR_ORG/$r/contents/.github/workflows/release.yml?ref=$def" > /dev/null || rc=$?
    case "$rc" in 0) release_gate=true ;; 4) ;; *) release_gate=null; failed_reads+=("release workflow") ;; esac

    # Unreleased-section state, by the same rule the bump-time roll enforces —
    # an empty section becomes a manifest warning instead of a mid-bump failure.
    local cl_raw="" cl_state
    rc=0; cl_raw=$(gh_json -H "Accept: application/vnd.github.raw" "repos/$FR_ORG/$r/contents/CHANGELOG.md?ref=$def") || rc=$?
    case "$rc" in 0|4) ;; *) cl_raw=""; failed_reads+=("CHANGELOG.md") ;; esac
    # changelog.d/ fragments the roll will collect count as Unreleased content.
    # 404 is "no fragment directory"; any other failure is a failed read, not 0.
    local cl_fragments=0
    rc=0; raw=$(gh_json "repos/$FR_ORG/$r/contents/changelog.d?ref=$def") || rc=$?
    case "$rc" in
        0) cl_fragments=$(jq '[if type == "array" then .[] else empty end
                | select(.type == "file" and .name != "README.md" and (.name | endswith(".md")))]
                | length' <<< "$raw" 2> /dev/null) || { cl_fragments=0; failed_reads+=("changelog.d"); } ;;
        4) ;;
        *) failed_reads+=("changelog.d") ;;
    esac
    cl_state=$(fr_changelog_state "$cl_raw" "$cl_fragments")
    local failed_json
    failed_json=$(printf '%s\n' "${failed_reads[@]+"${failed_reads[@]}"}" | jq -Rsc 'split("\n") | map(select(. != ""))')

    # Measured CI state of the default branch — the manifest's precondition
    # column must show a value, never an assumed checkmark.
    local ci_status
    ci_status=$(gh_json "repos/$FR_ORG/$r/commits/$def/check-runs?per_page=100" \
        | gh_ci_status 2> /dev/null || echo "unknown")

    # --limit 100: the default of 30 would let a foreign release PR beyond the
    # first page slip past the BLOCKED-FOREIGN-PR gate.
    local prs
    prs=$(gh pr list --repo "$FR_ORG/$r" --state open --limit 100 \
        --json number,title,author,headRefName,url 2> /dev/null \
        | jq '[.[] | select((.headRefName | startswith("release/"))
                        or (.title | startswith("chore(release)"))
                        or (.title | startswith("chore: release")))
               | {id: (.number | tostring), url, author: .author.login,
                  branch: .headRefName, title}]' || echo '[]')

    local base ahead=-1 nonci=-1 subjects='[]' files='[]' files_truncated=false cmp inert='[]'
    base="$rel"
    [[ -n "$base" ]] || base="$last_tag"
    if [[ -z "$base" ]]; then
        ahead=0   # first release: there is no base, and -1 must mean only
        nonci=0   # "measurement FAILED" (SURVEY-INCOMPLETE), never "no base"
    else
        # compare runs for archived repos too: the unarchive decision needs to
        # see whether anything (e.g. a deprecation banner) is unshipped.
        # A FAILED call keeps the -1 sentinel -> SURVEY-INCOMPLETE, because a
        # transient 403 must never read as "no delta".
        cmp=$(gh_json "repos/$FR_ORG/$r/compare/$base...$def" || echo "")
        if [[ -n "$cmp" ]]; then
            ahead=$(jq -r '.ahead_by // 0' <<< "$cmp")
            # A rename counts with BOTH names: moving skills/x/references/a.md
            # to docs/a.md removes a shipped file, and the new name alone
            # would read as a docs-only (or CI-only) delta.
            local jq_paths='[.files[] | .filename, (.previous_filename // empty)]'
            nonci=$(jq --arg f "$FR_CI_ONLY_RE" \
                "$jq_paths"' | map(select(test($f) | not)) | length' <<< "$cmp" 2> /dev/null || echo -1)
            subjects=$(jq '[.commits[].commit.message | split("\n")[0]]' <<< "$cmp" 2> /dev/null || echo '[]')
            files=$(jq --arg f "$FR_CI_ONLY_RE" \
                "$jq_paths"' | map(select(test($f) | not))' <<< "$cmp" 2> /dev/null || echo '[]')
            # the compare API caps .files at 300 — 0-vs-nonzero stays valid,
            # the file list itself may be partial
            [[ "$(jq '.files | length' <<< "$cmp")" -ge 300 ]] && files_truncated=true
            inert=$(gh_inert_files <<< "$cmp" 2> /dev/null || echo '[]')
            [[ -n "$inert" ]] || inert='[]'
        fi
    fi

    jq -nc \
        --arg host "$FR_HOST" --arg repo "$r" --arg resolved "$resolved" \
        --arg def "$def" --arg head "$head" --argjson archived "$archived" \
        --arg rel "$rel" --arg last_tag "$last_tag" \
        --arg rootv "$rootv" --arg cpv "$cpv" \
        --argjson chv "$composer_has_version" --argjson gate "$release_gate" \
        --arg ci "$ci_status" --argjson ahead "$ahead" --argjson nonci "$nonci" \
        --argjson subjects "$subjects" --argjson files "$files" \
        --argjson trunc "$files_truncated" --argjson prs "$prs" \
        --arg clstate "$cl_state" --argjson tagsfailed "$tags_failed" \
        --argjson inert "$inert" --argjson failed "$failed_json" \
        '{host: $host, repo: $repo, resolved: $resolved, default: $def, head: $head,
          archived: $archived, empty: false, unreachable: false, duplicate_of: "",
          last_release: $rel, last_tag: $last_tag,
          root_plugin: $rootv, claude_plugin: $cpv,
          composer_has_version: $chv, release_gate: $gate, ci_status: $ci,
          ahead: $ahead, nonci: $nonci, files_truncated: $trunc,
          tags_failed: $tagsfailed, renames_counted: true,
          changelog_unreleased: $clstate,
          subjects: $subjects, files: $files, inert: $inert, failed_reads: $failed,
          open_release_prs: $prs, ci_tag_rules: "", notes: ""}'
}

host_create_pr() { # REPO BRANCH TITLE BODY TARGET -> "<number> <url>"
    local r="$1" branch="$2" title="$3" body="$4" target="$5" url num
    url=$(gh pr create --repo "$FR_ORG/$r" --head "$branch" --base "$target" \
        --title "$title" --body "$body") || return 1
    num=$(gh pr view "$branch" --repo "$FR_ORG/$r" --json number --jq .number) || return 1
    echo "$num $url"
}

host_find_release_pr() { # REPO BRANCH -> "<number> <url> <state> <author>"
    gh pr list --repo "$FR_ORG/$1" --head "$2" --state all \
        --json number,url,state,author --limit 1 \
        --jq '.[0] | select(. != null)
              | "\(.number) \(.url) \(.state | ascii_downcase) \(.author.login)"'
}

host_arm_automerge() { # REPO NUMBER
    if gh pr merge --auto --merge "$2" --repo "$FR_ORG/$1" 2>&1; then
        echo "auto-merge armed"
    else
        echo "auto-merge not armed (finish will merge plainly when green)"
    fi
}

# One GraphQL read per merge-gate poll. `gh pr view --json statusCheckRollup`
# does not expose whether a check is required; `isRequired` does, and it needs
# the PR number as an argument. Every page of check contexts is read (gh
# --paginate follows the contexts' pageInfo, --slurp returns the pages as one
# array): a red required check on page two must fail the gate, not leave it
# waiting on BLOCKED until the timeout.
# shellcheck disable=SC2016  # $owner/$repo/$number/$endCursor are GraphQL variables
FR_GH_MERGE_GATE_QUERY='query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      state mergeStateStatus mergeable
      autoMergeRequest { enabledAt }
      commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          __typename
          ... on CheckRun { name status conclusion isRequired(pullRequestNumber: $number) }
          ... on StatusContext { context state isRequired(pullRequestNumber: $number) }
        }
      } } } } }
    }
  }
}'

host_merge_gate() { # REPO NUMBER — wait until the PR is merged.
    # Terminal outcomes, read on EVERY poll in this order (never from a stale
    # first read): MERGED -> 0; CLOSED, merge conflict, or a red check the
    # branch rules REQUIRE -> 1; the deadline -> 1. Everything else keeps
    # waiting, including:
    #   - an unreadable poll (rate limit, 5xx, GraphQL error): a failed probe
    #     is not a state (#393), so it counts as still open;
    #   - a red check that is NOT required (template drift, a reviewer bot out
    #     of quota): GitHub merges over it, so the gate only notes it;
    #   - BLOCKED without a red required check (review thread, pending checks).
    # Completion-first: a QUEUED check reports conclusion "" (not null) and
    # must read as pending, never as failure.
    local r="$1" num="$2" deadline now j state mss mergeable failed_req \
        failed_opt last_opt="[]" pending automerge merr unread=0 nap last="no read yet"
    deadline=$(($(date +%s) + FR_MERGE_TIMEOUT))
    while true; do
        j=""
        if j=$(gh_json graphql --paginate --slurp -f owner="$FR_ORG" -f repo="$r" \
            -F number="$num" -f query="$FR_GH_MERGE_GATE_QUERY"); then
            # The PR fields from page one, the contexts of every page.
            j=$(jq -c '. as $pages
                | ($pages[0].data.repository.pullRequest // empty) as $pr
                | select($pr.state | IN("OPEN","MERGED","CLOSED"))
                | $pr + {contexts: [$pages[]
                    | (.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes // [])[]
                    | select(. != null)]}' <<< "$j" 2> /dev/null) || j=""
        fi
        if [[ -z "$j" ]]; then
            unread=$((unread + 1))
            last="unreadable for $unread consecutive poll(s)"
            echo "poll: cannot read PR #$num ($last) — not a state, still waiting"
        else
            unread=0
            state=$(jq -r '.state' <<< "$j")
            [[ "$state" == "MERGED" ]] && return 0
            if [[ "$state" == "CLOSED" ]]; then
                echo "PR #$num was closed without merge"
                return 1
            fi
            mss=$(jq -r '.mergeStateStatus // "UNKNOWN"' <<< "$j")
            mergeable=$(jq -r '.mergeable // "UNKNOWN"' <<< "$j")
            if [[ "$mergeable" == "CONFLICTING" || "$mss" == "DIRTY" ]]; then
                echo "PR #$num has a merge conflict (mergeable=$mergeable mergeState=$mss) — PR left open"
                return 1
            fi
            # Red = completed and not SUCCESS/SKIPPED/NEUTRAL (CheckRun), or a
            # StatusContext in ERROR/FAILURE.
            local red_sel='(.__typename == "CheckRun" and .status == "COMPLETED"
                    and (.conclusion | IN("SUCCESS","SKIPPED","NEUTRAL") | not))
                or (.__typename == "StatusContext"
                    and (.state | IN("SUCCESS","PENDING","EXPECTED") | not))'
            local ctx='.contexts'
            failed_req=$(jq -c "$ctx | map(select(($red_sel) and .isRequired == true) | (.name // .context))" <<< "$j")
            failed_opt=$(jq -c "$ctx | map(select(($red_sel) and .isRequired != true) | (.name // .context))" <<< "$j")
            if [[ "$failed_req" != "[]" ]]; then
                echo "red required checks on PR #$num: $failed_req — PR left open"
                return 1
            fi
            if [[ "$failed_opt" != "[]" && "$failed_opt" != "$last_opt" ]]; then
                echo "note: red checks on PR #$num that the branch rules do not require: $failed_opt — not a merge blocker"
            fi
            last_opt="$failed_opt"
            pending=$(jq "$ctx"' | map(select((.__typename == "CheckRun" and .status != "COMPLETED")
                    or (.__typename == "StatusContext" and (.state | IN("PENDING","EXPECTED"))))) | length' <<< "$j")
            automerge=no
            [[ "$(jq -r '.autoMergeRequest != null' <<< "$j")" == true ]] && automerge=armed
            last="state=$state mergeState=$mss pending=$pending"
            echo "poll: $last automerge=$automerge"
            # Merge plainly only on GitHub's own verdict that the PR may merge:
            # CLEAN, or UNSTABLE (mergeable, but a check that is not required
            # is red or pending) once nothing reported is still running — an
            # empty or not-yet-reported rollup is NOT green (queued workflows
            # are invisible to the rollup; a missing REQUIRED check shows as
            # BLOCKED, never as CLEAN or UNSTABLE).
            if [[ "$automerge" == no ]] \
                && { [[ "$mss" == "CLEAN" ]] || [[ "$mss" == "UNSTABLE" && "$pending" -eq 0 ]]; } \
                && ! merr=$(gh pr merge --merge "$num" --repo "$FR_ORG/$r" 2>&1); then
                echo "$merr"
                case "$merr" in
                    *"not allowed"*|*"protected branch"*)
                        echo "merge method rejected for PR #$num — needs a human (merge it per repo policy)"
                        return 1
                        ;;
                    *) : ;;
                esac
            fi
        fi
        now=$(date +%s)
        if [[ "$now" -ge "$deadline" ]]; then
            echo "TIMEOUT waiting for PR #$num to merge ($last)"
            return 1
        fi
        # Back off while reads fail (a rate limit does not lift faster for
        # being polled), capped at 4x the poll interval and never past the
        # deadline; a successful read resets it to the plain interval.
        nap="$FR_POLL_SECONDS"
        if [[ "$unread" -gt 1 ]]; then
            nap=$((FR_POLL_SECONDS * (unread > 3 ? 4 : unread)))
        fi
        [[ "$nap" -gt $((deadline - now)) ]] && nap=$((deadline - now))
        sleep "$nap"
    done
}

host_merge_commit() { # REPO NUMBER — the SHA the merged PR produced
    gh pr view "$2" --repo "$FR_ORG/$1" --json mergeCommit \
        --jq '.mergeCommit.oid // empty'
}

gh_release_run() { # REPO TAG — the workflow run a push of TAG started, as one
    # compact object: one not yet completed when there is one (any status but
    # `completed` — queued, in_progress, waiting, requested, pending), else the
    # newest. Nothing when no run belongs to the tag; exit 1 when the list
    # cannot be read. `branch=` matches a tag push's head_branch (2026-11-12,
    # data-tools-skill v1.9.10: the one Release run); the filter is repeated
    # here so a server-side mismatch cannot hand over another ref's run.
    local r="$1" tag="$2" out
    out=$(gh_json "repos/$FR_ORG/$r/actions/runs?branch=$tag&per_page=20") || return 1
    jq -c --arg t "$tag" \
        '[.workflow_runs[]? | select(.head_branch == $t)]
         | (map(select(.status != "completed")) | first) // first // empty' <<< "$out"
}

host_release_verify() { # REPO TAG — a pushed tag is not a release; assert the
    # Release object and its assets, then link it. 0 verified; 1 the last
    # read before the deadline answered and showed no Release with assets; 3
    # the last read before the deadline could not be made, so the state AT the
    # deadline is unknown — even when earlier reads answered 404. Those 404s
    # only say the Release was not there yet; a quota usually drains partway
    # through the window, and calling that "missing" is the false alarm below.
    # A failed read is not a state (#393, the merge gate's rule): a 403 from an
    # exhausted REST quota says nothing about the Release. Counting it as "not
    # there yet" turned agent-rules-skill v3.16.5 — complete, 6 assets — into
    # a post-tag failure that halted the 2026-10-23 sweep, because the quota
    # stayed at 0 past FR_RELEASE_TIMEOUT. Unreadable polls back off like the
    # merge gate's, and the deadline reports them as such.
    # A Release run that has not started is not a missing Release either: on
    # 2026-11-12 data-tools-skill v1.9.10's run sat queued for 12 minutes behind
    # a runner backlog, finish halted the sweep on "no verified Release", and
    # the run then succeeded. When the last read answered and the deadline has
    # passed, the workflow runs for the tag decide: a run not yet completed
    # extends the wait to FR_RELEASE_QUEUE_TIMEOUT (rc 5 when that passes too),
    # a completed run or none ends it after one more read of the Release, and
    # a run list that cannot be read is rc 3, since nobody knows then whether a
    # run is still queued.
    local r="$1" tag="$2" deadline now rel assets rc nap run run_rc run_id run_status started cap \
        unread=0 unread_total=0 polls=0 answered_404=0 extended=0 settled=0
    started=$(date +%s)
    deadline=$((started + FR_RELEASE_TIMEOUT))
    cap=$((started + FR_RELEASE_QUEUE_TIMEOUT))
    while true; do
        # gh_json, not a bare capture: while the Release workflow is queued
        # this 404s, and gh prints the error body to STDOUT, so `|| echo ""`
        # leaves {"message":"Not Found"} in $rel — non-empty, and the jq below
        # then errors on every poll of every repo (19 batch logs, 2026-09-03).
        polls=$((polls + 1))
        rc=0
        rel=$(gh_json "repos/$FR_ORG/$r/releases/tags/$tag") || rc=$?
        if [[ "$rc" -eq 0 || "$rc" -eq 4 ]]; then
            unread=0
            [[ "$rc" -eq 4 ]] && answered_404=$((answered_404 + 1))
            if [[ "$rc" -eq 0 ]]; then
                assets=$(jq '[.assets[].name] | length' <<< "$rel")
                if [[ "$assets" -gt 0 ]]; then
                    echo "RELEASE: $(jq -r '.html_url' <<< "$rel") assets: $(jq -c '[.assets[].name]' <<< "$rel")"
                    return 0
                fi
            fi
        else
            unread=$((unread + 1))
            unread_total=$((unread_total + 1))
            echo "poll: cannot read the Release for $tag (unreadable for $unread consecutive poll(s)) — not a state, still waiting"
        fi
        now=$(date +%s)
        if [[ "$unread" -eq 0 && "$settled" -eq 0 && ("$extended" -eq 1 || "$now" -ge "$deadline") ]]; then
            run_rc=0
            run=$(gh_release_run "$r" "$tag") || run_rc=$?
            if [[ "$run_rc" -ne 0 ]]; then
                # Before the cap an unreadable run list is not a state: keep
                # waiting. At the deadline it leaves the outcome unknown.
                if [[ "$now" -ge "$deadline" ]]; then
                    echo "UNVERIFIED: no Release with assets for $tag at the deadline, and the workflow runs for $tag could not be read, so whether its Release run is still queued is unknown; that is not evidence the Release is missing"
                    echo "last workflow runs:"
                    gh run list --repo "$FR_ORG/$r" --limit 3 2>&1 || true
                    return 3
                fi
            elif [[ -n "$run" && "$(jq -r '.status' <<< "$run")" != completed ]]; then
                run_id=$(jq -r '.id' <<< "$run")
                run_status=$(jq -r '.status' <<< "$run")
                if [[ "$now" -ge "$cap" ]]; then
                    FR_RELEASE_PENDING="run $run_id still $run_status after $((now - started))s"
                    echo "PENDING: no Release with assets for $tag — workflow $FR_RELEASE_PENDING (FR_RELEASE_QUEUE_TIMEOUT=${FR_RELEASE_QUEUE_TIMEOUT}s) — last workflow runs:"
                    gh run list --repo "$FR_ORG/$r" --limit 3 2>&1 || true
                    return 5
                fi
                if [[ "$extended" -eq 0 ]]; then
                    echo "workflow run $run_id for $tag is $run_status at the ${FR_RELEASE_TIMEOUT}s deadline — waiting up to FR_RELEASE_QUEUE_TIMEOUT=${FR_RELEASE_QUEUE_TIMEOUT}s"
                    extended=1
                    deadline="$cap"
                fi
            else
                # Completed, whatever its conclusion, or no run for the tag:
                # the wait is over. Read the Release once more, at once — a
                # run that completed between the two reads has published it.
                settled=1
                deadline="$now"
                continue
            fi
        fi
        if [[ "$now" -ge "$deadline" ]]; then
            if [[ "$unread" -gt 0 ]]; then
                # rate_limit does not draw from the core quota, so it still
                # answers when the quota is the cause — and says when to re-run.
                echo "UNVERIFIED: the Release for $tag could not be read at the deadline — the last $unread poll(s) were unreadable ($unread_total of $polls in total; $answered_404 earlier poll(s) answered 404, i.e. not published then); its state at the deadline is unknown, which is not evidence the Release is missing"
                echo "REST core quota: $(gh_json rate_limit \
                    | jq -r '.resources.core | "remaining=\(.remaining) reset=\(.reset | todate)"' 2> /dev/null \
                    || echo "unknown (rate_limit unreadable too)")"
                echo "last workflow runs:"
                gh run list --repo "$FR_ORG/$r" --limit 3 2>&1 || true
                return 3
            fi
            echo "no Release with assets for $tag — last workflow runs:"
            gh run list --repo "$FR_ORG/$r" --limit 3 2>&1 || true
            return 1
        fi
        # Back off while reads fail (a rate limit does not lift faster for
        # being polled), capped at 4x the poll interval and never past the
        # deadline — the same schedule as host_merge_gate.
        nap="$FR_POLL_SECONDS"
        if [[ "$unread" -gt 1 ]]; then
            nap=$((FR_POLL_SECONDS * (unread > 3 ? 4 : unread)))
        fi
        [[ "$nap" -gt $((deadline - now)) ]] && nap=$((deadline - now))
        sleep "$nap"
    done
}

# ---------------------------------------------------------------------------
# Fleet discovery
# ---------------------------------------------------------------------------
# The fleet is read from the repositories themselves, never from a list a
# person keeps: every non-fork, non-archived repo of the org whose default
# branch carries .claude-plugin/plugin.json, the file every later phase reads
# the version from (classification, plan, parity). A repo with only a root
# plugin.json is named on stderr and left out, so the gap is visible. A
# hand-kept list drifted from the org four times between 2026-08 and 2026-11
# and hid the repos it missed from every sweep. Left out as well:
#   - GitHub copies of repos released elsewhere: a homepage or description
#     matching FR_MIRROR_RE (default: a git.netresearch.de URL; the coding-ai
#     skills are mirrored here as private coding-ai-* repos and released by
#     the GitLab driver). Both fields, because the mirrors are not uniform:
#     3 of 52 had no homepage on 2026-11-18, but every one names the source
#     in its description;
#   - repos named in fleet-exclude-github.txt, one per line, each with the
#     reason in a comment (a repo versioned by commit, for instance);
#   - archived repos. One whose deprecation notice is still unreleased is
#     surveyed by name (--repos) and unarchived only on its own approval.
FR_MIRROR_RE="${FR_MIRROR_RE:-git\.netresearch\.de/}"

gh_file_state() { # REPO REF PATH — 0 PATH is a file on REF, 4 it is not
    # (404, or a directory of that name), 1 the read failed (never a guess)
    local r="$1" ref="$2" path="$3" out rc=0
    out=$(gh_json -X GET "repos/$FR_ORG/$r/contents/$path" -f "ref=$ref") || rc=$?
    [[ "$rc" -eq 0 ]] || return "$rc"
    [[ "$(jq -r 'if type == "object" then .type else "dir" end' <<< "$out" 2> /dev/null)" == file ]] && return 0
    return 4
}

host_discover_repos() { # EXCLUDEFILE — the fleet, one repo per line, sorted;
    # exit 1 and print nothing when any read failed: a partial fleet must not
    # look complete
    local exclude="$1" listing rows excluded name ref rc
    excluded=$(fr_list_names "$exclude") || { fr_err "discovery: cannot read $exclude"; return 1; }
    listing=$(gh_json --paginate "orgs/$FR_ORG/repos?type=all&per_page=100") || return 1
    rows=$(jq -r --arg mirror "$FR_MIRROR_RE" '.[]
            | select((.fork | not) and (.archived | not))
            | select(((.homepage // "") + " " + (.description // "")) | test($mirror) | not)
            | [.name, .default_branch] | @tsv' <<< "$listing") \
        || { fr_err "discovery: cannot parse the $FR_ORG repo listing"; return 1; }
    local -a found=()
    while IFS=$'\t' read -r name ref; do
        [[ -n "$name" ]] || continue
        grep -qxF -- "$name" <<< "$excluded" && continue
        rc=0
        gh_file_state "$name" "$ref" .claude-plugin/plugin.json || rc=$?
        if [[ "$rc" -eq 4 ]]; then
            rc=0
            gh_file_state "$name" "$ref" plugin.json || rc=$?
            if [[ "$rc" -eq 0 ]]; then
                fr_err "discovery: $FR_ORG/$name has plugin.json but no .claude-plugin/plugin.json — not surveyed"
                continue
            fi
            [[ "$rc" -eq 4 ]] && continue
        fi
        case "$rc" in
            0) found+=("$name") ;;
            *) fr_err "discovery: cannot read $FR_ORG/$name"; return 1 ;;
        esac
    done <<< "$rows"
    [[ "${#found[@]}" -gt 0 ]] || { fr_err "discovery: no repo in $FR_ORG carries .claude-plugin/plugin.json"; return 1; }
    printf '%s\n' "${found[@]}" | sort -u
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
# Sourced (tests/fleet-release.sh exercises the host callbacks against a stub
# `gh`): define the functions, dispatch nothing.
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0
[[ $# -ge 1 ]] || usage
CMD="$1"
shift
case "$CMD" in -h|--help) usage 0 ;; esac
REPOS_INLINE=""
REPOS_FILE=""
PLAN=""
CONTINUE=""
FR_WORKDIR=""
# shellcheck disable=SC2034  # FR_BASE_DIR is read by the sourced engine
while [[ $# -gt 0 ]]; do
    case "$1" in
        --workdir)    FR_WORKDIR="${2:?}"; shift 2 ;;
        --repos)      REPOS_INLINE="${2:?}"; shift 2 ;;
        --repos-file) REPOS_FILE="${2:?}"; shift 2 ;;
        --org)        FR_ORG="${2:?}"; shift 2 ;;
        --plan)       PLAN="${2:?}"; shift 2 ;;
        --base-dir)   FR_BASE_DIR="${2:?}"; shift 2 ;;
        --continue)   CONTINUE="--continue"; shift ;;
        -h|--help)    usage 0 ;;
        *)            fr_err "unknown option: $1"; usage ;;
    esac
done
if [[ "$CMD" == repos ]]; then
    # The fleet a survey without --repos reads, one repo per line.
    host_discover_repos "$SCRIPT_DIR/fleet-exclude-github.txt"
    exit $?
fi
[[ -n "$FR_WORKDIR" ]] || { fr_err "--workdir is required"; usage; }
mkdir -p "$FR_WORKDIR"
PLAN="${PLAN:-$FR_WORKDIR/plan.jsonl}"

case "$CMD" in
    survey)
        fr_preflight survey gh
        REPOS=$(fr_repos_from "$REPOS_INLINE" "$REPOS_FILE" "$SCRIPT_DIR/fleet-exclude-github.txt") \
            || fr_die "fleet discovery failed (see above); --repos/--repos-file survey a named subset"
        [[ -n "$REPOS" ]] || fr_die "no repos to survey"
        # A full discovery is the whole fleet: drop the rows of an earlier
        # survey so a repo excluded since then cannot reach the plan. A survey
        # of named repos (--repos/--repos-file) replaces only their rows.
        if [[ -z "$REPOS_INLINE" && -z "$REPOS_FILE" ]]; then
            rm -f "$FR_WORKDIR/survey.jsonl" "$FR_WORKDIR/.seen-resolved"
        fi
        # shellcheck disable=SC2086  # word splitting is the point
        fr_survey $REPOS
        ;;
    manifest)
        fr_resolve_self_login
        fr_preflight manifest gh
        fr_manifest
        ;;
    bump)
        fr_resolve_self_login
        fr_preflight bump gh
        fr_bump "$PLAN"
        ;;
    finish)
        fr_resolve_self_login
        fr_preflight finish gh
        fr_finish "$PLAN" "$CONTINUE"
        ;;
    *)
        fr_err "unknown subcommand: $CMD"
        usage
        ;;
esac

# Prints a report's verdict, "approve" or "request-changes"; prints nothing if it has none or contradicts itself.
# Only lines that begin with the verdict count, so a mention of an earlier round's verdict is ignored.
_gencrclaude_verdict() {
  emulate -L zsh
  local found
  found="$(LC_ALL=C sed -E -e 's/[*_`#]//g' -e 's/^[[:space:]>-]+//' "$1" |
    LC_ALL=C grep -Eio '^((final |overall )?verdict:?[[:space:]]*(✅|❌)?|✅|❌)[[:space:]]*(approve|request changes)' |
    LC_ALL=C grep -Eio '(approve|request changes)$' | LC_ALL=C tr 'A-Z ' 'a-z-' | sort -u)"
  [[ "$found" == (approve|request-changes) ]] && print -r -- "$found"
  return 0
}

# Prints the brief part of a report (standard input): its Synopsis section, or its Summary if it has no Synopsis.
_gencrclaude_synopsis() {
  LC_ALL=C awk '
    /^```/ { fenced = !fenced }
    !fenced && /^#+ / {
      match($0, /^#+/); level = RLENGTH
      name = tolower($0); gsub(/[^a-z]/, "", name)
      if (section == "" || level <= depth) {
        section = (name == "synopsis" || name == "summary") ? name : ""
        depth = level
        if (section != "") next
      }
    }
    section != "" { text[section] = text[section] $0 "\n" }
    END { printf "%s", (text["synopsis"] ~ /[^ \t\n]/) ? text["synopsis"] : text["summary"] }
  '
}

# Offers to submit a finished gencrclaude report as a review of the open pull request of the current branch: Approve or
# Request changes, following the report's verdict, with the synopsis on top and the full report collapsed below it.
# Usage: _gencrclaude_post_report <report> <branch> <reviewed-commit>
# Returns 1 only when a confirmed review fails; anything that cannot be posted is explained and skipped.
_gencrclaude_post_report() {
  emulate -L zsh
  local report="$1" branch="$2" commit="$3"

  if [[ ! -s "$report" ]]; then
    echo "No report at $report; nothing to post."
    return 0
  fi
  echo "Report: $report"

  if ! command -v gh >/dev/null 2>&1; then
    echo "GitHub CLI (gh) not found; the report was not posted."
    return 0
  fi
  if [[ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" != "$branch" ]]; then
    echo "The checked-out branch is no longer $branch; the report was not posted."
    return 0
  fi

  local pr
  if ! pr="$(gh pr view --json number,state,headRefOid,url,author --jq '[.number, .state, .headRefOid, .url, .author.login] | join(" ")')"; then
    echo "Could not find a pull request for $branch; the report was not posted."
    return 0
  fi
  local number state head url author
  read -r number state head url author <<< "$pr"
  if [[ "$state" != OPEN ]]; then
    echo "PR #$number is not open; the report was not posted."
    return 0
  fi

  # Break @names with a zero-width space so the report never notifies a GitHub user, and show HTML comments as text.
  local text synopsis
  text="$(LC_ALL=C sed -e $'s/@\\([A-Za-z0-9-]\\)/@\xe2\x80\x8b\\1/g' -e 's/<!--/\&lt;!--/g' "$report")" || return 1
  synopsis="$(print -r -- "$text" | _gencrclaude_synopsis)"

  local verdict event label
  verdict="$(_gencrclaude_verdict "$report")"
  case "$verdict" in
    approve) event=approve label="✅ APPROVE" ;;
    request-changes) event=request-changes label="❌ REQUEST CHANGES" ;;
    *) event=comment label="none found" ;;
  esac

  local intro="**Claude code review** of commit ${commit}

**Verdict:** ${label}"
  [[ -z "$synopsis" ]] || intro+="

${synopsis}"
  local body="${intro}

<details>
<summary>Full report: ${report:t}</summary>

${text}

</details>"

  # GitHub rejects reviews over 65536 characters. Never post a cut-off report: submit the synopsis alone.
  local too_long=""
  if (( ${#body} > 65000 )); then
    too_long=1
    body="${intro}

The full report is too long for a GitHub review."
    if (( ${#body} > 65000 )); then
      echo "The report is too long for a GitHub review. Drag the file into the PR to attach it: $url"
      return 0
    fi
  fi

  echo
  print -r -- "$intro"
  echo
  if [[ "$event" == comment ]]; then
    echo "Note: the report has no clear verdict, so this can only be a comment."
  elif [[ -n "$author" && "$author" == "$(gh api user --jq .login 2>/dev/null)" ]]; then
    echo "Note: GitHub does not let you approve or request changes on your own PR, so this can only be a comment."
    event=comment
  fi
  if [[ "$head" != "$commit" ]]; then
    echo "Note: the review covered ${commit[1,7]}, but PR #$number is at ${head[1,7]}."
    if [[ "$event" == approve ]]; then
      echo "Commits that were not reviewed are never approved, so this can only be a comment."
      event=comment
    fi
  fi
  [[ -z "$too_long" ]] || echo "Note: the full report is too long for a GitHub review; only the synopsis is submitted."

  # Ask until the answer is valid; at a terminal only Ctrl+C leaves the prompt without one (Ctrl+D asks again).
  # Input that is not a terminal can run out, and then nothing is posted.
  local answer question="Submit this review to PR #$number ($url) as ${(U)event/-/ }? [Y/N"
  [[ "$event" == comment ]] || question+=", C = comment only"
  question+="] "
  while true; do
    answer=""
    print -rn -- "$question"
    if ! read -r answer && [[ -z "$answer" ]]; then
      echo
      [[ -t 0 ]] && continue
      echo "Not posted."
      return 0
    fi
    case "$answer" in
      y|Y) break ;;
      n|N) echo "Not posted."; return 0 ;;
      c|C) [[ "$event" == comment ]] || { event=comment; break; } ;;
    esac
  done

  if ! print -r -- "$body" | gh pr review "$url" "--$event" --body-file -; then
    echo "Error: the review could not be submitted to $url"
    return 1
  fi
  [[ -z "$too_long" ]] || echo "Drag the full report into the PR to attach it: $report"
  return 0
}


gencrclaude() {
  if [ -z "$1" ]; then
    echo "Usage: gencrclaude <dev-username>"
    return 1
  fi

  local dev="$1"
  if [[ "$dev" == *[^A-Za-z0-9._-]* ]]; then
    echo "Error: dev-username may contain only letters, numbers, dots, underscores, and hyphens"
    return 1
  fi

  local raw_branch
  raw_branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" || true

  if [ -z "$raw_branch" ]; then
    echo "Error: not in a git repo"
    return 1
  fi

  local timestamp
  timestamp=$(date +"%Y%m%d-%H%M%S")

  # sanitized name used only for output file path — never pass to git commands
  local safe_branch="${raw_branch//\//-}"
  safe_branch="${safe_branch// /-}"

  local base_branch="${CODEREVIEW_BASE_BRANCH:-staging}"

  mkdir -p "$HOME/Documents/CodeReview/$dev"

  # the same path the prompt gives Claude, and the commit it reviews
  local report="$HOME/Documents/CodeReview/$dev/code-review-${dev}-${safe_branch}-${timestamp}.md"
  local commit
  commit="$(git rev-parse HEAD)"

  local prompt
  prompt="$(cat <<EOF
NO PROMPT STORMS!
- Confirm back to me that you acknowledge: no prompt storms.
- DO NOT USE \`"\$(...)"\` subshells and \`cd … &&\`
- USE \`git -C\` instead of \`cd\`
- DO NOT USE compound Bash
- DO NOT PROMPT TO MAKE PYTHON FILES TO RUN COMMANDS!
- NEVER PROMPT THE USER FOR ANYTHING!! JUST REVIEW THE CODE!
- DO NOT ALLOW AGENTS TO PROMPT THE USER!
- USE THE READ TOOL TO REVIEW THE CODE!!!

New task:
- Clear todos, tasks, and planning.
- Perform a code review using ~/.claude/CODE_REVIEW.md.
- Write a new report to:
  ~/Documents/CodeReview/${dev}/code-review-${dev}-${safe_branch}-${timestamp}.md
- Previous reviews may exist at:
  ~/Documents/CodeReview/${dev}/code-review-${dev}-${safe_branch}-*.md
- Do not update existing reports.

Git branch information:
- The actual Git branch is: ${raw_branch}
- Use HEAD for Git commands; never use the sanitized branch name.
- The base ref is: origin/${base_branch}
- Use the remote-tracking base ref, not a local branch, to avoid a stale merge-base.
- The sanitized branch name (${safe_branch}) is only for the report filename.

Hard test rule:
- If any code change lacks new or updated tests, report it as a 🔴 BLOCKER (B-*), never Low or Medium.
- In that case, the final verdict must be: ❌ REQUEST CHANGES.

Strict scope rule:
- Review only files touched by non-merge commits made directly on this branch's first-parent history.
- Do not review files brought in through merge commits, such as merges from staging or other branches.
- Get the file list with:

  git log --first-parent --no-merges \$(git merge-base 'origin/${base_branch}' HEAD)..HEAD --pretty=format: --name-only | sort -u | grep -v '^\$'

- If the file list looks unexpectedly large, verify the commits with:

  git log --oneline --first-parent --no-merges 'origin/${base_branch}'..HEAD

Output format rule:
- DO NOT USE MARKDOWN TABLES or box-drawing tables anywhere: not in the report file, and not in your chat replies or summaries.
- Report findings as bullet lists. Reports get pasted into GitHub comments, which are too narrow to show tables well.
- Start each finding with its ID and a short title, then put details in nested bullets, for example:
  - **B-1 Cycle test passes even with the fix undone**
    - File: path/to/file.ts:42
    - Problem: ...
    - Fix: ...
- Use the same bullet format for comparisons such as prior findings vs. how they were fixed.

Pull request review rule:
- The top of the report is used to submit the GitHub review. Right after the title, write exactly one of these lines:
  - **Verdict:** ✅ APPROVE
  - **Verdict:** ❌ REQUEST CHANGES
- Then write a "## Synopsis" section: at most 5 short bullets that a PR author can read on their own. Cover what decided the verdict, each open blocker by ID, and any condition on the approval.
- If the verdict is repeated later in the report, it must be the same.
EOF
)"

  claude "$prompt"
  local claude_status=$?

  _gencrclaude_post_report "$report" "$raw_branch" "$commit" || return 1
  return $claude_status
}

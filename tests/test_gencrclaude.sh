#!/usr/bin/env bash
# Regression tests for gencrclaude (dotfiles/zsh/codereview.zsh): the preserved original Claude-only review workflow.
# It must stay independent of the new engine: it launches Claude with the original prompt and old report format, never
# Codex and never bin/gencr. Mock claude/codex CLIs and a tripwire bin/gencr; no network.
# Usage: bash tests/test_gencrclaude.sh
# shellcheck disable=SC2016,SC2034  # deferred eval checks

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(cd -P "$(mktemp -d)" && pwd)/gencrclaude tests"
mkdir -p "$WORK"
trap 'rm -rf "$(dirname "$WORK")"' EXIT

PASS=0 FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
not_ok() { FAIL=$((FAIL + 1)); echo "not ok - $1"; [ -z "$2" ] || printf '%s\n' "$2" | sed 's/^/    # /'; }
check() { local desc="$1"; shift; if "$@"; then ok "$desc"; else not_ok "$desc"; fi; }
contains() { printf '%s' "$1" | grep -qF -- "$2"; }

if ! command -v zsh >/dev/null 2>&1; then
  not_ok "zsh is required for the gencrclaude tests"
  echo; echo "$PASS passed, $FAIL failed"; exit 1
fi

# A copy of the repository whose bin/gencr is a tripwire: gencrclaude must never run it.
TREE="$WORK/tree"
mkdir -p "$TREE/bin"
cp -R "$REPO/dotfiles" "$TREE/"
printf '#!/bin/sh\necho "bin/gencr was run" >> "$MOCK_OUT/tripwire"\n' > "$TREE/bin/gencr"
chmod +x "$TREE/bin/gencr"

export HOME="$WORK/home"
mkdir -p "$HOME"
MOCK_BIN="$WORK/mock bin"
export MOCK_OUT="$WORK/mock out"
mkdir -p "$MOCK_BIN"
cat > "$MOCK_BIN/claude" <<'EOF'
#!/bin/sh
n=$(( $(cat "$MOCK_OUT/claude-count" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$MOCK_OUT/claude-count"
printf '%s' "$#" > "$MOCK_OUT/claude-argc"
printf '%s' "$1" > "$MOCK_OUT/claude-prompt"
[ -z "$MOCK_REPORT" ] || cp "$MOCK_REPORT" "$HOME/Documents/CodeReview/swalker/code-review-swalker-feature-login-fix-20261025-120000.md"
[ -z "$MOCK_SWITCH" ] || git checkout -q -b "$MOCK_SWITCH"
exit "${MOCK_CLAUDE_STATUS:-0}"
EOF
# gh: `pr view` prints $MOCK_PR (fails when empty); `pr review` records its arguments and body; `api user` prints $MOCK_LOGIN.
cat > "$MOCK_BIN/gh" <<'EOF'
#!/bin/sh
echo "$*" >> "$MOCK_OUT/gh-calls"
case "$1 $2" in
  "pr view") [ -n "$MOCK_PR" ] || { echo "no pull requests found" >&2; exit 1; }; echo "$MOCK_PR" ;;
  "pr review") cat > "$MOCK_OUT/gh-body"; exit "${MOCK_REVIEW_STATUS:-0}" ;;
  "api user") echo "${MOCK_LOGIN:-reviewer}" ;;
  *) exit 2 ;;
esac
EOF
printf '#!/bin/sh\necho "codex was run" >> "$MOCK_OUT/tripwire"\n' > "$MOCK_BIN/codex"
printf '#!/bin/sh\necho "gencr on PATH was run" >> "$MOCK_OUT/tripwire"\n' > "$MOCK_BIN/gencr"
cat > "$MOCK_BIN/date" <<'EOF'
#!/bin/sh
if [ "$1" = "+%Y%m%d-%H%M%S" ]; then echo "20261025-120000"; else exec /bin/date "$@"; fi
EOF
chmod +x "$MOCK_BIN/claude" "$MOCK_BIN/codex" "$MOCK_BIN/gencr" "$MOCK_BIN/date" "$MOCK_BIN/gh"
export PATH="$MOCK_BIN:$PATH"
unset CODEREVIEW_BASE_BRANCH

TARGET="$WORK/target"
git init -q "$TARGET"
git -C "$TARGET" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m base
git -C "$TARGET" checkout -q -b feature/login-fix
NOT_GIT="$WORK/not a repo"
mkdir -p "$NOT_GIT"

reset_mocks() { rm -rf "$MOCK_OUT"; mkdir -p "$MOCK_OUT"; }
# run_fn FILE DIR ARGS... — sources FILE in a clean zsh and runs gencrclaude from DIR; sets STATUS and OUT.
run_fn() {
  local file="$1" dir="$2"
  shift 2
  OUT="$(cd "$dir" && zsh -fc 'source "$1"; shift; gencrclaude "$@"' zsh "$file" "$@" 2>&1)"
  STATUS=$?
}
calls() { cat "$MOCK_OUT/claude-count" 2>/dev/null || echo 0; }

# The preserved original function (main 2b045f7, renamed), run under the same mocks, is the reference.
reset_mocks
run_fn "$REPO/tests/fixtures/gencrclaude.original.zsh" "$TARGET" swalker
cp "$MOCK_OUT/claude-prompt" "$WORK/original.prompt"
check "the reference run of the original function launched Claude once" eval '[ "$STATUS" -eq 0 ] && [ "$(calls)" -eq 1 ]'

reset_mocks
run_fn "$TREE/dotfiles/zsh/codereview.zsh" "$TARGET" swalker
check "gencrclaude launches Claude exactly once, with one argument (the prompt)" \
  eval '[ "$STATUS" -eq 0 ] && [ "$(calls)" -eq 1 ] && [ "$(cat "$MOCK_OUT/claude-argc")" = 1 ]'
check "gencrclaude sends exactly the original prompt" cmp -s "$MOCK_OUT/claude-prompt" "$WORK/original.prompt"
prompt="$(cat "$MOCK_OUT/claude-prompt")"
check "the prompt is the original workflow's (old report path and checklist, no new-engine contract)" \
  eval 'contains "$prompt" "NO PROMPT STORMS!" && contains "$prompt" "Perform a code review using ~/.claude/CODE_REVIEW.md." &&
        contains "$prompt" "~/Documents/CodeReview/swalker/code-review-swalker-feature-login-fix-20261025-120000.md" &&
        contains "$prompt" "The base ref is: origin/staging" && ! contains "$prompt" "## Review notes" &&
        ! contains "$prompt" "_codereview_gencr" && ! contains "$prompt" "bin/gencr"'
check "gencrclaude never runs Codex, bin/gencr or a gencr on PATH" eval '[ ! -e "$MOCK_OUT/tripwire" ]'
check "gencrclaude creates the developer's report directory, as before" eval '[ -d "$HOME/Documents/CodeReview/swalker" ]'

reset_mocks
CODEREVIEW_BASE_BRANCH=main run_fn "$TREE/dotfiles/zsh/codereview.zsh" "$TARGET" swalker
check "CODEREVIEW_BASE_BRANCH still selects the base ref" grep -qF "The base ref is: origin/main" "$MOCK_OUT/claude-prompt"

reset_mocks
run_fn "$TREE/dotfiles/zsh/codereview.zsh" "$TARGET"
check "without a dev-username: the original usage message, exit 1, no Claude" \
  eval '[ "$STATUS" -eq 1 ] && [ "$OUT" = "Usage: gencrclaude <dev-username>" ] && [ "$(calls)" -eq 0 ]'
run_fn "$TREE/dotfiles/zsh/codereview.zsh" "$TARGET" "bad/name"
check "an invalid dev-username is rejected as before, exit 1, no Claude" \
  eval '[ "$STATUS" -eq 1 ] && contains "$OUT" "dev-username may contain only letters, numbers, dots, underscores, and hyphens" && [ "$(calls)" -eq 0 ]'
run_fn "$TREE/dotfiles/zsh/codereview.zsh" "$NOT_GIT" swalker
check "outside a git repository: the original error, exit 1, no Claude" \
  eval '[ "$STATUS" -eq 1 ] && [ "$OUT" = "Error: not in a git repo" ] && [ "$(calls)" -eq 0 ]'
# Submitting the report as a pull request review after Claude exits.
URL="https://github.com/o/r/pull/7"
HEAD_SHA="$(git -C "$TARGET" rev-parse HEAD)"
SAVED="$HOME/Documents/CodeReview/swalker/code-review-swalker-feature-login-fix-20261025-120000.md"
REPORT="$WORK/report.md"
printf '%s\n' '# Review' '- **Verdict:** ❌ REQUEST CHANGES' '- Prior verdict: ✅ APPROVE' '## Synopsis' '- One blocker for @someone' \
  '## Findings' '- **B-1** `@Injectable` by @someone, 100% \n $HOME' '<!-- hidden -->' > "$REPORT"
# post ANSWER [VAR=value ...] — a full run whose Claude writes $REPORT, on an open PR unless overridden.
post() {
  local answer="$1"
  shift
  reset_mocks
  rm -f "$SAVED"
  OUT="$(cd "$TARGET" && printf '%s' "$answer" | env MOCK_REPORT="$REPORT" MOCK_PR="7 OPEN $HEAD_SHA $URL author" "$@" \
    zsh -fc 'source "$1"; gencrclaude swalker' zsh "$TREE/dotfiles/zsh/codereview.zsh" 2>&1)"
  STATUS=$?
}
posted() { [ -e "$MOCK_OUT/gh-body" ]; }

post $'y\n'
submitted_as() { grep -qxF "pr review $URL --$1 --body-file -" "$MOCK_OUT/gh-calls"; }
check "y submits the report's verdict, Request changes, to the branch's open PR" \
  eval '[ "$STATUS" -eq 0 ] && posted && submitted_as request-changes'
body="$(cat "$MOCK_OUT/gh-body" 2>/dev/null)"
check "the review names the commit and file and collapses the report" \
  eval 'contains "$body" "$HEAD_SHA" && contains "$body" "<summary>Full report: $(basename "$SAVED")</summary>" && contains "$body" "</details>"'
ZW=$'\xe2\x80\x8b'
check "the review keeps the text literal, without live mentions or HTML comments" \
  eval 'contains "$body" "\`@${ZW}Injectable\` by @${ZW}someone, 100% \\n \$HOME" && contains "$body" "&lt;!-- hidden" && ! contains "$body" "<!--"'
check "the verdict and synopsis come before the collapsed report, and are shown before asking" \
  eval 'contains "${body%%<details>*}" "**Verdict:** ❌ REQUEST CHANGES" && contains "${body%%<details>*}" "One blocker for @${ZW}someone" &&
        ! contains "${body%%<details>*}" "B-1" && contains "${OUT%%Submit this review*}" "One blocker"'
check "the saved report is unchanged" cmp -s "$REPORT" "$SAVED"
check "no staleness note when the PR is at the reviewed commit" eval '! contains "$OUT" "Note: the review covered"'

asked() { printf '%s' "$OUT" | grep -oF "Submit this review to PR" | wc -l | tr -d ' '; }
for answer in $'n\n' $'N\n' ''; do
  post "$answer"
  check "answer $(printf '%q' "$answer") does not post and is asked once" \
    eval '[ "$STATUS" -eq 0 ] && ! posted && [ "$(asked)" -eq 1 ] && contains "$OUT" "Not posted."'
done
post $'Y\n'
check "Y submits like y" eval '[ "$STATUS" -eq 0 ] && submitted_as request-changes && [ "$(asked)" -eq 1 ]'
for answer in '' yikes yes no x; do
  post "$answer"$'\ny\n'
  check "invalid answer '$answer' asks again, then y submits" \
    eval '[ "$STATUS" -eq 0 ] && submitted_as request-changes && [ "$(asked)" -eq 2 ] && ! contains "$OUT" "Not posted."'
done
post $'\nmaybe\nn\n'
check "the prompt repeats until n, which does not post" \
  eval '[ "$STATUS" -eq 0 ] && ! posted && [ "$(asked)" -eq 3 ] && contains "$OUT" "Not posted."'
post $'c\nn\n' MOCK_LOGIN=author
check "c is invalid when the review can only be a comment" eval '! posted && [ "$(asked)" -eq 2 ] && contains "$OUT" "as COMMENT? [Y/N] "'
post $'y\n' MOCK_REPORT=
check "no report: nothing is posted and gh is never run" \
  eval '[ "$STATUS" -eq 0 ] && [ ! -e "$MOCK_OUT/gh-calls" ] && contains "$OUT" "nothing to post"'
post $'y\n' MOCK_PR=
check "no pull request: skipped with a message" eval '[ "$STATUS" -eq 0 ] && ! posted && contains "$OUT" "Could not find a pull request"'
post $'y\n' MOCK_PR="7 MERGED $HEAD_SHA $URL author"
check "a merged PR is skipped" eval '[ "$STATUS" -eq 0 ] && ! posted && contains "$OUT" "is not open"'
post $'n\n' MOCK_PR="7 OPEN 0123456789abcdef $URL author"
check "a PR at another commit is pointed out before asking" eval 'contains "$OUT" "but PR #7 is at 0123456"'
post $'y\n' MOCK_REVIEW_STATUS=1
check "a failed post is an error" eval '[ "$STATUS" -eq 1 ] && contains "$OUT" "could not be submitted"'
post $'n\n' MOCK_CLAUDE_STATUS=3
check "Claude's exit status is kept" eval '[ "$STATUS" -eq 3 ]'
BIG="$WORK/big.md"
head -c 65500 /dev/zero | tr '\0' x > "$BIG"
post $'y\n' MOCK_REPORT="$BIG"
check "an oversized report without a synopsis is submitted as a comment that says so, never cut off" \
  eval '[ "$STATUS" -eq 0 ] && submitted_as comment && grep -q "too long" "$MOCK_OUT/gh-body" && ! grep -q xxxx "$MOCK_OUT/gh-body" && contains "$OUT" "$SAVED"'
cat "$REPORT" "$BIG" > "$WORK/big-verdict.md"
post $'y\n' MOCK_REPORT="$WORK/big-verdict.md"
check "an oversized report still submits its verdict and synopsis" \
  eval 'submitted_as request-changes && grep -q "One blocker" "$MOCK_OUT/gh-body" && ! grep -q "<details>" "$MOCK_OUT/gh-body"'

OK="$WORK/approve.md"
printf '%s\n' '# Review' '- **Verdict: ✅ APPROVE**, conditional on CI' '- Prior review: round 1, ❌ REQUEST CHANGES' \
  '## Summary' 'All good.' '### Detail' 'More.' '## Final verdict' '✅ **APPROVE**' > "$OK"
post $'y\n' MOCK_REPORT="$OK"
check "an approving report is submitted as Approve; an earlier round's verdict is ignored" eval 'submitted_as approve'
body="$(cat "$MOCK_OUT/gh-body" 2>/dev/null)"
check "without a Synopsis the whole Summary section is used" \
  eval 'contains "${body%%<details>*}" "All good." && contains "${body%%<details>*}" "More." && ! contains "${body%%<details>*}" "Final verdict"'
post $'c\n' MOCK_REPORT="$OK"
check "c submits an approving report as a comment" eval 'submitted_as comment'
post $'y\n' MOCK_REPORT="$OK" MOCK_PR="7 OPEN 0123456789abcdef $URL author"
check "commits that were not reviewed are never approved" eval 'submitted_as comment && contains "$OUT" "never approved"'
post $'y\n' MOCK_PR="7 OPEN 0123456789abcdef $URL author"
check "changes can still be requested when the PR has moved on" eval 'submitted_as request-changes'
post $'y\n' MOCK_LOGIN=author
check "your own PR only gets a comment" eval 'submitted_as comment && contains "$OUT" "your own PR"'
printf '%s\n' '- **Verdict:** ✅ APPROVE' '## Final verdict' '❌ REQUEST CHANGES' > "$WORK/mixed.md"
post $'y\n' MOCK_REPORT="$WORK/mixed.md"
check "contradicting verdicts only get a comment" eval 'submitted_as comment && contains "$OUT" "no clear verdict"'

post $'y\n' MOCK_SWITCH=other
check "a branch switched during the session is never posted to" eval '! posted && contains "$OUT" "no longer feature/login-fix"'
git -C "$TARGET" checkout -q feature/login-fix

check "no run ever touched Codex or bin/gencr" eval '[ ! -e "$MOCK_OUT/tripwire" ]'

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

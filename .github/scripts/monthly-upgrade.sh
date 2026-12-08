#!/usr/bin/env bash
# Monthly dependency upgrade, run by .github/workflows/monthly-upgrade.yml on a fresh
# branch created from the base branch (testing). Three Claude sessions, each starting
# with a fresh context, with scripted checks after each step that changes code:
#
#   0. The base branch must pass its checks first, or nothing is attempted.
#   1. Upgrade: Claude upgrades the dependencies (.github/upgrade/playbook.md). → checks
#   2. Review and improve: a new session reviews step 1 and fixes what it finds
#      (.github/upgrade/review.md).                                            → checks
#   3. Final check: a third, read-only session checks the result with fresh eyes,
#      above all step 2's changes, and approves or rejects it
#      (.github/upgrade/final-check.md).
#
# This script has no GitHub token and never pushes. It commits to the current branch and
# writes the outcome to .upgrade/outcome for publish-upgrade.sh:
#   ready            checks pass and the final check approves: publish pushes to testing
#   needs_attention  anything else once step 1 changed something (reason in
#                    .upgrade/attention.md): publish pushes the bot branch only
#   no_changes       nothing to upgrade
#   baseline_red     the base branch already fails its checks, so nothing was attempted
#   error            the run itself failed (see .upgrade/error.txt)
set -uo pipefail

BASE_BRANCH="${BASE_BRANCH:-testing}"
OUT=.upgrade
CLAUDE_CMD="${CLAUDE_CMD:-npx -y @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION:?}}"
CLAUDE_MODEL="${CLAUDE_MODEL:-claude-opus-5-5}"
read -ra CLAUDE_ARGV <<< "$CLAUDE_CMD"
export DISABLE_AUTOUPDATER=1

# Unset empty credentials: an empty ANTHROPIC_API_KEY would still take precedence over
# CLAUDE_CODE_OAUTH_TOKEN.
[ -n "${ANTHROPIC_API_KEY:-}" ] || unset ANTHROPIC_API_KEY
[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || unset CLAUDE_CODE_OAUTH_TOKEN

# Files only people may change: the checks, the security and error-reporting setup (image
# hosts, routing, what goes to Sentry), and the agents' own configuration (a session could
# otherwise loosen the next session's permissions).
PROTECTED='^(\.github/|tests/|playwright\.config\.ts$|vite\.config\.mjs$|\.nvmrc$|next\.config\.js$|proxy\.ts$|instrumentation\.ts$|sentry\.(client|server|edge)\.config\.js$|sentry\.properties$|\.claude/|\.gemini/|CLAUDE\.md$|GEMINI\.md$|AGENTS\.md$)'

# Steps 1 and 2: file tools, npm, read-only git. No commit/push, no curl, no arbitrary shell.
EDIT_TOOLS=(
  Read Edit Write Glob Grep WebFetch WebSearch
  "Bash(npm outdated:*)" "Bash(npm ls:*)" "Bash(npm view:*)" "Bash(npm explain:*)"
  "Bash(npm install:*)" "Bash(npm uninstall:*)" "Bash(npm ci:*)" "Bash(npm audit:*)"
  "Bash(npm run:*)" "Bash(npm test:*)" "Bash(npx tsc:*)" "Bash(npx next typegen:*)"
  "Bash(npx playwright test:*)"
  "Bash(git diff:*)" "Bash(git status:*)" "Bash(git log:*)" "Bash(git show:*)"
  "Bash(ls:*)" "Bash(cat:*)" "Bash(head:*)" "Bash(tail:*)" "Bash(grep:*)" "Bash(mkdir:*)"
)
# Step 3 only reads.
READ_TOOLS=(
  Read Glob Grep WebFetch WebSearch
  "Bash(npm outdated:*)" "Bash(npm ls:*)" "Bash(npm view:*)" "Bash(npm explain:*)"
  "Bash(git diff:*)" "Bash(git status:*)" "Bash(git log:*)" "Bash(git show:*)"
  "Bash(ls:*)" "Bash(cat:*)" "Bash(head:*)" "Bash(tail:*)" "Bash(grep:*)"
)
NEVER_TOOLS=(
  "Bash(git commit:*)" "Bash(git push:*)" "Bash(git checkout:*)" "Bash(git switch:*)"
  "Bash(git reset:*)" "Bash(git rebase:*)"
)

mkdir -p "$OUT"
echo error > "$OUT/outcome"

finish() {
  echo "$1" > "$OUT/outcome"
  echo "Outcome: $1"
  exit 0
}

fail() {
  echo "$1" > "$OUT/error.txt"
  echo "::error::$1"
  finish error
}

needs_attention() {
  echo "$1" > "$OUT/attention.md"
  echo "::warning::$1"
  finish needs_attention
}

changed_files() {
  { git diff --name-only "origin/$BASE_BRANCH"; git ls-files --others --exclude-standard; } | sort -u
}

guard_rails() {
  local protected
  protected=$(changed_files | grep -E "$PROTECTED" || true)
  if [ -n "$protected" ]; then
    echo "Protected files were changed (only people may change these):"
    echo "$protected"
    return 1
  fi
  git show "origin/$BASE_BRANCH:package.json" > "$OUT/base-package.json"
  node -e '
    const before = JSON.stringify(require(process.argv[1]).scripts);
    const after = JSON.stringify(require(process.cwd() + "/package.json").scripts);
    if (before !== after) { console.log("The scripts in package.json were changed."); process.exit(1); }
  ' "$PWD/$OUT/base-package.json"
}

# Since Next.js 16.5, every `next dev` start rewrites its block in AGENTS.md (creating the
# file if needed) while the file differs from what the installed version wants. Both the
# sessions' and run_checks's end-to-end runs start `next dev`. These files are protected,
# so put them back instead of failing the run, and note it for people.
restore_agent_files() { # $1: who changed them, for the note
  local file note changed=()
  for file in AGENTS.md CLAUDE.md; do
    if git cat-file -e "origin/$BASE_BRANCH:$file" 2>/dev/null; then
      git diff --quiet "origin/$BASE_BRANCH" -- "$file" && continue
      git checkout -q "origin/$BASE_BRANCH" -- "$file"
    else
      [ -e "$file" ] || continue
      rm -f -- "$file"
    fi
    changed+=("$file")
  done
  [ "${#changed[@]}" -gt 0 ] || return 0
  note="- $1 changed ${changed[*]} (probably \`next dev\`); restored to \`$BASE_BRANCH\`'s version. If the new Next.js version changed its agent rules, update the file by hand."
  grep -qxF -- "$note" "$OUT/agent-files.md" 2>/dev/null || echo "$note" >> "$OUT/agent-files.md"
}

run_checks() { # $1: name. Full output goes to .upgrade/checks-<name>.log
  echo "::group::Checks ($1)"
  (
    set -e
    guard_rails
    npm ci
    npx playwright install chromium
    npm run check
    npm run test:e2e
  ) 2>&1 | tee "$OUT/checks-$1.log"
  local status=${PIPESTATUS[0]}
  # The end-to-end run's `next dev` may have rewritten AGENTS.md: that's the checks' doing,
  # so put it back before the guard rails run again and blame the step.
  restore_agent_files "The checks' own end-to-end run"
  echo "::endgroup::"
  [ "$status" -eq 0 ] && echo "passed" > "$OUT/checks-$1.status" || echo "failed" > "$OUT/checks-$1.status"
  return "$status"
}

checks_section() { # $1: name, $2: heading
  echo "## $2: $(cat "$OUT/checks-$1.status")"
  if [ "$(cat "$OUT/checks-$1.status")" = failed ]; then
    echo
    echo "Last 200 lines of output:"
    echo '```'
    tail -n 200 "$OUT/checks-$1.log"
    echo '```'
  fi
}

# Things a person should look at even when everything passes.
write_flags() {
  local config suppressions
  config=$(changed_files | grep -E '^(tsconfig\.json|eslint\.config\.mjs|postcss\.config\.js)$' || true)
  suppressions=$(git diff -U0 "origin/$BASE_BRANCH" -- '*.ts' '*.tsx' '*.js' '*.mjs' \
    | grep -E '^\+' | grep -E '@ts-ignore|@ts-expect-error|@ts-nocheck|eslint-disable|as any' || true)
  {
    if [ -n "$config" ]; then
      echo "- Config files changed: $(echo "$config" | tr '\n' ' ')"
    fi
    if [ -n "$suppressions" ]; then
      echo "- New suppressions in code:"
      echo '```'
      echo "$suppressions"
      echo '```'
    fi
    cat "$OUT/agent-files.md" 2>/dev/null
  } > "$OUT/flags.md"
}

diff_section() { # $1: heading, $2: from, $3: to (empty = working tree)
  echo "## $1 (package-lock.json left out)"
  echo '```diff'
  git diff "$2" ${3:+"$3"} -- . ':(exclude)package-lock.json'
  echo '```'
}

# One Claude session with a fresh context.
# $1: step name, $2: prompt file, $3: time limit, $4: budget in USD, $5: edit | read
# Writes .upgrade/claude-<name>.jsonl (transcript), .result.md (final answer), .cost
claude() {
  local tools
  if [ "$5" = edit ]; then tools=("${EDIT_TOOLS[@]}"); else tools=("${READ_TOOLS[@]}"); fi
  local never=("${NEVER_TOOLS[@]}")
  [ "$5" = read ] && never+=(Edit Write NotebookEdit)

  echo "::group::Claude: $1"
  # dontAsk: anything not on the allow-list is refused, nothing waits for approval.
  # --setting-sources user / --strict-mcp-config: ignore settings and MCP servers in the
  # repository, which an earlier session could have changed.
  timeout "$3" "${CLAUDE_ARGV[@]}" -p "$(cat "$2")" \
    --model "$CLAUDE_MODEL" \
    --permission-mode dontAsk \
    --setting-sources user \
    --strict-mcp-config \
    --max-budget-usd "$4" \
    --output-format stream-json --verbose \
    --disallowedTools "${never[@]}" \
    --allowedTools "${tools[@]}" \
    > "$OUT/claude-$1.jsonl" 2> "$OUT/claude-$1.stderr"
  local status=$?
  tail -c 2000 "$OUT/claude-$1.stderr"

  # The last "result" event has the final answer, whether it failed, and the estimated cost.
  if ! node -e '
    const fs = require("fs");
    const [file, prefix] = process.argv.slice(1);
    let result;
    for (const line of fs.readFileSync(file, "utf8").split("\n")) {
      try { const event = JSON.parse(line); if (event.type === "result") result = event; } catch {}
    }
    fs.writeFileSync(prefix + ".result.md", result?.result ?? "");
    fs.writeFileSync(prefix + ".cost", typeof result?.total_cost_usd === "number" ? result.total_cost_usd.toFixed(2) : "?");
    if (!result || result.is_error) process.exit(1);
  ' "$OUT/claude-$1.jsonl" "$OUT/claude-$1"; then
    [ "$status" -eq 0 ] && status=1
  fi
  echo "Claude ($1): exit $status, estimated cost \$$(cat "$OUT/claude-$1.cost")"
  echo "::endgroup::"
  return "$status"
}

commit() {
  git add -A
  git diff --cached --quiet && return 0
  git commit -q -m "$1" -m "Automated by .github/workflows/monthly-upgrade.yml (Claude Code)."
}

if [ -z "${ANTHROPIC_API_KEY:-}" ] && [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && [[ "$CLAUDE_CMD" == npx* ]]; then
  fail "No Claude credentials: add the repository secret ANTHROPIC_API_KEY (or CLAUDE_CODE_OAUTH_TOKEN)."
fi

# Claude Code keeps its configuration in a folder of its own, outside the repository (so
# it never ends up in the uploaded artifacts) and outside the runner's home.
CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$(mktemp -d)}"
export CLAUDE_CONFIG_DIR
# In headless mode Claude Code ignores an API key from the environment until it has been
# approved in its configuration (an interactive session would ask). Approve this one.
# A subscription token (CLAUDE_CODE_OAUTH_TOKEN) needs no approval.
if [ -n "${ANTHROPIC_API_KEY:-}" ]; then
  node -e '
    const fs = require("fs"), path = require("path");
    const file = path.join(process.env.CLAUDE_CONFIG_DIR, ".claude.json");
    let config = {};
    try { config = JSON.parse(fs.readFileSync(file, "utf8")); } catch {}
    const responses = config.customApiKeyResponses ?? {};
    const approved = new Set(responses.approved ?? []);
    approved.add(process.env.ANTHROPIC_API_KEY.slice(-20));
    config.customApiKeyResponses = { ...responses, approved: [...approved], rejected: responses.rejected ?? [] };
    fs.writeFileSync(file, JSON.stringify(config, null, 2), { mode: 0o600 });
  '
fi

git config user.name "jobs-upgrade-bot"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git rev-parse "origin/$BASE_BRANCH" > "$OUT/base-sha"
month=$(date -u +%Y-%m)

# Time limits: 75 + 45 + 20 minutes of Claude plus four check runs stay inside the
# workflow step's 170 minutes, so the issue still gets written.

# 0. The base branch must be green, otherwise failures can't be blamed on the upgrade.
run_checks baseline || finish baseline_red

# 1. Upgrade.
{
  cat .github/upgrade/playbook.md
  echo
  echo "## This run"
  echo "- Date: $(date -u +%Y-%m-%d)"
  echo "- Base branch: $BASE_BRANCH ($(cat "$OUT/base-sha"))"
  echo "- Node.js: $(node --version) (from .nvmrc)"
} > "$OUT/prompt-upgrade.md"

claude upgrade "$OUT/prompt-upgrade.md" 75m "${CLAUDE_BUDGET_UPGRADE_USD:-25}" edit
upgrade_status=$?
restore_agent_files "Step 1"
if [ -z "$(changed_files)" ]; then
  [ "$upgrade_status" -eq 0 ] || fail "Step 1 (upgrade) failed before changing anything: $(head -c 300 "$OUT/claude-upgrade.result.md")"
  finish no_changes
fi
commit "Upgrade dependencies ($month)"
git rev-parse HEAD > "$OUT/upgrade-sha"

run_checks upgrade
guard_rails > /dev/null || needs_attention "Step 1 (upgrade) changed files only people may change, so no further steps ran. See the checks below."
write_flags

# 2. Review and improve, in a new session.
{
  cat .github/upgrade/review.md
  echo
  echo "## The instructions step 1 followed"
  echo
  cat .github/upgrade/playbook.md
  echo
  echo "## Step 1's report"
  cat "$OUT/report.md" 2>/dev/null || echo "(Step 1 wrote no report.)"
  echo
  checks_section upgrade "Scripted checks after step 1"
  echo
  echo "## Flags"
  cat "$OUT/flags.md"
  echo
  diff_section "Step 1's changes against $BASE_BRANCH" "origin/$BASE_BRANCH"
} > "$OUT/prompt-review.md"

claude review "$OUT/prompt-review.md" 45m "${CLAUDE_BUDGET_REVIEW_USD:-15}" edit
restore_agent_files "Step 2"
commit "Review and improve the dependency upgrade ($month)"

run_checks review
guard_rails > /dev/null || needs_attention "Step 2 (review and improve) changed files only people may change, so the final check didn't run."
write_flags
[ "$(cat "$OUT/checks-review.status")" = passed ] \
  || needs_attention "The checks still fail after step 2 (review and improve), so the final check didn't run."

# 3. Final check, in a third session that can only read.
{
  cat .github/upgrade/final-check.md
  echo
  echo "## Report (step 1, updated by step 2)"
  cat "$OUT/report.md" 2>/dev/null || echo "(No report.)"
  echo
  echo "## Step 2's review notes"
  cat "$OUT/review.md" 2>/dev/null || echo "(Step 2 wrote no notes.)"
  echo
  echo "## Scripted checks"
  echo "- After step 1: $(cat "$OUT/checks-upgrade.status")"
  echo "- After step 2: $(cat "$OUT/checks-review.status")"
  echo
  echo "## Flags"
  cat "$OUT/flags.md"
  echo
  diff_section "Step 2's changes (on top of step 1)" "$(cat "$OUT/upgrade-sha")" HEAD
  echo
  diff_section "All changes against $BASE_BRANCH" "origin/$BASE_BRANCH" HEAD
} > "$OUT/prompt-final-check.md"

head_before=$(git rev-parse HEAD)
claude final-check "$OUT/prompt-final-check.md" 20m "${CLAUDE_BUDGET_CHECK_USD:-10}" read
check_status=$?

if [ "$(git rev-parse HEAD)" != "$head_before" ] || [ -n "$(git status --porcelain)" ]; then
  echo invalid > "$OUT/final-check.status"
  needs_attention "Step 3 (final check) changed files, which it must not do, so its verdict doesn't count."
fi
verdict=$(grep -oE 'VERDICT: (APPROVE|REJECT)' "$OUT/claude-final-check.result.md" | tail -n 1)
if [ "$check_status" -eq 0 ] && [ "$verdict" = "VERDICT: APPROVE" ]; then
  echo approve > "$OUT/final-check.status"
  finish ready
fi
echo reject > "$OUT/final-check.status"
needs_attention "Step 3 (final check) didn't approve the change${verdict:+ ($verdict)}. Its reasons are below."

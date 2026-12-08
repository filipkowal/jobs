#!/usr/bin/env bash
# Publishes the result of monthly-upgrade.sh: pushes when the outcome allows it and opens
# this month's issue. Runs with the workflow's GitHub token and runs no AI agents.
# It only ever pushes to the base branch (testing) and the run's own bot/ branch, never
# to main. Every run opens an issue, even when there was nothing to do, so a month
# without one means the workflow itself is broken.
set -uo pipefail

OUT=.upgrade
BASE_BRANCH="${BASE_BRANCH:-testing}"
DRY_RUN="${DRY_RUN:-false}"
case "$BASE_BRANCH" in
  main | master)
    echo "::error::Refusing to push an automated upgrade to $BASE_BRANCH."
    exit 1
    ;;
esac

outcome=$(cat "$OUT/outcome" 2>/dev/null || echo error)
branch=$(git rev-parse --abbrev-ref HEAD)
base_sha=$(cat "$OUT/base-sha" 2>/dev/null || git rev-parse "origin/$BASE_BRANCH")
server="${GITHUB_SERVER_URL:-https://github.com}"
repo="${GITHUB_REPOSITORY:-owner/repo}"
run_url="$server/$repo/actions/runs/${GITHUB_RUN_ID:-0}"
month=$(date -u +%Y-%m)
reason=$(cat "$OUT/attention.md" 2>/dev/null)

push() {
  git push -q "https://x-access-token:${GH_TOKEN}@github.com/${repo}.git" "$@"
}

if [ "$DRY_RUN" != true ]; then
  case "$outcome" in
    ready)
      push "HEAD:refs/heads/$branch"
      # Fast-forward only: if someone pushed to testing during the run, this is rejected.
      if ! push "HEAD:refs/heads/$BASE_BRANCH"; then
        outcome=needs_attention
        reason="Everything passed, but \`$BASE_BRANCH\` changed during the run, so the upgrade wasn't pushed there. Merge \`$branch\` into \`$BASE_BRANCH\` yourself and let the checks run again."
      fi
      ;;
    needs_attention)
      push "HEAD:refs/heads/$branch"
      ;;
  esac
fi

status_of() { # $1: file name in .upgrade
  cat "$OUT/$1" 2>/dev/null || echo "not run"
}

details() { # $1: summary, $2: file, $3: max characters
  [ -s "$2" ] || return 0
  echo
  echo "<details><summary>$1</summary>"
  echo
  head -c "${3:-15000}" "$2"
  echo
  echo
  echo "</details>"
}

cost() { # $1: step name
  [ -f "$OUT/claude-$1.cost" ] && echo "\$$(cat "$OUT/claude-$1.cost")"
}

case "$outcome" in
  ready)
    title="Dependency upgrade $month: ready to test on $BASE_BRANCH"
    status="✅ The upgrade passed all checks and the final check, and is pushed to \`$BASE_BRANCH\`."
    ;;
  needs_attention)
    title="Dependency upgrade $month: needs attention"
    status="⚠️ Nothing was pushed to \`$BASE_BRANCH\`. $reason The attempt is on the branch \`$branch\`."
    ;;
  no_changes)
    title="Dependency upgrade $month: nothing to upgrade"
    status="All dependencies are already on their latest compatible versions. Nothing was changed."
    ;;
  baseline_red)
    title="Dependency upgrade $month: $BASE_BRANCH is failing its checks"
    status="⚠️ \`$BASE_BRANCH\` already fails its checks, so no upgrade was attempted (failures couldn't be told apart from upgrade problems). Fix \`$BASE_BRANCH\`, then run the workflow again from the Actions tab."
    ;;
  *)
    title="Dependency upgrade $month: the run failed"
    status="❌ The workflow run failed. $(cat "$OUT/error.txt" 2>/dev/null)"
    ;;
esac

final_check=$(status_of final-check.status)
[ "$final_check" = approve ] && final_check=approved
[ "$final_check" = reject ] && final_check="rejected"
[ "$final_check" = invalid ] && final_check="invalid (it changed files)"

body="$OUT/issue.md"
{
  echo "$status"
  echo
  echo "[Run logs]($run_url) · [Changes]($server/$repo/compare/$base_sha...$branch) · Full reports and transcripts are in the run's artifacts."
  if [ "$outcome" = ready ]; then
    echo
    echo "### Before releasing"
    echo
    [ -n "${PREVIEW_URL:-}" ] && echo "Preview: $PREVIEW_URL" && echo
    echo "- [ ] Test the points under \"What to test on the preview\" below"
    echo "- [ ] Browse the job list in English, German and French: filters, paging, a job's own page"
    echo "- [ ] Compare two jobs and fill in the application form with a CV, but don't send it (the preview uses the live API)"
    echo "- [ ] Open the bookmark and \"Share & earn\" dialogs and check the email validation"
    echo "- [ ] Merge \`$BASE_BRANCH\` into \`main\`"
  fi
  echo
  echo "### Steps"
  echo
  echo "- Checks on \`$BASE_BRANCH\` before starting: $(status_of checks-baseline.status)"
  if [ -f "$OUT/claude-upgrade.cost" ]; then
    echo "- Step 1, upgrade ($(cost upgrade)): checks afterwards $(status_of checks-upgrade.status)"
  fi
  if [ -f "$OUT/claude-review.cost" ]; then
    echo "- Step 2, review and improve ($(cost review)): checks afterwards $(status_of checks-review.status)"
  fi
  if [ -f "$OUT/claude-final-check.cost" ]; then
    echo "- Step 3, final check ($(cost final-check)): $final_check"
  fi
  if [ "$outcome" != ready ]; then
    for name in review upgrade baseline; do
      if [ "$(status_of "checks-$name.status")" = failed ]; then
        echo
        echo "<details><summary>Why the checks failed ($name, last 60 lines)</summary>"
        echo
        echo '```'
        tail -n 60 "$OUT/checks-$name.log"
        echo '```'
        echo
        echo "</details>"
        break
      fi
    done
  fi
  if [ -s "$OUT/flags.md" ]; then
    echo
    echo "### Look at these even though the checks passed"
    echo
    cat "$OUT/flags.md"
  fi
  if [ -s "$OUT/report.md" ]; then
    echo
    echo "## Report"
    echo
    head -c 20000 "$OUT/report.md"
    echo
  fi
  details "Step 2: review notes" "$OUT/review.md"
  details "Step 3: final check" "$OUT/claude-final-check.result.md"
} > "$body"

[ -n "${GITHUB_STEP_SUMMARY:-}" ] && { echo "# $title"; cat "$body"; } >> "$GITHUB_STEP_SUMMARY"

if [ "$DRY_RUN" = true ]; then
  echo "Dry run: not pushing and not opening an issue. It would be:"
  echo "# $title"
  cat "$body"
  exit 0
fi

labels=(--label dependencies)
gh label create dependencies --color 0366d6 --description "Dependency upgrades" 2>/dev/null || true
if [ "$outcome" != ready ] && [ "$outcome" != no_changes ]; then
  gh label create "needs attention" --color d93f0b --description "Needs a person" 2>/dev/null || true
  labels+=(--label "needs attention")
fi

gh issue create --title "$title" --body-file "$body" "${labels[@]}" --assignee "${ISSUE_ASSIGNEE:?}" \
  || gh issue create --title "$title" --body-file "$body" "${labels[@]}"

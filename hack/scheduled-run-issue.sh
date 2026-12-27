#!/usr/bin/env bash
# hack/scheduled-run-issue.sh - one open GitHub issue while a scheduled workflow fails. The last job of fresh-cluster.yaml and
# install-checks.yaml runs it, on scheduled runs of main only, so nobody has to look at the Actions page to notice a red night.
#   failed run, no open issue   opens one          failed run, an open issue   comments on it
#   passed run, an open issue   comments and closes it                          passed run, none: nothing
# The issue is found by its label, "scheduled-failure: <workflow>". It gets the run's link and the names of the failed jobs and
# steps, never log text. A cancelled, timed-out or skipped job counts as failed: that night was not tested.
#
# Environment: GH_TOKEN (issues: write, actions: read), GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_SERVER_URL,
#   WORKFLOW (the workflow's name), RESULTS (the results of the jobs before this one, separated by spaces).
set -euo pipefail
repo="${GITHUB_REPOSITORY:?}"; run="${GITHUB_RUN_ID:?}"; workflow="${WORKFLOW:?}"; results="${RESULTS:?}"
url="${GITHUB_SERVER_URL:-https://github.com}/${repo}/actions/runs/${run}"
label="scheduled-failure: ${workflow}"

ok=true
for r in ${results}; do [ "${r}" = success ] || ok=false; done
# --search reads an index that lags behind; --label reads the issues themselves.
issue="$(gh issue list --repo "${repo}" --label "${label}" --state open --limit 1 --json number --jq '.[0].number // empty')"

if [ "${ok}" = true ]; then
  [ -n "${issue}" ] || { echo "${workflow}: passed, no open issue"; exit 0; }
  gh issue close "${issue}" --repo "${repo}" --comment "The scheduled run passed again: ${url}"
  echo "${workflow}: passed, closed issue ${issue}"; exit 0
fi

# Without the step names the issue still opens: the link is what matters.
failed="$(gh api --paginate "repos/${repo}/actions/runs/${run}/jobs?per_page=100" --jq '.jobs[]
  | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out")
  | "- \(.name): \(([.steps[]? | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out") | .name][0]) // "no step") (\(.conclusion))"')" \
  || failed=""
body="The scheduled run of ${workflow} did not pass: ${url}

${failed:-The failed step could not be read; see the run.}"
if [ -n "${issue}" ]; then
  gh issue comment "${issue}" --repo "${repo}" --body "${body}"
  echo "${workflow}: failed, commented on issue ${issue}"
else
  gh label create "${label}" --repo "${repo}" --color B60205 --description "Opened and closed by hack/scheduled-run-issue.sh" --force
  gh issue create --repo "${repo}" --title "Scheduled run fails: ${workflow}" --label "${label}" --body "${body}

This issue gets a comment for each further failed night, and closes itself when a scheduled run passes."
  echo "${workflow}: failed, opened an issue"
fi

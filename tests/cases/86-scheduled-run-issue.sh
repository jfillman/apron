# tests/cases/86-scheduled-run-issue.sh (see tests/run.sh)
# group: render
# secs: 1
echo "== W-64: a failed scheduled run opens one issue (hack/scheduled-run-issue.sh, against a stand-in gh)"
SI="${TMP}/sched-issue"; mkdir -p "${SI}"
cat >"${SI}/gh" <<'GH'
#!/usr/bin/env bash
echo "$1 $2" >>"${GH_CALLS}"
case "$1 $2" in "issue list") echo "${OPEN_ISSUE}" ;; "api --paginate") echo "- job: step (failure)" ;; esac
GH
chmod +x "${SI}/gh"
sched_issue() { # sched_issue RESULTS OPEN_ISSUE: the gh writes the script makes, in order
  : >"${SI}/calls"
  PATH="${SI}:${PATH}" GH_CALLS="${SI}/calls" OPEN_ISSUE="$2" RESULTS="$1" WORKFLOW=w GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=1 \
    bash hack/scheduled-run-issue.sh >/dev/null || echo "exit $?"
  grep -v -e '^issue list$' -e '^api ' "${SI}/calls" | tr '\n' ';'
}
while IFS='|' read -r results open want; do
  got="$(sched_issue "${results}" "${open}")"
  [ "${got}" = "${want}" ] && ok "scheduled run issue: results '${results}', open issue '${open}': ${want:-nothing}" \
    || bad "scheduled run issue: results '${results}', open issue '${open}': wanted '${want}', got '${got}'"
done <<'CASES'
success success||
success success|7|issue close;
success failure||label create;issue create;
success failure|7|issue comment;
cancelled||label create;issue create;
skipped success|7|issue comment;
CASES
for f in fresh-cluster install-checks; do
  has ".github/workflows/${f}.yaml" "^    if: always\(\) && github.event_name == 'schedule' && github.ref == 'refs/heads/main'\$" "scheduled run issue: ${f} reports scheduled runs of main only"
done

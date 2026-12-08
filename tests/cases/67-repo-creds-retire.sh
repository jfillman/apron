# tests/cases/67-repo-creds-retire.sh (see tests/run.sh)
# group: policy
# secs: 15
echo "== 67. the bootstrap repo credential is retired only once the App credential is Ready; two repo-creds with one URL fail the install check (OPS-1)"
if out="$(python3 tests/repo-creds/test_check_repo_creds.py 2>&1)"; then
  ok "install check (a second Secret with the same URL fails; other URLs, namespaces and secret types pass): $(grep -E '^Ran ' <<<"${out}")"
else
  bad "install check: $(grep -E 'FAIL|Error' <<<"${out}" | head -5)"
fi
if out="$(python3 -W ignore tests/repo-creds/test_check_app_creds.py 2>&1)"; then
  ok "App-only access check (installation token from the App's own fields, git ls-remote with it, nothing printed): $(grep -E '^Ran ' <<<"${out}")"
else
  bad "App-only access check: $(grep -E 'FAIL|Error' <<<"${out}" | head -5)"
fi
if out="$(bash tests/cli/test_retire.sh 2>&1)"; then
  ok "apron up retires the bootstrap Secret: $(tail -n 1 <<<"${out}")"
else
  bad "apron up retirement: $(grep -E '^FAIL' <<<"${out}" | head -5)"
fi

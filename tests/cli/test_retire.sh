#!/usr/bin/env bash
# Offline tests for the bootstrap repo-credential retirement (OPS-1): fake kubectl/argocd, stub hack/render.py.
#   - the bootstrap Secret is deleted only after the ExternalSecret is Ready AND the App credential alone reads the repository
#     (hack/check_app_creds.py is stubbed here; its real logic is tested in tests/repo-creds/test_check_app_creds.py);
#   - kept (exit 0, a warning) when the wait or the App-only check does not pass, and then `up` still stops cleanly;
#   - each namespace with a bootstrap Secret is waited on and checked on its own;
#   - a re-run after retirement does not ask for the retired Secret again.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "${HERE}/../.." && pwd)"
# shellcheck source=fakebin.sh
. "${HERE}/fakebin.sh"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); echo "ok   $*"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL $*"; [ -z "${OUTPUT:-}" ] || sed 's/^/     | /' <<<"${OUTPUT}"; }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
ROOT="${WORK}/apron-root"; mkdir -p "${ROOT}/hack" "${ROOT}/docs"
cp "${REPO}/apron" "${ROOT}/"; cp "${REPO}/hack/"{cluster-identity.sh,apron_fleet.py,apronlib.py,check_repo_creds.py} "${ROOT}/hack/"
cp "${REPO}/docs/after-up.md" "${ROOT}/docs/"; cp "${REPO}/tests/stubs/hack/"{render,check,new_cluster}.py "${ROOT}/hack/"
# Stub of the App-only check: logs its call, passes iff $FAKE_STATE/app-read exists (or app-read-<namespace> for that namespace).
cat >"${ROOT}/hack/check_app_creds.py" <<'PY'
import os, sys
a = sys.argv[1:]; ns = a[a.index("--namespace") + 1]; S = os.environ["FAKE_STATE"]
open(os.environ["FAKE_LOG"], "a").write("check_app_creds " + " ".join(a) + "\n")
sys.exit(0 if os.path.exists(f"{S}/app-read-{ns}") or os.path.exists(f"{S}/app-read") else 1)
PY
export PATH="${WORK}/bin:${PATH}"; make_fakes "${WORK}/bin"
export APRON_REPO_CREDS_WAIT=1
OWNER="example-org"; BOOT="argocd/argocd-repo-creds-${OWNER}"
apron() { "${ROOT}/apron" "$@"; }
# scenario ID [es-ready] [app-read]: a kiac dev cluster with every bootstrap Secret planted, then `apron up`.
scenario() {
  local id="$1" ready="${2:-}" status="${3:-}" extra="${4:-}"  # status: "app-read" when the App credential alone reads the repo
  export FAKE_STATE="${WORK}/state-${id}" FAKE_LOG="${WORK}/log-${id}"; rm -rf "${FAKE_STATE}"; mkdir -p "${FAKE_STATE}"; : >"${FAKE_LOG}"
  OUTPUT="$(apron init dev --name rt --runtime kiac --out "${WORK}/${id}" --repo-url "https://example.test/${OWNER}/gitops-rt.git" \
    --scm-owner "${OWNER}" --tower-cluster tw 2>&1)" || { fail "init ${id}"; return 1; }
  printf '%s\n' "${BOOT}" infisical/infisical-secrets infisical/infisical-bootstrap-credentials >"${FAKE_STATE}/secrets"
  [ -z "${ready}" ] || { touch "${FAKE_STATE}/es-ready"; echo argocd/github-app-repo-creds >>"${FAKE_STATE}/secrets"; }
  [ -z "${extra}" ] || { touch "${FAKE_STATE}/${extra}"; printf '%s\n' argocd-apps/argocd-repo-creds-${OWNER} argocd-apps/github-app-repo-creds >>"${FAKE_STATE}/secrets"; }
  [ "${status}" != app-read ] || touch "${FAKE_STATE}/app-read"
  OUTPUT="$(apron up --out "${WORK}/${id}" --yes 2>&1)" || { fail "up ${id} exited non-zero"; return 1; }
}
bootstrap_present() { grep -qx "${BOOT}" "${FAKE_STATE}/secrets"; }
no_violation() { [ ! -s "${FAKE_STATE}/violations" ]; }
line_of() { grep -n -m1 -- "$1" "${FAKE_LOG}" | cut -d: -f1 || true; }

# 1. App credential Ready and read on its own: deleted, and only after both checks (log order).
scenario ready es-ready app-read && {
  w="$(line_of ' wait --for=condition=Ready externalsecret/github-app-repo-creds')"; g="$(line_of 'check_app_creds --context rt --namespace argocd')"
  d="$(line_of ' delete secret argocd-repo-creds-')"
  if [ -n "${w}" ] && [ -n "${g}" ] && [ -n "${d}" ] && [ "${w}" -lt "${g}" ] && [ "${g}" -lt "${d}" ] && ! bootstrap_present && no_violation \
     && grep -q -- '--repo https://example.test/example-org/gitops-rt.git' "${FAKE_LOG}" && ! grep -q '^argocd ' "${FAKE_LOG}" \
     && grep -q -- '--repo https://example.test/example-org/gitops-rt-tenants.git' "${FAKE_LOG}" \
     && grep -q -- '--repo https://example.test/example-org/check-rides.git' "${FAKE_LOG}"; then
    pass "ready + App credential alone reads the repo: bootstrap Secret deleted after the wait and the check (log lines ${w} < ${g} < ${d}); every owner-wide repo is checked (cluster, tenants, check-rides); no Argo CD call"
  else fail "ready scenario (wait ${w:-none}, app check ${g:-none}, delete ${d:-none})"; fi
}
# 2. ExternalSecret not Ready: nothing deleted, no repo check, exit 0.
scenario notready && {
  if bootstrap_present && ! grep -q ' delete secret' "${FAKE_LOG}" && ! grep -q 'check_app_creds' "${FAKE_LOG}" && no_violation \
     && grep -q 'is not Ready yet' <<<"${OUTPUT}" && grep -q 'root-app-of-apps' "${FAKE_LOG}"; then
    pass "ExternalSecret not Ready: the bootstrap Secret is kept, no delete issued"
  else fail "notready scenario"; fi
}
# 3. Ready, but the App credential alone cannot read the repository (the bootstrap token might still work): kept.
scenario norepo es-ready && {
  if bootstrap_present && ! grep -q ' delete secret' "${FAKE_LOG}" && no_violation && grep -q 'check_app_creds' "${FAKE_LOG}" \
     && grep -q 'not shown to read' <<<"${OUTPUT}"; then
    pass "Ready but the App credential cannot read the private repo on its own: the bootstrap Secret is kept"
  else fail "norepo scenario"; fi
}
# 4. Re-run after retirement: the retired Secret is not asked for again; nothing more is deleted.
scenario rerun es-ready app-read && {
  : >"${FAKE_LOG}"
  OUTPUT="$(apron up --out "${WORK}/rerun" --yes 2>&1)" || true
  if ! grep -q 'missing argocd/' <<<"${OUTPUT}" && grep -q 'retired' <<<"${OUTPUT}" && ! grep -q ' delete secret' "${FAKE_LOG}" \
     && grep -q 'root-app-of-apps' "${FAKE_LOG}"; then
    pass "re-run after retirement: no missing-Secret stop, no second delete"
  else fail "rerun scenario"; fi
}
# 4b. Two Argo CD instances (argocd, argocd-apps), each with a bootstrap Secret. The App credential passes in argocd but not in
# argocd-apps: argocd's Secret goes, argocd-apps' stays, and each namespace is waited on and checked for itself.
export STUB_APPS_BOOTSTRAP=1
scenario twons es-ready "" app-read-argocd && {
  if ! bootstrap_present && grep -qx "argocd-apps/argocd-repo-creds-${OWNER}" "${FAKE_STATE}/secrets" && no_violation \
     && grep -q 'check_app_creds .*--namespace argocd ' "${FAKE_LOG}" && grep -q 'check_app_creds .*--namespace argocd-apps ' "${FAKE_LOG}" \
     && [ "$(grep -c ' wait --for=condition=Ready externalsecret/github-app-repo-creds' "${FAKE_LOG}")" -ge 2 ]; then
    pass "two namespaces: each is waited on and checked on its own; argocd-apps' bootstrap Secret is kept while its App credential cannot read"
  else fail "two-namespace scenario"; fi
}
unset STUB_APPS_BOOTSTRAP
# 4c. --out is a symlink to the rendered directory: check-rides.git is still found and checked.
scenario linked es-ready app-read && {
  ln -s "${WORK}/linked" "${WORK}/linked-link"; : >"${FAKE_LOG}"; printf '%s\n' "${BOOT}" infisical/infisical-secrets infisical/infisical-bootstrap-credentials argocd/github-app-repo-creds >"${FAKE_STATE}/secrets"
  OUTPUT="$(apron up --out "${WORK}/linked-link" --yes 2>&1)" || true
  if grep -q -- '--repo https://example.test/example-org/check-rides.git' "${FAKE_LOG}"; then pass "symlinked --out: check-rides.git is still checked"
  else fail "symlink scenario"; fi
}
# 4d. A live Application reads a repository the rendered tree does not name (check-rides after Glidepath was disabled): it is checked too;
# and when the live list cannot be read the Secret is kept.
scenario liveapp es-ready app-read && {
  rm -rf "${WORK}/live2"; mkdir -p "${FAKE_STATE}"
  echo '{"items":[{"spec":{"sources":[{"repoURL":"https://example.test/example-org/old-app.git"}]}},{"spec":{"source":{"repoURL":"https://other.test/elsewhere/x.git"}}}]}' >"${FAKE_STATE}/applications.json"
  printf '%s\n' "${BOOT}" infisical/infisical-secrets infisical/infisical-bootstrap-credentials argocd/github-app-repo-creds >"${FAKE_STATE}/secrets"; : >"${FAKE_LOG}"
  OUTPUT="$(apron up --out "${WORK}/liveapp" --yes 2>&1)" || true
  if grep -q -- '--repo https://example.test/example-org/old-app.git' "${FAKE_LOG}" && ! grep -q 'elsewhere' "${FAKE_LOG}" && ! bootstrap_present; then
    pass "live Application repos under the owner are checked too (foreign owners are not)"
  else fail "live application scenario"; fi
  touch "${FAKE_STATE}/apps-fail"; printf '%s\n' "${BOOT}" infisical/infisical-secrets infisical/infisical-bootstrap-credentials argocd/github-app-repo-creds >"${FAKE_STATE}/secrets"; : >"${FAKE_LOG}"
  OUTPUT="$(apron up --out "${WORK}/liveapp" --yes 2>&1)" || true
  if bootstrap_present && ! grep -q ' delete secret' "${FAKE_LOG}" && grep -q 'could not list the live Argo CD Applications' <<<"${OUTPUT}"; then
    pass "live Applications cannot be listed: the bootstrap Secret is kept"
  else fail "live list failure scenario"; fi
}
# 4e. The owner prefix is Argo CD's string prefix (no trailing slash): a live Application under "example-org-tools" is checked, and
# since the App credential cannot read it the Secret is kept. The Application list is read AFTER the wait: one that only appears
# during the wait is checked too.
scenario prefix es-ready && {
  touch "${FAKE_STATE}/app-read-other"   # the stub passes only for a namespace named other: every check in argocd fails
  echo '{"items":[]}' >"${FAKE_STATE}/applications.json"
  echo '{"items":[{"spec":{"source":{"repoURL":"https://example.test/example-org-tools/cfg.git"}}},{"spec":{"source":{"repoURL":"https://example.test/example-orgs/x.git"}}}]}' >"${FAKE_STATE}/apps-after-wait"
  printf '%s\n' "${BOOT}" infisical/infisical-secrets infisical/infisical-bootstrap-credentials argocd/github-app-repo-creds >"${FAKE_STATE}/secrets"; : >"${FAKE_LOG}"
  OUTPUT="$(apron up --out "${WORK}/prefix" --yes 2>&1)" || true
  if grep -q -- '--repo https://example.test/example-org-tools/cfg.git' "${FAKE_LOG}" && grep -q -- '--repo https://example.test/example-orgs/x.git' "${FAKE_LOG}" \
     && bootstrap_present && ! grep -q ' delete secret' "${FAKE_LOG}" \
     && [ "$(line_of ' wait --for=condition=Ready externalsecret/github-app-repo-creds')" -lt "$(line_of 'check_app_creds')" ]; then
    pass "owner-prefixed repos (example-org-tools) are checked, an Application that appears during the wait too, and a failing one keeps the Secret"
  else fail "prefix scenario"; fi
}
# 5. A dry run prints the three steps in order and touches nothing.
scenario dry && {
  : >"${FAKE_LOG}"; OUTPUT="$(apron up --out "${WORK}/dry" --yes --dry-run 2>&1)"
  if ! grep -qE '^kubectl .* (delete|wait)' "${FAKE_LOG}" && grep -q "+ kubectl --context rt -n argocd delete secret argocd-repo-creds-${OWNER}" <<<"${OUTPUT}"; then
    pass "dry run shows the retirement steps and runs none"
  else fail "dry run scenario"; fi
}
echo "${PASS} passed, ${FAIL} failed"; [ "${FAIL}" -eq 0 ]

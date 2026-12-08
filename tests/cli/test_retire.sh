#!/usr/bin/env bash
# Offline tests for the bootstrap repo-credential retirement (OPS-1): fake kubectl/argocd, stub hack/render.py.
#   - the bootstrap Secret is deleted only after the ExternalSecret is Ready AND Argo CD reads a repository with it;
#   - kept (exit 0, a warning) when the wait or the repository check does not pass, and then `up` still stops cleanly;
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
export PATH="${WORK}/bin:${PATH}"; make_fakes "${WORK}/bin"
export APRON_REPO_CREDS_WAIT=1
OWNER="example-org"; BOOT="argocd/argocd-repo-creds-${OWNER}"
apron() { "${ROOT}/apron" "$@"; }
# scenario ID [es-ready] [argocd-status]: a kiac dev cluster with every bootstrap Secret planted, then `apron up`.
scenario() {
  local id="$1" ready="${2:-}" status="${3:-}"
  export FAKE_STATE="${WORK}/state-${id}" FAKE_LOG="${WORK}/log-${id}"; rm -rf "${FAKE_STATE}"; mkdir -p "${FAKE_STATE}"; : >"${FAKE_LOG}"
  OUTPUT="$(apron init dev --name rt --runtime kiac --out "${WORK}/${id}" --repo-url "https://example.test/${OWNER}/gitops-rt.git" \
    --scm-owner "${OWNER}" --tower-cluster tw 2>&1)" || { fail "init ${id}"; return 1; }
  printf '%s\n' "${BOOT}" infisical/infisical-secrets infisical/infisical-bootstrap-credentials >"${FAKE_STATE}/secrets"
  [ -z "${ready}" ] || { touch "${FAKE_STATE}/es-ready"; echo argocd/github-app-repo-creds >>"${FAKE_STATE}/secrets"; }
  [ -z "${status}" ] || echo "${status}" >"${FAKE_STATE}/argocd-status"
  OUTPUT="$(apron up --out "${WORK}/${id}" --yes 2>&1)" || { fail "up ${id} exited non-zero"; return 1; }
}
bootstrap_present() { grep -qx "${BOOT}" "${FAKE_STATE}/secrets"; }
no_violation() { [ ! -s "${FAKE_STATE}/violations" ]; }
line_of() { grep -n -m1 -- "$1" "${FAKE_LOG}" | cut -d: -f1 || true; }

# 1. App credential Ready and Argo CD reads the repository: deleted, and only after both checks (log order).
scenario ready es-ready Successful && {
  w="$(line_of ' wait --for=condition=Ready externalsecret/github-app-repo-creds')"; g="$(line_of 'argocd --core --kube-context rt repo get')"
  d="$(line_of ' delete secret argocd-repo-creds-')"
  if [ -n "${w}" ] && [ -n "${g}" ] && [ -n "${d}" ] && [ "${w}" -lt "${g}" ] && [ "${g}" -lt "${d}" ] && ! bootstrap_present && no_violation \
     && grep -q 'https://example.test/example-org/gitops-rt.git' "${FAKE_LOG}"; then
    pass "ready + Argo CD reads the repo: bootstrap Secret deleted after the wait and the repo check (log lines ${w} < ${g} < ${d})"
  else fail "ready scenario (wait ${w:-none}, repo get ${g:-none}, delete ${d:-none})"; fi
}
# 2. ExternalSecret not Ready: nothing deleted, no repo check, exit 0.
scenario notready && {
  if bootstrap_present && ! grep -q ' delete secret' "${FAKE_LOG}" && ! grep -q 'repo get' "${FAKE_LOG}" && no_violation \
     && grep -q 'is not Ready yet' <<<"${OUTPUT}" && grep -q 'root-app-of-apps' "${FAKE_LOG}"; then
    pass "ExternalSecret not Ready: the bootstrap Secret is kept, no delete issued"
  else fail "notready scenario"; fi
}
# 3. Ready but Argo CD cannot read the repository with it: kept.
scenario norepo es-ready Failed && {
  if bootstrap_present && ! grep -q ' delete secret' "${FAKE_LOG}" && no_violation && grep -q 'could not read' <<<"${OUTPUT}"; then
    pass "Ready but Argo CD cannot read a private repo: the bootstrap Secret is kept"
  else fail "norepo scenario"; fi
}
# 4. Re-run after retirement: the retired Secret is not asked for again; nothing more is deleted.
scenario rerun es-ready Successful && {
  : >"${FAKE_LOG}"
  OUTPUT="$(apron up --out "${WORK}/rerun" --yes 2>&1)" || true
  if ! grep -q 'missing argocd/' <<<"${OUTPUT}" && grep -q 'retired' <<<"${OUTPUT}" && ! grep -q ' delete secret' "${FAKE_LOG}" \
     && grep -q 'root-app-of-apps' "${FAKE_LOG}"; then
    pass "re-run after retirement: no missing-Secret stop, no second delete"
  else fail "rerun scenario"; fi
}
# 5. A dry run prints the three steps in order and touches nothing.
scenario dry && {
  : >"${FAKE_LOG}"; OUTPUT="$(apron up --out "${WORK}/dry" --yes --dry-run 2>&1)"
  if ! grep -qE '^kubectl .* (delete|wait)' "${FAKE_LOG}" && grep -q "+ kubectl --context rt -n argocd delete secret argocd-repo-creds-${OWNER}" <<<"${OUTPUT}"; then
    pass "dry run shows the retirement steps and runs none"
  else fail "dry run scenario"; fi
}
echo "${PASS} passed, ${FAIL} failed"; [ "${FAIL}" -eq 0 ]

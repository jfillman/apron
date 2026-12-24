# tests/cases/79-observe-audit-check.sh (see tests/run.sh)
# group: policy
# secs: 3
echo "== 79. hack/observe-audit.sh check: every protected namespace has all five write verbs at RequestResponse, ResponseComplete kept (GATE-2; fake kubectl, no cluster)"
if [ "${HAVE_YAML}" != true ]; then
  ok "observe-audit check: skipped without PyYAML"
else
OA79="${TMP}/oa79"; mkdir -p "${OA79}/bin" "${OA79}/state"
cat >"${OA79}/bin/kubectl" <<'SH'
#!/usr/bin/env bash
# Scripted by files in $OA_STATE: ns (protected namespaces, one per line), policy (the ConfigMap's audit-policy.yaml; absent = not found),
# fail (exists: every call prints its content to stderr and exits 1, an unreachable or forbidden context).
args=" $* "
if [ -f "${OA_STATE}/fail" ]; then cat "${OA_STATE}/fail" >&2; exit 1; fi
case "${args}" in
  *" get namespaces -l clearance.hangar.io/protected=true "*) cat "${OA_STATE}/ns" 2>/dev/null || true ;;
  *" get configmap audit-policy "*) [ -f "${OA_STATE}/policy" ] && cat "${OA_STATE}/policy"; exit 0 ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
SH
chmod +x "${OA79}/bin/kubectl"
W='[create, update, patch, delete, deletecollection]'
pol79() { # pol79 [HEADER-LINE] then rules on stdin
  printf 'apiVersion: audit.k8s.io/v1\nkind: Policy\n%s\nrules:\n' "${1:-}"; cat
}
rr79() { printf '  - level: RequestResponse\n    verbs: %s\n    namespaces: [%s]\n%b' "${2:-${W}}" "$1" "${3:-}"; }
oa79() { # oa79 NAME EXPECT(0|1) PATTERN [check flags]
  local name="$1" want="$2" pat="$3" rc; shift 3
  OA79_OUT="$(PATH="${OA79}/bin:${PATH}" OA_STATE="${OA79}/state" bash hack/observe-audit.sh check --context t "$@" 2>&1)"; rc=$?
  [ "${rc}" -eq 0 ] && [ "${want}" = 0 ] || { [ "${rc}" -ne 0 ] && [ "${want}" = 1 ]; } || { bad "${name}: exit ${rc}, want ${want}: ${OA79_OUT}"; return; }
  grep -qE -- "${pat}" <<<"${OA79_OUT}" && ok "${name}" || bad "${name}: output lacks ${pat}: ${OA79_OUT}"
}
printf 'app-a-prod\napp-b-prod\n' >"${OA79}/state/ns"

rr79 "app-a-prod, app-b-prod, argocd" | pol79 >"${OA79}/state/policy"
oa79 "both namespaces covered by one rule for all five write verbs" 0 "all 2 protected namespace.*covered"
rr79 "app-a-prod, argocd" | pol79 >"${OA79}/state/policy"
oa79 "a namespace left out of the policy fails by name" 1 "not covered by .*: app-b-prod$"
rr79 "argocd" | pol79 >"${OA79}/state/policy"
oa79 "every missing namespace is named" 1 "2 protected namespace.*: app-a-prod, app-b-prod$"

# Per verb: the first rule that matches the verb decides, so a partial-verb rule does not hide a later one.
{ printf '  - level: Metadata\n    verbs: [create]\n'; rr79 "app-a-prod, app-b-prod"; } | pol79 >"${OA79}/state/policy"
oa79 "Metadata for create before a RequestResponse rule: create is not covered" 1 "app-a-prod \(create: Metadata\)"
rr79 "app-a-prod, app-b-prod" "[create, update, patch, delete]" | pol79 >"${OA79}/state/policy"
oa79 "a RequestResponse rule without deletecollection fails" 1 "\(deletecollection: no rule\)"
{ rr79 "app-a-prod, app-b-prod" "[create, update, patch, delete]"; printf '  - level: Metadata\n    verbs: [deletecollection]\n'; } | pol79 >"${OA79}/state/policy"
oa79 "deletecollection falling to a later Metadata rule fails" 1 "\(deletecollection: Metadata\)"
{ rr79 "app-a-prod, app-b-prod" "[create, update]"; rr79 "app-a-prod, app-b-prod" "[patch, delete, deletecollection]"; } | pol79 >"${OA79}/state/policy"
oa79 "the five verbs split over two RequestResponse rules are covered" 0 "all 2 protected namespace"
{ printf '  - level: None\n    verbs: [get, list, watch]\n'; printf '  - level: Metadata\n    resources:\n      - group: ""\n        resources: [secrets]\n'; rr79 "app-a-prod, app-b-prod"; } | pol79 >"${OA79}/state/policy"
oa79 "reads and resource-narrowed exception rules before the rule do not shadow it" 0 "all 2 protected namespace"
{ printf '  - level: Metadata\n    verbs: %s\n' "${W}"; rr79 "app-a-prod, app-b-prod"; } | pol79 >"${OA79}/state/policy"
oa79 "a catch-all Metadata write rule first shadows the RequestResponse rule" 1 "create: Metadata"
{ printf '  - level: None\n    namespaces: [app-a-prod]\n'; rr79 "app-a-prod, app-b-prod"; } | pol79 >"${OA79}/state/policy"
oa79 "a None rule for one namespace shadows only that namespace" 1 "not covered by .*: app-a-prod$"
printf '  - level: RequestResponse\n' | pol79 >"${OA79}/state/policy"
oa79 "a RequestResponse catch-all covers every namespace" 0 "all 2 protected namespace"
{ printf '  - level: RequestResponse\n    verbs: [get, list]\n'; } | pol79 >"${OA79}/state/policy"
oa79 "a RequestResponse rule for reads only does not cover writes" 1 "create: no rule"

# omitStages: only ResponseComplete matters (the collector reads no other stage).
rr79 "app-a-prod, app-b-prod" | pol79 'omitStages: [RequestReceived]' >"${OA79}/state/policy"
oa79 "policy-wide omitStages RequestReceived (the rendered policy) is fine" 0 "all 2 protected namespace"
rr79 "app-a-prod, app-b-prod" | pol79 'omitStages: [RequestReceived, ResponseComplete]' >"${OA79}/state/policy"
oa79 "policy-wide omitStages ResponseComplete fails" 1 "create: ResponseComplete omitted"
rr79 "app-a-prod, app-b-prod" "${W}" '    omitStages: [ResponseComplete]\n' | pol79 >"${OA79}/state/policy"
oa79 "a rule omitting ResponseComplete fails" 1 "create: ResponseComplete omitted"
rr79 "app-a-prod, app-b-prod" "${W}" '    omitStages: [RequestReceived]\n' | pol79 >"${OA79}/state/policy"
oa79 "a rule omitting only RequestReceived is fine" 0 "all 2 protected namespace"

# --policy checks a file (prepare's render) instead of the cluster's policy.
rr79 "app-a-prod, app-b-prod" | pol79 >"${OA79}/render.yaml"; rm "${OA79}/state/policy"
oa79 "--policy: a complete render passes with no installed policy" 0 "covered by ${OA79}/render.yaml" --policy "${OA79}/render.yaml"
rr79 "app-a-prod" | pol79 >"${OA79}/render.yaml"
oa79 "--policy: a render that omits a namespace fails" 1 "app-b-prod" --policy "${OA79}/render.yaml"

# No policy, and errors.
oa79 "protected namespaces and no installed policy fails" 1 "no installed audit policy"
printf 'Unable to connect to the server: dial tcp: i/o timeout\n' >"${OA79}/state/fail"
oa79 "an unreachable context fails with kubectl's error" 1 "cannot list namespaces.*i/o timeout"
rm "${OA79}/state/fail"
# The namespace list works but the ConfigMap read is forbidden: not "no policy installed".
sed -i.bak 's|\*" get configmap audit-policy "\*).*|*" get configmap audit-policy "*) echo "Error from server (Forbidden): configmaps \\"audit-policy\\" is forbidden" >\&2; exit 1 ;;|' "${OA79}/bin/kubectl"
oa79 "a forbidden ConfigMap read fails with kubectl's error, not as no policy" 1 "cannot read .*Forbidden"
: >"${OA79}/state/ns"
oa79 "no protected namespaces and a forbidden read still fails" 1 "cannot read .*Forbidden"
fi

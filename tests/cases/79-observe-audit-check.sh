# tests/cases/79-observe-audit-check.sh (see tests/run.sh)
# group: policy
# secs: 3
echo "== 79. hack/observe-audit.sh check: every protected namespace (either Clearance key prefix) is named by the audit policy (GATE-2; fake kubectl, no cluster)"
if [ "${HAVE_YAML}" != true ]; then
  ok "observe-audit check: skipped without PyYAML"
else
OA79="${TMP}/oa79"; mkdir -p "${OA79}/bin"
cat >"${OA79}/bin/kubectl" <<'SH'
#!/usr/bin/env bash
# Scripted by files in $OA_STATE: ns-<label key with / as _> (one namespace per line), policy (the ConfigMap's audit-policy.yaml).
args=" $* "
case "${args}" in
  *" get namespaces -l "*) key="$(sed -E 's/.* -l ([^ =]+)=true.*/\1/' <<<"${args}")"; cat "${OA_STATE}/ns-${key//\//_}" 2>/dev/null || true ;;
  *" get configmap audit-policy "*) [ -f "${OA_STATE}/policy" ] || exit 1; cat "${OA_STATE}/policy" ;;
  *) exit 1 ;;
esac
SH
chmod +x "${OA79}/bin/kubectl"
policy79() { # policy79 NAMESPACES...   the shape `observe-k8s policy render` writes
  printf 'apiVersion: audit.k8s.io/v1\nkind: Policy\nrules:\n  - level: None\n    verbs: [get, list, watch]\n  - level: RequestResponse\n    verbs: [create, update, patch, delete, deletecollection]\n    namespaces:\n'
  local n; for n in "$@"; do printf '      - "%s"\n' "${n}"; done
  printf '  - level: Metadata\n    verbs: [create, update, patch, delete, deletecollection]\n  - level: None\n'
}
oa79() { # oa79 NAME EXPECT(0|1) PATTERN [check flags]; the output is held in OA79_OUT
  local name="$1" want="$2" pat="$3" rc; shift 3
  OA79_OUT="$(PATH="${OA79}/bin:${PATH}" OA_STATE="${OA79}/state" bash hack/observe-audit.sh check --context t "$@" 2>&1)"; rc=$?
  [ "${rc}" -eq 0 ] && [ "${want}" = 0 ] || { [ "${rc}" -ne 0 ] && [ "${want}" = 1 ]; } || { bad "${name}: exit ${rc}, want ${want}: ${OA79_OUT}"; return; }
  grep -qE -- "${pat}" <<<"${OA79_OUT}" && ok "${name}" || bad "${name}: output lacks ${pat}: ${OA79_OUT}"
}
mkdir -p "${OA79}/state"
printf 'app-a-prod\n' >"${OA79}/state/ns-clearance.hangar.io_protected"
printf 'app-b-prod\napp-a-prod\n' >"${OA79}/state/ns-clearancehq.dev_protected"
policy79 app-a-prod app-b-prod argocd >"${OA79}/state/policy"
oa79 "installed policy names both namespaces (one per key prefix, one under both)" 0 "all 2 protected namespace.*covered"
policy79 app-a-prod argocd >"${OA79}/state/policy"
oa79 "a namespace labelled under the new prefix only, left out of the policy, fails by name" 1 "not covered by .*: app-b-prod$"
policy79 app-b-prod >"${OA79}/state/policy"
oa79 "a namespace labelled under the legacy prefix only, left out, fails by name" 1 "not covered by .*: app-a-prod$"
policy79 argocd >"${OA79}/state/policy"
oa79 "every missing namespace is named, once" 1 "2 protected namespace.*: app-a-prod, app-b-prod$"
policy79 app-a-prod app-b-prod >"${OA79}/render.yaml"
oa79 "--policy checks a rendered file instead (a complete render passes)" 0 "all 2 protected namespace.*covered by ${OA79}/render.yaml" --policy "${OA79}/render.yaml"
policy79 app-a-prod >"${OA79}/render.yaml"
oa79 "--policy: a render that omits a namespace fails" 1 "app-b-prod$" --policy "${OA79}/render.yaml"
# A rule that is not a write rule for the namespace does not count: Metadata does not carry the body; a read-only rule does not either.
printf 'apiVersion: audit.k8s.io/v1\nkind: Policy\nrules:\n  - level: Metadata\n    namespaces: [app-a-prod, app-b-prod]\n  - level: RequestResponse\n    verbs: [get]\n    namespaces: [app-a-prod, app-b-prod]\n' >"${OA79}/state/policy"
oa79 "Metadata and read-only rules do not cover" 1 "app-a-prod, app-b-prod$"
# First match wins: a write rule for everything, or a None rule for the namespace, before the RequestResponse rule shadows it.
printf 'apiVersion: audit.k8s.io/v1\nkind: Policy\nrules:\n  - level: Metadata\n    verbs: [create, update, patch, delete, deletecollection]\n  - level: RequestResponse\n    verbs: [create, update, patch, delete, deletecollection]\n    namespaces: [app-a-prod, app-b-prod]\n' >"${OA79}/state/policy"
oa79 "an earlier catch-all Metadata write rule shadows the RequestResponse rule" 1 "app-a-prod, app-b-prod$"
printf 'apiVersion: audit.k8s.io/v1\nkind: Policy\nrules:\n  - level: None\n    namespaces: [app-a-prod]\n  - level: RequestResponse\n    namespaces: [app-a-prod, app-b-prod]\n' >"${OA79}/state/policy"
oa79 "an earlier None rule for one namespace shadows only that namespace" 1 "not covered by .*: app-a-prod$"
rm "${OA79}/state/policy"
oa79 "protected namespaces and no installed policy fails" 1 "no installed audit policy"
: >"${OA79}/state/ns-clearance.hangar.io_protected"; : >"${OA79}/state/ns-clearancehq.dev_protected"
oa79 "no protected namespaces and no policy has nothing to cover" 0 "nothing to cover"
fi

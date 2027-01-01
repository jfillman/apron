# tests/cases/91-clearance-trusted-keys.sh (see tests/run.sh)
# group: render
# secs: 12
# The core's trusted keys (clearance 0.77.0). Step 1, clearance.gate.trustedKeyThumbprints, gives the agent chart trustedKeys; step 2,
# trustedKeysInject, gives the plugin the same list. On the core's cluster, feedReaders routes GET /v1/keys on the gate host.
K1=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA1
K2=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA2
KA=(--fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${GATE_SET[@]}" "${AGENT_SET[@]}" --set clearance.gate.url=http://clearance.hangar-dev.local
  --set clearance.gate.hostAlias=192.0.2.1=clearance.hangar-dev.local --set 'clearance.gate.apps=[gate-api]' --set clearance.gate.agent.apiURL=http://clearance-api.hangar-dev.local
  --set 'clearance.gate.agent.projects=[gate-api]' --set 'clearance.gate.agent.protectedNamespaces=[app-gate-api-prod]'
  --set versions.clearance.argocdAgentImage=ghcr.io/acme/clearance-argocd-agent@sha256:cccc)
tk() { # <dir> <chart version> [--set ...]
  local d="$1" c="$2"; shift 2
  new "${TMP}/${d}" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${KA[@]}" \
    --set "versions.clearance.chart=${c}" --set "versions.clearance.argocdAgentChart=${c}" "$@"
}
TKA=56-clearance-gate/agent/application.yaml
TKP=01-argocd-platform/argocd-apps-install/application.yaml
tk tk-none 0.77.0
render_ok "${TMP}/tk-none" "no trusted keys"
if grep -q 'trustedKeys:' "${TMP}/tk-none/${TKA}" || grep -q 'CLEARANCE_TRUSTED_KEY' "${TMP}/tk-none/${TKP}"; then bad "no trusted keys: rendered"; else ok "no trusted keys: nothing on the agent or the plugin"; fi
tk tk-one 0.77.0 --set "clearance.gate.trustedKeyThumbprints=[${K1}, ${K2}]"
render_ok "${TMP}/tk-one" "trustedKeyThumbprints"
has "${TMP}/tk-one/${TKA}" "^          thumbprints: \[\"${K1}\", \"${K2}\"\]$" "trusted keys step 1: the agent has both"
if grep -q 'CLEARANCE_TRUSTED_KEY' "${TMP}/tk-one/${TKP}"; then bad "trusted keys step 1: the plugin has them already"; else ok "trusted keys step 1: the plugin has none yet"; fi
tk tk-two 0.77.0 --set "clearance.gate.trustedKeyThumbprints=[${K1}, ${K2}]" --set clearance.gate.trustedKeysInject=true
render_ok "${TMP}/tk-two" "trustedKeysInject"
has "${TMP}/tk-two/${TKP}" "name: CLEARANCE_TRUSTED_KEY_THUMBPRINTS, value: \"${K1},${K2}\"}$" "trusted keys step 2: the plugin has both"
tk tk-old 0.76.0 --set "clearance.gate.trustedKeyThumbprints=[${K1}]"
out="$(python3 hack/check.py --cluster "${TMP}/tk-old/cluster.yaml" 2>&1)" && bad "trusted keys on 0.76.0 passed check" \
  || { grep -q 'versions.clearance.chart 0.77.0 or later' <<<"${out}" && grep -q 'argocdAgentChart 0.77.0 or later' <<<"${out}" && ok "trusted keys on 0.76.0 are refused by check" || bad "trusted keys on 0.76.0: ${out}"; }
tk tk-inject 0.77.0 --set clearance.gate.trustedKeysInject=true
out="$(python3 hack/render.py --cluster "${TMP}/tk-inject/cluster.yaml" 2>&1)" && bad "trustedKeysInject without keys rendered" \
  || { grep -q 'trustedKeysInject needs' <<<"${out}" && ok "trustedKeysInject without keys is refused" || bad "trustedKeysInject without keys: ${out}"; }
tk tk-short 0.77.0 --set 'clearance.gate.trustedKeyThumbprints=[abc]'
out="$(python3 hack/render.py --cluster "${TMP}/tk-short/cluster.yaml" 2>&1)" && bad "a short thumbprint rendered" \
  || { grep -q '43 characters each' <<<"${out}" && ok "a short thumbprint is refused" || bad "a short thumbprint: ${out}"; }
new "${TMP}/tk-core" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set 'clearance.feedReaders=[{principal: hangar-prod/clearance-system/clearance-argocd-agent, cluster: hangar-prod}]'
render_ok "${TMP}/tk-core" "feedReaders (dev, the core)"
has "${TMP}/tk-core/55-clearance/clearance-config/routes.yaml" 'type: Exact, value: /v1/keys}' "the core's cluster routes GET /v1/keys on the gate host"

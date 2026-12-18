# tests/cases/69-clearance-status-url.sh (see tests/run.sh)
# group: render
# secs: 12
# The wait's status URL (W-23; clearance 0.67.0, CF-13). On the protected cluster, clearance.gate.statusURL gives the agent chart
# waitJob.statusURL (step 1, with the policy pin; 09-clearance-gate tests the policy). On the core's cluster, clearance.statusRoute
# routes /readyz on the gate host to clearance-core-status, so a remote wait reads a chain-suspect core's reason.
SURL=http://clearance.hangar-dev.local
SA=(--fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${GATE_SET[@]}" "${AGENT_SET[@]}" --set clearance.gate.url=http://clearance.hangar-dev.local
  --set clearance.gate.hostAlias=192.0.2.1=clearance.hangar-dev.local --set 'clearance.gate.apps=[gate-api]' --set clearance.gate.agent.apiURL=http://clearance-api.hangar-dev.local
  --set 'clearance.gate.agent.projects=[gate-api]' --set 'clearance.gate.agent.protectedNamespaces=[app-gate-api-prod]'
  --set versions.clearance.argocdAgentImage=ghcr.io/acme/clearance-argocd-agent@sha256:cccc --set versions.clearance.chart=0.67.0)
new "${TMP}/st-agent" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${SA[@]}" \
  --set versions.clearance.argocdAgentChart=0.67.0 --set "clearance.gate.statusURL=${SURL}"
render_ok "${TMP}/st-agent" "agent chart 0.67.0 with statusURL"
STA="${TMP}/st-agent/56-clearance-gate/agent/application.yaml"
has "${STA}" "^          statusURL: \"${SURL}\"$" "statusURL: the agent's waitJob.statusURL"
new "${TMP}/st-agent-none" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${SA[@]}" \
  --set versions.clearance.argocdAgentChart=0.67.0
render_ok "${TMP}/st-agent-none" "agent chart 0.67.0 without statusURL"
if grep -q 'statusURL' "${TMP}/st-agent-none/56-clearance-gate/agent/application.yaml"; then bad "no statusURL: waitJob.statusURL rendered"; else ok "no statusURL: no waitJob.statusURL"; fi
new "${TMP}/st-agent-old" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${SA[@]}" \
  --set versions.clearance.argocdAgentChart=0.66.0 --set "clearance.gate.statusURL=${SURL}"
out="$(python3 hack/check.py --cluster "${TMP}/st-agent-old/cluster.yaml" 2>&1)" && bad "statusURL on agent chart 0.66.0 passed check" \
  || { grep -q 'argocdAgentChart 0.67.0 or later' <<<"${out}" && ok "statusURL on agent chart 0.66.0 is refused by check" || bad "statusURL, old agent chart: ${out}"; }
# The core's side.
RT=55-clearance/clearance-config/routes.yaml
new "${TMP}/st-core" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set versions.clearance.chart=0.67.0 --set clearance.statusRoute=true
render_ok "${TMP}/st-core" "dev core with statusRoute"
if [ "${HAVE_YAML}" = true ]; then
  if out="$(python3 - "${TMP}/st-core/${RT}" <<'PY' 2>&1
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["metadata"]["name"] == "clearance-gate"]
rules = docs[0]["spec"]["rules"]
hits = [r for r in rules if any(m.get("path") == {"type": "Exact", "value": "/readyz"} and m.get("method") == "GET" for m in r["matches"])]
assert len(hits) == 1 and len(hits[0]["matches"]) == 1, hits
assert [b["name"] for b in hits[0]["backendRefs"]] == ["clearance-core-status"], hits
assert len(rules) <= 16, f"{len(rules)} rules (Gateway API allows 16)"
print(f"{len(rules)} rules")
PY
)"; then ok "statusRoute: GET /readyz alone goes to clearance-core-status (${out})"; else bad "statusRoute: ${out}"; fi
fi
new "${TMP}/st-core-none" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set versions.clearance.chart=0.67.0
render_ok "${TMP}/st-core-none" "dev core without statusRoute"
if [ ! -f "${TMP}/st-core-none/${RT}" ]; then bad "no statusRoute: ${RT} did not render"
elif grep -q 'clearance-core-status' "${TMP}/st-core-none/${RT}" "${TMP}/st-core-none/55-clearance/clearance-config/backend-tls.yaml" 2>/dev/null; then bad "no statusRoute: clearance-core-status is named"
else ok "no statusRoute: no /readyz route"; fi
new "${TMP}/st-core-old" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set versions.clearance.chart=0.66.0 --set clearance.statusRoute=true
out="$(python3 hack/check.py --cluster "${TMP}/st-core-old/cluster.yaml" 2>&1)" && bad "statusRoute on clearance chart 0.66.0 passed check" \
  || { grep -q 'statusRoute needs versions.clearance.chart 0.67.0' <<<"${out}" && ok "statusRoute on clearance chart 0.66.0 is refused by check" || bad "statusRoute, old chart: ${out}"; }

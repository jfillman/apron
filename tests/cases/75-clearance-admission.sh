# tests/cases/75-clearance-admission.sh (see tests/run.sh)
# group: render
# secs: 8
# W-40 (A-51 a): the gate's admission policies are the agent chart's own (admission.enabled), not a copy in 56-clearance-gate; Warn
# unless clearance.gate.enforce; the controller is named from clearance.gate.argocdServiceAccount; and `apron check` refuses the gate
# with no agent, since nothing else renders the policies.
PREV=ghcr.io/acme/clearance-wait@sha256:1111111111111111111111111111111111111111111111111111111111111111
i44 adm-warn --set "versions.clearance.previousWaitImage=${PREV}" --set versions.clearance.argocdAgentChart=0.74.0
render_ok "${TMP}/adm-warn" "gate and agent: the chart's admission policy"
AW="${TMP}/adm-warn/56-clearance-gate/agent/application.yaml"
expect "${TMP}/adm-warn" "admission" '!56-clearance-gate/admission.yaml'
has "${AW}" '^        admission:$' "admission: the agent's values carry admission"
has "${AW}" '^          enabled: true$' "admission: enabled"
has "${AW}" '^          applicationControllerServiceAccount: "argocd-apps/argocd-application-controller"$' "admission: the apps controller, <namespace>/<name>"
has "${AW}" "^          previousImage: \"${PREV}\"$" "admission: waitJob.previousImage is versions.clearance.previousWaitImage"
has "${AW}" '^          image: "ghcr.io/acme/clearance-wait@sha256:bbbb"$' "admission: waitJob.image is the pinned wait image"
if grep -q '^        gate:$' "${AW}"; then bad "admission: gate.enforce rendered without clearance.gate.enforce"; else ok "admission: Warn (no gate.enforce) by default"; fi
python3 hack/check.py --cluster "${TMP}/adm-warn/cluster.yaml" >/dev/null 2>&1 && ok "gate and agent: check passes" || bad "gate and agent: check refused it"
i44 adm-sa --set clearance.gate.argocdServiceAccount=argocd-x:the-controller
render_ok "${TMP}/adm-sa" "admission: a renamed apps controller"
has "${TMP}/adm-sa/56-clearance-gate/agent/application.yaml" '^          applicationControllerServiceAccount: "argocd-x/the-controller"$' "admission: the controller follows clearance.gate.argocdServiceAccount"
i44 adm-deny --set clearance.gate.enforce=true --set 'clearance.gate.agent.grantExpiry={enabled: true, mode: enforce}'
render_ok "${TMP}/adm-deny" "admission: enforce"
has "${TMP}/adm-deny/56-clearance-gate/agent/application.yaml" '^          enforce: true$' "admission: clearance.gate.enforce reaches the chart's gate.enforce (Deny)"
# check: the gate on without its agent.
new "${TMP}/adm-noagent" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme \
  --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${GATE_SET[@]}"
out="$(python3 hack/check.py --cluster "${TMP}/adm-noagent/cluster.yaml" 2>&1)" && bad "the gate without the agent passed check" \
  || { grep -qF 'clearance.gate.enabled needs the Clearance agent' <<<"${out}" && ok "the gate without the agent is refused by check" || bad "the gate without the agent: ${out}"; }

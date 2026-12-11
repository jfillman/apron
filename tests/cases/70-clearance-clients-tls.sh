# tests/cases/70-clearance-clients-tls.sh (see tests/run.sh)
# group: render
# secs: 15
# needs: ledger
# SEC-3a step 4 (plan a17-clearance-tls-rollout): the audit collector, the AWS collector and the agent move to https on their own,
# without clearance.gate.url (the plugin, the wait Job and the policy's pin keep it). Each setting is off by default: today's render.
echo "== 70. clearance clients: CA ConfigMap and https URLs without clearance.gate.url"
CS=https://clearance-core.clearance-system.svc:8443
AS=https://clearance-api.clearance-system.svc:8443
# The audit collector
new "${TMP}/ct-obs-off" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}"
render_ok "${TMP}/ct-obs-off" "collector, TLS settings off"
OO="${TMP}/ct-obs-off/57-clearance-observe/application.yaml"
has "${OO}" 'coreURL: "http://clearance-core[.]clearance-system[.]svc:8080"' "collector off: coreURL is clearance.gate.url's default, http"
if grep -qE 'tls:|caConfigMap' "${OO}"; then bad "collector off: a tls block rendered"; else ok "collector off: no tls block"; fi
new "${TMP}/ct-obs-on" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set clearance.observe.caConfigMap=hangar-cluster-ca --set "clearance.observe.coreURL=${CS}" --set versions.clearance.observeK8sChart=0.68.0
render_ok "${TMP}/ct-obs-on" "collector, CA and coreURL set"
OI="${TMP}/ct-obs-on/57-clearance-observe/application.yaml"
has "${OI}" "coreURL: \"${CS}\"" "collector on: coreURL is https 8443"
has "${OI}" '^        tls:$' "collector on: the chart's tls block"
has "${OI}" '^          caConfigMap: "hangar-cluster-ca"$' "collector on: tls.caConfigMap"
# clearance.gate.url does not move the collector when its own coreURL is set, and the reverse
new "${TMP}/ct-obs-gate" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set clearance.gate.url=http://clearance.hangar-dev.local --set "clearance.observe.coreURL=${CS}" --set clearance.observe.caConfigMap=hangar-cluster-ca
render_ok "${TMP}/ct-obs-gate" "collector coreURL beside a different gate.url"
has "${TMP}/ct-obs-gate/57-clearance-observe/application.yaml" "coreURL: \"${CS}\"" "collector: its own coreURL wins over clearance.gate.url"
new "${TMP}/ct-obs-nocm" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set "clearance.observe.coreURL=${CS}" --set versions.clearance.observeK8sChart=0.68.0
out="$(python3 hack/check.py --cluster "${TMP}/ct-obs-nocm/cluster.yaml" 2>&1)" && bad "collector https without caConfigMap passed check" \
  || { grep -qF "set clearance.observe.caConfigMap" <<<"${out}" && ok "collector: an https in-cluster coreURL without caConfigMap is refused by check" || bad "collector, https without CA: ${out}"; }
new "${TMP}/ct-obs-old" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set clearance.observe.caConfigMap=hangar-cluster-ca --set versions.clearance.observeK8sChart=0.65.0
out="$(python3 hack/check.py --cluster "${TMP}/ct-obs-old/cluster.yaml" 2>&1)" && bad "collector caConfigMap on chart 0.65.0 passed check" \
  || { grep -qF "observeK8sChart 0.66.0 or later" <<<"${out}" && ok "collector: caConfigMap on chart 0.65.0 is refused by check" || bad "collector, old chart: ${out}"; }
new "${TMP}/ct-obs-bad" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set "clearance.observe.caConfigMap=Bad Name"
out="$(python3 hack/render.py --cluster "${TMP}/ct-obs-bad/cluster.yaml" 2>&1 || true)"
grep -qF "clearance.observe.caConfigMap is" <<<"${out}" && ok "collector: a bad ConfigMap name is refused" || bad "collector, bad name: ${out}"
# The AWS collector
new "${TMP}/ct-aws-off" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "${AWS_SET[@]}" \
  --set clearance.tls.enabled=false   # SEC-3c: tls is on by default; false restores these http URLs
render_ok "${TMP}/ct-aws-off" "AWS collector, TLS settings off"
AO="${TMP}/ct-aws-off/58-clearance-observe-aws/application.yaml"
has "${AO}" 'apiURL: "http://clearance-api[.]clearance-system[.]svc:8080"' "AWS collector off: apiURL is the in-cluster http one"
has "${AO}" 'coreURL: "http://clearance-core[.]clearance-system[.]svc:8080"' "AWS collector off: coreURL is clearance.gate.url's default"
if grep -qE 'tls:|caConfigMap' "${AO}"; then bad "AWS collector off: a tls block rendered"; else ok "AWS collector off: no tls block"; fi
new "${TMP}/ct-aws-on" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "${AWS_SET[@]}" \
  --set clearance.observeAWS.caConfigMap=hangar-cluster-ca --set "clearance.observeAWS.apiURL=${AS}" --set "clearance.observeAWS.coreURL=${CS}" \
  --set versions.clearance.observeAWSChart=0.68.0
render_ok "${TMP}/ct-aws-on" "AWS collector, CA and URLs set"
AI="${TMP}/ct-aws-on/58-clearance-observe-aws/application.yaml"
has "${AI}" "apiURL: \"${AS}\"" "AWS collector on: apiURL is https 8443"
has "${AI}" "coreURL: \"${CS}\"" "AWS collector on: coreURL is https 8443"
has "${AI}" '^        tls:$' "AWS collector on: the chart's tls block"
has "${AI}" '^          caConfigMap: "hangar-cluster-ca"$' "AWS collector on: tls.caConfigMap"
new "${TMP}/ct-aws-old" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "${AWS_SET[@]}" \
  --set clearance.observeAWS.caConfigMap=hangar-cluster-ca --set versions.clearance.observeAWSChart=0.65.0
out="$(python3 hack/check.py --cluster "${TMP}/ct-aws-old/cluster.yaml" 2>&1)" && bad "AWS collector caConfigMap on chart 0.65.0 passed check" \
  || { grep -qF "observeAWSChart 0.66.0 or later" <<<"${out}" && ok "AWS collector: caConfigMap on chart 0.65.0 is refused by check" || bad "AWS collector, old chart: ${out}"; }
new "${TMP}/ct-aws-nocm" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "${AWS_SET[@]}" \
  --set "clearance.observeAWS.apiURL=${AS}" --set versions.clearance.observeAWSChart=0.68.0 --set 'clearance.observeAWS.caConfigMap=""'
out="$(python3 hack/check.py --cluster "${TMP}/ct-aws-nocm/cluster.yaml" 2>&1)" && bad "AWS collector https apiURL without caConfigMap passed check" \
  || { grep -qF "set clearance.observeAWS.caConfigMap" <<<"${out}" && ok "AWS collector: an https in-cluster apiURL without caConfigMap is refused by check" || bad "AWS collector, https without CA: ${out}"; }
# The agent: coreURL apart from clearance.gate.url (the wait Job's url and the policy's pin stay on it)
AG=(--fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${GATE_SET[@]}" --set clearance.gate.url=http://clearance.hangar-dev.local
  --set clearance.gate.hostAlias=192.0.2.1=clearance.hangar-dev.local --set 'clearance.gate.apps=[gate-api]' --set clearance.gate.agent.apiURL=http://clearance-api.hangar-dev.local
  --set 'clearance.gate.agent.projects=[gate-api]' --set 'clearance.gate.agent.protectedNamespaces=[app-gate-api-prod]'
  --set versions.clearance.argocdAgentImage=ghcr.io/acme/clearance-argocd-agent@sha256:cccc)
new "${TMP}/ct-ag-off" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${AG[@]}"
render_ok "${TMP}/ct-ag-off" "agent, coreURL unset"
AGO="${TMP}/ct-ag-off/56-clearance-gate/agent/application.yaml"
has "${AGO}" '^        coreURL: "http://clearance.hangar-dev.local"$' "agent off: coreURL is clearance.gate.url"
new "${TMP}/ct-ag-on" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${AG[@]}" \
  --set clearance.gate.caConfigMap=hangar-cluster-ca --set clearance.gate.agent.apiURL=https://clearance-api.hangar-dev.local:8443 \
  --set clearance.gate.agent.coreURL=https://clearance-core.hangar-dev.local:8443
render_ok "${TMP}/ct-ag-on" "agent, coreURL set"
AGI="${TMP}/ct-ag-on/56-clearance-gate/agent/application.yaml"
has "${AGI}" '^        coreURL: "https://clearance-core[.]hangar-dev[.]local:8443"$' "agent on: coreURL is https 8443"
has "${AGI}" '^          url: "http://clearance.hangar-dev.local"$' "agent on: the wait Job's url stays clearance.gate.url"
has "${AGI}" '^          caConfigMap: "hangar-cluster-ca"$' "agent on: tls.caConfigMap (clearance.gate.caConfigMap)"
if grep -q 'clearance-core.hangar-dev.local:8443' "${TMP}/ct-ag-on/56-clearance-gate/admission.yaml"; then bad "agent on: the admission policy's pinned URL moved"; else ok "agent on: the admission policy's pinned URL did not move"; fi
# A malformed value is named by check (not a traceback) where the client is on; where it is off, the render does not look at it (CodeRabbit on #357).
new "${TMP}/ct-bad-url" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set 'clearance.observe.coreURL=https://[' --set clearance.observe.caConfigMap=hangar-cluster-ca
out="$(python3 hack/check.py --cluster "${TMP}/ct-bad-url/cluster.yaml" 2>&1)" && bad "collector with a malformed coreURL passed check" \
  || { grep -qF "clearance.observe.coreURL is 'https://['" <<<"${out}" && ! grep -q Traceback <<<"${out}" && ok "collector: a malformed coreURL is named by check, no traceback" || bad "collector, malformed URL: ${out}"; }
new "${TMP}/ct-bad-cm" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set "clearance.observe.caConfigMap=Bad Name"
out="$(python3 hack/check.py --cluster "${TMP}/ct-bad-cm/cluster.yaml" 2>&1)" && bad "collector with a bad ConfigMap name passed check" \
  || { grep -qF "clearance.observe.caConfigMap is" <<<"${out}" && ok "collector: a bad ConfigMap name is named by check" || bad "collector, bad ConfigMap name: ${out}"; }
new "${TMP}/ct-off-bad" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev --set 'clearance.observe.coreURL=pending' \
  --set 'clearance.observeAWS.apiURL=pending' --set 'clearance.gate.agent.coreURL=pending' --set 'clearance.observeAWS.caConfigMap=Bad Name'
render_ok "${TMP}/ct-off-bad" "clients off with unset-looking settings: render ignores them"
# CodeRabbit round 2 on #357: a chart older than 0.66.0 is refused only where the collector is on; an uppercase scheme is refused.
new "${TMP}/ct-old-off" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev \
  --set clearance.observe.caConfigMap=hangar-cluster-ca --set versions.clearance.observeK8sChart=0.65.0 --set clearance.observeAWS.caConfigMap=hangar-cluster-ca --set versions.clearance.observeAWSChart=0.65.0
render_ok "${TMP}/ct-old-off" "collectors off, old chart pins: the CA settings are not looked at"
new "${TMP}/ct-upper" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set 'clearance.observe.coreURL=HTTPS://clearance-core.clearance-system.svc:8443'
out="$(python3 hack/check.py --cluster "${TMP}/ct-upper/cluster.yaml" 2>&1)" && bad "an uppercase scheme passed check" \
  || { grep -qF "a lowercase scheme" <<<"${out}" && ok "an uppercase URL scheme is refused by check" || bad "uppercase scheme: ${out}"; }
# CodeRabbit round 3 on #357: a URL with @@ would read as a leftover token (refused by name); a trailing-dot in-cluster host is still in-cluster.
new "${TMP}/ct-at" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set 'clearance.observe.coreURL=https://example.com/@@region@@'
out="$(python3 hack/check.py --cluster "${TMP}/ct-at/cluster.yaml" 2>&1)" && bad "a URL with @@ passed check" \
  || { grep -qF "clearance.observe.coreURL is" <<<"${out}" && ok "a URL with @@ is refused by check" || bad "@@ URL: ${out}"; }
new "${TMP}/ct-dot" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set "clearance.observe.coreURL=https://clearance-core.clearance-system.svc.:8443" --set versions.clearance.observeK8sChart=0.68.0
out="$(python3 hack/check.py --cluster "${TMP}/ct-dot/cluster.yaml" 2>&1)" && bad "a trailing-dot in-cluster host without a CA passed check" \
  || { grep -qF "set clearance.observe.caConfigMap" <<<"${out}" && ok "a trailing-dot in-cluster host without a CA is refused by check" || bad "trailing dot: ${out}"; }
# CodeRabbit round 4 on #357: a bad %-escape, the gate.url fallback's scheme case, the short service names, and the agent's private-CA rule.
OBSF=(--fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev)
new "${TMP}/ct-pct" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${OBSF[@]}" "${OBS_SET[@]}" --set 'clearance.observe.coreURL=https://example.com/a%zz'
out="$(python3 hack/check.py --cluster "${TMP}/ct-pct/cluster.yaml" 2>&1)" && bad "a bad %-escape passed check" \
  || { grep -qF "clearance.observe.coreURL is" <<<"${out}" && ok "a bad %-escape in a client URL is refused by check" || bad "%-escape: ${out}"; }
new "${TMP}/ct-short" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${OBSF[@]}" "${OBS_SET[@]}" \
  --set "clearance.observe.coreURL=https://clearance-core.clearance-system:8443" --set versions.clearance.observeK8sChart=0.68.0
out="$(python3 hack/check.py --cluster "${TMP}/ct-short/cluster.yaml" 2>&1)" && bad "a short in-cluster name without a CA passed check" \
  || { grep -qF "set clearance.observe.caConfigMap" <<<"${out}" && ok "a short in-cluster service name without a CA is refused by check" || bad "short name: ${out}"; }
new "${TMP}/ct-gateup" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${OBSF[@]}" "${OBS_SET[@]}" \
  --set "clearance.gate.url=HTTPS://clearance-core.clearance-system.svc:8443" --set versions.clearance.observeK8sChart=0.68.0
out="$(python3 hack/check.py --cluster "${TMP}/ct-gateup/cluster.yaml" 2>&1)" && bad "an uppercase-scheme gate.url fallback without a CA passed check" \
  || { grep -qF "set clearance.observe.caConfigMap" <<<"${out}" && ok "the gate.url fallback is classified by its scheme, any case" || bad "gate.url case: ${out}"; }
new "${TMP}/ct-agent-ca" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${AG[@]}" \
  --set clearance.gate.agent.coreURL=https://clearance-core.clearance-system.svc:8443
out="$(python3 hack/check.py --cluster "${TMP}/ct-agent-ca/cluster.yaml" 2>&1)" && bad "an in-cluster https agent coreURL without a CA passed check" \
  || { grep -qF "set clearance.gate.caConfigMap" <<<"${out}" && ok "the agent's in-cluster https coreURL without clearance.gate.caConfigMap is refused by check" || bad "agent CA: ${out}"; }
# CodeRabbit round 5 on #357: a malformed agent apiURL does not raise; the agent's rules apply only where the agent is rendered.
new "${TMP}/ct-agent-bad" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme "${AG[@]}" --set 'clearance.gate.agent.apiURL=https://['
out="$(python3 hack/check.py --cluster "${TMP}/ct-agent-bad/cluster.yaml" 2>&1 || true)"
if grep -q Traceback <<<"${out}"; then bad "a malformed agent apiURL raised: ${out}"; else ok "a malformed agent apiURL does not raise in check"; fi

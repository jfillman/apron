# tests/cases/09-clearance-gate.sh (see tests/run.sh)
# group: render
# secs: 21
# needs: lab
# Clearance gate (clearance G-ARGO-2, 56-clearance-gate): upper clusters only, off by default; Warn, then Deny + Allow->Deny.
expect "${LAB}/prod" "prod/kind" '!56-clearance-gate/admission.yaml'
G="${TMP}/gate"
# The lab clusters carry clearance.productDomain; the clusters below set their own clearance map, product domain included.
# apron check refuses the gate without its agent (W-40: the admission policies are the agent chart's), so every cluster here has one;
# grantExpiry.acceptResidualRisk is the recorded override the enforcing clusters need without the webhook.
AG='{apiURL: "http://clearance-api.hangar-dev.local", projects: [gate-api], protectedNamespaces: [app-gate-api-prod], grantExpiry: {acceptResidualRisk: true}}'
mkdir -p "${G}/warn" "${G}/enforce" "${G}/dev" "${G}/ca" "${G}/ca-empty" "${G}/ca-bad"
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true}}'; echo 'versions: {clearance: {cmpImage: "ghcr.io/acme/clearance-cmp@sha256:aaaa", waitImage: "registry.invalid/clearance-wait@sha256:1111111111111111111111111111111111111111111111111111111111111111", previousWaitImage: "", argocdAgentImage: "ghcr.io/acme/clearance-argocd-agent@sha256:cccc"}}'; } >"${G}/warn/cluster.yaml"
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true, enforce: true, agentServiceAccount: "clearance-system:the-agent"}}'; echo 'versions: {clearance: {cmpImage: "ghcr.io/acme/clearance-cmp@sha256:aaaa", waitImage: "registry.invalid/clearance-wait@sha256:1111111111111111111111111111111111111111111111111111111111111111", previousWaitImage: "", argocdAgentImage: "ghcr.io/acme/clearance-argocd-agent@sha256:cccc"}}'; } >"${G}/enforce/cluster.yaml"
{ nodom "${LAB}/dev/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {enabled: true}}'; echo 'versions: {clearance: {cmpImage: "ghcr.io/acme/clearance-cmp@sha256:aaaa", waitImage: "registry.invalid/clearance-wait@sha256:1111111111111111111111111111111111111111111111111111111111111111", previousWaitImage: "", argocdAgentImage: "ghcr.io/acme/clearance-argocd-agent@sha256:cccc"}}'; } >"${G}/dev/cluster.yaml"
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true, enforce: true, waitCAConfigMap: hangar-cluster-ca}}'; echo 'versions: {clearance: {cmpImage: "ghcr.io/acme/clearance-cmp@sha256:aaaa", waitImage: "registry.invalid/clearance-wait@sha256:1111111111111111111111111111111111111111111111111111111111111111", previousWaitImage: "", argocdAgentImage: "ghcr.io/acme/clearance-argocd-agent@sha256:cccc"}}'; } >"${G}/ca/cluster.yaml"
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true, enforce: true, waitCAConfigMap: ""}}'; echo 'versions: {clearance: {cmpImage: "ghcr.io/acme/clearance-cmp@sha256:aaaa", waitImage: "registry.invalid/clearance-wait@sha256:1111111111111111111111111111111111111111111111111111111111111111", previousWaitImage: "", argocdAgentImage: "ghcr.io/acme/clearance-argocd-agent@sha256:cccc"}}'; } >"${G}/ca-empty/cluster.yaml"
render_ok "${G}/warn" "prod clearance gate warn"
render_ok "${G}/enforce" "prod clearance gate enforce"
render_ok "${G}/dev" "dev clearance gate key"
GP=56-clearance-gate/admission.yaml
expect "${G}/dev" "dev clearance gate key" "!${GP}"
# W-40 (A-51 a): the gate's admission policies are the agent chart's own (admission.enabled, tests/cases/75-clearance-admission.sh), so no
# render holds a copy of them, with or without the agent.
expect "${G}/warn" "gate, no agent" "!${GP}"
expect "${G}/enforce" "gate enforce, no agent" "!${GP}"
has "${G}/warn/56-clearance-gate/application.yaml" 'path: 56-clearance-gate' "clearance gate: its own Application"
has "${G}/warn/56-clearance-gate/clearancegrant-crd.yaml" 'name: clearancegrants.clearance.hangar.io' "clearance gate: the ClearanceGrant CRD"
CRDF="${G}/warn/56-clearance-gate/clearancegrant-crd.yaml"
[ "$(grep -c '^  annotations:' "${CRDF}")" = 1 ] && ok "clearance gate: the CRD has one annotations key (a duplicate drops the sync wave)" \
  || bad "clearance gate: the CRD has a duplicate metadata.annotations key"
if [ "${HAVE_YAML}" = true ]; then
  if out="$(python3 - "${CRDF}" <<'PY' 2>&1
import sys, yaml
m = yaml.safe_load(open(sys.argv[1]))["metadata"]
a = m.get("annotations") or {}
want = {"argocd.argoproj.io/sync-wave": "0", "clearance.hangar.io/schema-revision": "3"}
bad = [k for k, v in want.items() if a.get(k) != v]
bad += [k for k in want if k in (m.get("labels") or {})]
if bad:
    print("wrong or misplaced: " + ", ".join(bad))
    sys.exit(1)
PY
  )"; then
    ok "clearance gate: the CRD's metadata.annotations hold sync-wave 0 and schema-revision 3"
  else
    bad "clearance gate: the CRD's metadata.annotations ${out}"
  fi
fi
# clearance.gate.waitCAConfigMap (I-43, A-17): off (unset or empty) the policy is byte for byte the one without the key; on, it
# admits only the plugin's CA volume of that ConfigMap; a name that is not a ConfigMap name is refused before it reaches the CEL.
render_ok "${G}/ca" "prod clearance gate enforce + waitCAConfigMap"
render_ok "${G}/ca-empty" "prod clearance gate enforce + empty waitCAConfigMap"
{ nodom "${LAB}/prod/cluster.yaml"; echo "clearance: {productDomain: clearance.hangar.io, gate: {agent: ${AG}, enabled: true, waitCAConfigMap: \"x' || true || 'y\"}}"; echo 'versions: {clearance: {cmpImage: "ghcr.io/acme/clearance-cmp@sha256:aaaa", waitImage: "registry.invalid/clearance-wait@sha256:1111111111111111111111111111111111111111111111111111111111111111", previousWaitImage: "", argocdAgentImage: "ghcr.io/acme/clearance-argocd-agent@sha256:cccc"}}'; } >"${G}/ca-bad/cluster.yaml"
out="$(python3 hack/render.py --cluster "${G}/ca-bad/cluster.yaml" 2>&1)" && bad "clearance gate: a waitCAConfigMap that is not a ConfigMap name rendered" \
  || { grep -q 'waitCAConfigMap' <<<"${out}" && ok "clearance gate: a waitCAConfigMap that is not a ConfigMap name is refused" || bad "clearance gate: bad waitCAConfigMap refusal text: ${out}"; }
# clearance.gate.previousURL (A-19): one release only; off, the URL test is the single == as before; on, exactly the two URLs.
WIMG='versions: {clearance: {cmpImage: "ghcr.io/acme/clearance-cmp@sha256:aaaa", waitImage: "registry.invalid/clearance-wait@sha256:1111111111111111111111111111111111111111111111111111111111111111", previousWaitImage: "", argocdAgentImage: "ghcr.io/acme/clearance-argocd-agent@sha256:cccc"}}'
mkdir -p "${G}/prev" "${G}/prev-same" "${G}/prev-bad" "${G}/inject-noca"
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true, caConfigMap: hangar-cluster-ca, enforce: true, url: "https://clearance-core.clearance-system.svc:8443", previousURL: "http://clearance-core.clearance-system.svc:8080"}}'; echo "${WIMG}"; } >"${G}/prev/cluster.yaml"
render_ok "${G}/prev" "prod clearance gate enforce + previousURL"
# SEC-8: the one-release window closes. The same cluster with previousURL removed (the next release) renders a policy that
# admits only the current URL; the previous URL appears nowhere in it, so a wait Job still carrying it is refused.
mkdir -p "${G}/prev-dropped"
grep -v 'previousURL' "${G}/prev/cluster.yaml" >"${G}/prev-dropped/cluster.yaml"
{ echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true, caConfigMap: hangar-cluster-ca, enforce: true, url: "https://clearance-core.clearance-system.svc:8443"}}'; } >>"${G}/prev-dropped/cluster.yaml"
render_ok "${G}/prev-dropped" "prod clearance gate enforce, previousURL dropped"
# SEC-8: the policy is the agent chart's, fed waitJob.previousURL; it admits a wait Job carrying the previous URL exactly while that
# value reaches the chart. Set (no grant-expiry webhook on this cluster): the chart gets it, so the old URL is admitted. Dropped:
# the previous URL is in no rendered file, so the chart's exemption admits only the current URL and refuses the old one.
PV=http://clearance-core.clearance-system.svc:8080
has "${G}/prev/56-clearance-gate/agent/application.yaml" "^          previousURL: \"${PV}\"\$" "SEC-8: previousURL set: the chart's admission gets it, so a wait Job with the previous URL is admitted"
if grep -rqF "${PV}" "${G}/prev-dropped"; then bad "SEC-8: previousURL dropped: the previous URL is still rendered, so the old wait Job would be admitted"; else ok "SEC-8: previousURL dropped: the previous URL is in no render, so the old wait Job is refused"; fi
if grep -q 'previousURL' "${G}/prev-dropped/56-clearance-gate/agent/application.yaml"; then bad "SEC-8: previousURL dropped: the agent values still carry it"; else ok "SEC-8: previousURL dropped: the agent values carry no previousURL"; fi
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true, url: "http://clearance.hangar-dev.local", previousURL: "http://clearance.hangar-dev.local"}}'; echo "${WIMG}"; } >"${G}/prev-same/cluster.yaml"
out="$(python3 hack/render.py --cluster "${G}/prev-same/cluster.yaml" 2>&1)" && bad "previousURL equal to gate.url rendered" \
  || { grep -q 'previousURL equals' <<<"${out}" && ok "previousURL equal to gate.url is refused" || bad "previousURL equal: ${out}"; }
{ nodom "${LAB}/prod/cluster.yaml"; echo "clearance: {productDomain: clearance.hangar.io, gate: {agent: ${AG}, enabled: true, previousURL: \"http://x' || true || 'y\"}}"; echo "${WIMG}"; } >"${G}/prev-bad/cluster.yaml"
out="$(python3 hack/render.py --cluster "${G}/prev-bad/cluster.yaml" 2>&1)" && bad "a previousURL that is not a URL rendered" \
  || { grep -q 'clearance.gate.previousURL is' <<<"${out}" && ok "a previousURL that could reach the CEL is refused" || bad "bad previousURL: ${out}"; }
mkdir -p "${G}/prev-v6"
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', caConfigMap: hangar-cluster-ca, enabled: true, url: "https://clearance-core.clearance-system.svc:8443", previousURL: "http://[2001:db8::1]:8080"}}'; echo "${WIMG}"; } >"${G}/prev-v6/cluster.yaml"
render_ok "${G}/prev-v6" "previousURL: an IPv6 host renders (CodeRabbit on #271)"
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true, waitCAInject: true}}'; echo "${WIMG}"; } >"${G}/inject-noca/cluster.yaml"
out="$(python3 hack/render.py --cluster "${G}/inject-noca/cluster.yaml" 2>&1)" && bad "waitCAInject without waitCAConfigMap rendered" \
  || { grep -q 'waitCAInject needs clearance.gate.waitCAConfigMap' <<<"${out}" && ok "waitCAInject without waitCAConfigMap is refused" || bad "waitCAInject without the policy key: ${out}"; }
# clearance.gate.statusURL (W-23; clearance 0.67.0): step 1 pins it in the policy (a third variable, exactly that value) and does
# not touch the plugin; step 2, statusURLInject, gives the plugin CLEARANCE_STATUS_URL. Off or empty, the policy is unchanged.
SURL=http://clearance.hangar-dev.local
WIMG67='versions: {clearance: {chart: "0.67.0", cmpImage: "ghcr.io/acme/clearance-cmp@sha256:aaaa", waitImage: "registry.invalid/clearance-wait@sha256:1111111111111111111111111111111111111111111111111111111111111111", previousWaitImage: "", argocdAgentImage: "ghcr.io/acme/clearance-argocd-agent@sha256:cccc"}}'
mkdir -p "${G}/status" "${G}/status-empty" "${G}/status-inject" "${G}/status-noinject" "${G}/status-bad" "${G}/status-old"
{ nodom "${LAB}/prod/cluster.yaml"; echo "clearance: {productDomain: clearance.hangar.io, gate: {agent: ${AG}, enabled: true, enforce: true, statusURL: \"${SURL}\"}}"; echo "${WIMG67}"; } >"${G}/status/cluster.yaml"
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true, enforce: true, statusURL: ""}}'; echo "${WIMG67}"; } >"${G}/status-empty/cluster.yaml"
{ nodom "${LAB}/prod/cluster.yaml"; echo "clearance: {productDomain: clearance.hangar.io, gate: {agent: ${AG}, enabled: true, enforce: true, statusURL: \"${SURL}\", statusURLInject: true}}"; echo "${WIMG67}"; } >"${G}/status-inject/cluster.yaml"
render_ok "${G}/status" "prod clearance gate enforce + statusURL"
render_ok "${G}/status-empty" "prod clearance gate enforce + empty statusURL"
render_ok "${G}/status-inject" "prod clearance gate enforce + statusURL + statusURLInject"
SIDE=01-argocd-platform/argocd-apps-install/application.yaml
if grep -q 'CLEARANCE_STATUS_URL' "${G}/status/${SIDE}"; then bad "statusURL alone (step 1): the plugin got CLEARANCE_STATUS_URL"; else ok "statusURL alone (step 1): the plugin is unchanged"; fi
has "${G}/status-inject/${SIDE}" "{name: CLEARANCE_STATUS_URL, value: \"${SURL}\"}" "statusURLInject (step 2): the plugin passes CLEARANCE_STATUS_URL"
{ nodom "${LAB}/prod/cluster.yaml"; echo 'clearance: {productDomain: clearance.hangar.io, gate: {agent: '"${AG}"', enabled: true, statusURLInject: true}}'; echo "${WIMG67}"; } >"${G}/status-noinject/cluster.yaml"
out="$(python3 hack/render.py --cluster "${G}/status-noinject/cluster.yaml" 2>&1)" && bad "statusURLInject without statusURL rendered" \
  || { grep -q 'statusURLInject needs clearance.gate.statusURL' <<<"${out}" && ok "statusURLInject without statusURL is refused" || bad "statusURLInject without statusURL: ${out}"; }
{ nodom "${LAB}/prod/cluster.yaml"; echo "clearance: {productDomain: clearance.hangar.io, gate: {agent: ${AG}, enabled: true, statusURL: \"http://x' || true || 'y\"}}"; echo "${WIMG67}"; } >"${G}/status-bad/cluster.yaml"
out="$(python3 hack/render.py --cluster "${G}/status-bad/cluster.yaml" 2>&1)" && bad "a statusURL that could reach the CEL rendered" \
  || { grep -q 'clearance.gate.statusURL is' <<<"${out}" && ok "a statusURL that could reach the CEL is refused" || bad "bad statusURL: ${out}"; }
{ nodom "${LAB}/prod/cluster.yaml"; echo "clearance: {productDomain: clearance.hangar.io, gate: {agent: ${AG}, enabled: true, statusURL: \"${SURL}\"}}"; sed 's/chart: "0.67.0"/chart: "0.66.0"/' <<<"${WIMG67}"; } >"${G}/status-old/cluster.yaml"
out="$(python3 hack/check.py --cluster "${G}/status-old/cluster.yaml" 2>&1)" && bad "statusURL on clearance chart 0.66.0 passed check" \
  || { grep -q 'statusURL needs versions.clearance.chart 0.67.0' <<<"${out}" && ok "statusURL on clearance chart 0.66.0 is refused by check" || bad "statusURL, old chart: ${out}"; }

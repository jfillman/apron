# tests/cases/76-gateway-preflight.sh (see tests/run.sh)
# group: render
# secs: 6
# needs: eks go-gateway
echo "== 3e. Preflight on the Go gateway (autopilot.gateway.go.preflight): opt-in, off renders what it did"
# The base is 45's Go cluster (${K}/go); off/ is it unchanged, on/ and aud/ add the preflight block.
PFC="55-autopilot/gateway"
GC="50-glidepath/glidepath-catalog/application.yaml"
CC="55-clearance/clearance/application.yaml"
pfcfg() { printf 'autopilot: {gateway: {go: {preflight: {%s}}}}' "$*"; }
PFON='enabled: true, onBehalfOf: "user:alice", namespaces: [app-a-cicd, app-b-cicd]'
mkdir -p "${K}/pfoff" "${K}/pfon" "${K}/pfaud"
cp "${K}/go/cluster.yaml" "${K}/pfoff/cluster.yaml"
python3 tests/merge_yaml.py "${K}/go/cluster.yaml" "$(pfcfg "${PFON}")" >"${K}/pfon/cluster.yaml"
python3 tests/merge_yaml.py "${K}/go/cluster.yaml" "$(pfcfg "${PFON}, clearanceAuditor: true")" >"${K}/pfaud/cluster.yaml"
render_ok "${K}/pfoff" "go, preflight unset"
render_ok "${K}/pfon" "go, preflight on"
render_ok "${K}/pfaud" "go, preflight on with clearanceAuditor"

# Off: the same bytes as 45's render of the same cluster, and none of the preflight settings.
if diff -r -x cluster.yaml -x '.apron*' "${K}/go" "${K}/pfoff" >"${TMP}/pfoff.diff"; then ok "preflight unset renders byte for byte what 45 rendered"
else bad "preflight unset differs from 45's render: $(head -5 "${TMP}/pfoff.diff")"; fi
if grep -q 'agentPreflight' "${K}/pfoff/${GC}"; then bad "off: the catalog got agentPreflight"; else ok "off: no agentPreflight in the catalog"; fi
if grep -rq 'pipeline-runner' "${K}/pfoff/${PFC}/gateway-go.yaml"; then bad "off: pipeline-runner among the gateway's delegates"; else ok "off: no pipeline-runner delegate"; fi
if grep -q 'autopilot-gateway-client' "${K}/pfoff/${PFC}/networkpolicy.yaml"; then bad "off: the ingress rule rendered"; else ok "off: no preflight ingress rule"; fi
if grep -E '^ *auditors:' "${K}/pfoff/${CC}" | grep -q 'autopilot-system/autopilot-gateway'; then bad "off: the gateway is a Clearance auditor"; else ok "off: the gateway is not a Clearance auditor"; fi

# On: the catalog's values, the delegates (serve only), the ingress rule; the auditor only with clearanceAuditor.
has "${K}/pfon/${GC}" 'gatewayUrl: "http://autopilot-gateway\.autopilot-system\.svc:8080"' "on: agentPreflight.gatewayUrl is the gateway's Service"
has "${K}/pfon/${GC}" '^ +audience: autopilot$' "on: agentPreflight.audience is autopilot, said explicitly"
has "${K}/pfon/${GC}" 'onBehalfOf: "user:alice"' "on: agentPreflight.onBehalfOf"
has "${K}/pfon/${PFC}/gateway-go.yaml" 'name: AUTOPILOT_DELEGATES, value: "[^"]*,app-a-cicd/pipeline-runner,app-b-cicd/pipeline-runner"' "on: serve's delegates end with each namespace's pipeline-runner"
if grep -q 'pipeline-runner' "${K}/pfon/${PFC}/autopilot-api-go.yaml"; then bad "on: the read API got the pipeline-runner delegates"; else ok "on: the read API's delegates are unchanged"; fi
if python3 - "${K}/pfon/${PFC}/networkpolicy.yaml" <<'PY'
import sys, yaml
pol = {d["metadata"]["name"]: d for d in yaml.safe_load_all(open(sys.argv[1])) if d}["autopilot-gateway"]
want = {"namespaceSelector": {"matchExpressions": [{"key": "kubernetes.io/metadata.name", "operator": "In", "values": ["app-a-cicd", "app-b-cicd"]}]},
        "podSelector": {"matchLabels": {"hangar.io/autopilot-gateway-client": "agent-preflight"}}}
rules = [r for r in pol["spec"]["ingress"] if want in r.get("from", [])]
sys.exit(0 if len(rules) == 1 and rules[0]["from"] == [want] and rules[0]["ports"] == [{"protocol": "TCP", "port": 8080}] else 1)
PY
then ok "on: the gateway admits the preflight Task's pods from the named namespaces on 8080, and nothing more"; else bad "on: the preflight ingress rule is wrong"; fi
if grep -E '^ *auditors:' "${K}/pfon/${CC}" | grep -q 'autopilot-system/autopilot-gateway'; then bad "on without clearanceAuditor: the gateway is a Clearance auditor"
else ok "on without clearanceAuditor: the gateway is not a Clearance auditor"; fi
if grep -E '^ *auditors:' "${K}/pfaud/${CC}" | grep -q '"autopilot-system/autopilot-gateway"\]'; then ok "clearanceAuditor: the gateway's principal ends Clearance's auditors"
else bad "clearanceAuditor: the gateway is not among Clearance's auditors ($(grep -E '^ *auditors:' "${K}/pfaud/${CC}"))"; fi
# on/ and aud/ differ only in the auditors line
n="$(diff -r -x cluster.yaml -x '.apron*' "${K}/pfon" "${K}/pfaud" | grep -c '^[<>]')"
[ "${n}" = 2 ] && ok "clearanceAuditor changes only the auditors line" || bad "clearanceAuditor changed ${n} lines"

# clearanceSessionReader (clearance chart 0.76.0+): the gateway is a session reader and not an auditor. rdbase/ is on/ with that chart.
mkdir -p "${K}/rdbase" "${K}/pfrd"
python3 tests/merge_yaml.py "${K}/pfon/cluster.yaml" 'versions: {clearance: {chart: 0.76.0}}' >"${K}/rdbase/cluster.yaml"
python3 tests/merge_yaml.py "${K}/rdbase/cluster.yaml" "$(pfcfg 'clearanceSessionReader: true')" >"${K}/pfrd/cluster.yaml"
render_ok "${K}/rdbase" "go, preflight on with chart 0.76.0"
render_ok "${K}/pfrd" "go, preflight on with clearanceSessionReader"
if grep -q 'sessionReaders' "${K}/pfon/${CC}" "${K}/pfaud/${CC}" "${K}/rdbase/${CC}"; then bad "without clearanceSessionReader: sessionReaders rendered"
else ok "without clearanceSessionReader: no sessionReaders key, at either chart version"; fi
has "${K}/pfrd/${CC}" '^ +sessionReaders: \["autopilot-system/autopilot-gateway"\]$' "clearanceSessionReader: the gateway is a Clearance session reader"
if grep -E '^ *auditors:' "${K}/pfrd/${CC}" | grep -q 'autopilot-system/autopilot-gateway'; then bad "clearanceSessionReader: the gateway is a Clearance auditor too"
else ok "clearanceSessionReader: the gateway is not a Clearance auditor"; fi

# The refusals
refuse "clearanceSessionReader with a chart before 0.76.0" "${K}/go" 'versions: {clearance: {chart: 0.75.0}}' "$(pfcfg "${PFON}, clearanceSessionReader: true")"
refuse "clearanceSessionReader with clearanceAuditor" "${K}/rdbase" "$(pfcfg 'clearanceSessionReader: true, clearanceAuditor: true')"
refuse "clearanceSessionReader with the gateway among extraAuditors" "${K}/rdbase" "$(pfcfg 'clearanceSessionReader: true')" 'clearance: {extraAuditors: ["autopilot-system/*"]}'
refuse "clearanceSessionReader without enabled" "${K}/go" 'versions: {clearance: {chart: 0.76.0}}' "$(pfcfg 'clearanceSessionReader: true')"
refuse "preflight on without onBehalfOf" "${K}/go" "$(pfcfg 'enabled: true, namespaces: [app-a-cicd]')"
refuse "preflight on behalf of a service principal" "${K}/go" "$(pfcfg 'enabled: true, onBehalfOf: "app-a-cicd/pipeline-runner", namespaces: [app-a-cicd]')"
refuse "preflight with no namespaces" "${K}/go" "$(pfcfg 'enabled: true, onBehalfOf: "user:alice", namespaces: []')"
refuse "preflight with a glob namespace" "${K}/go" "$(pfcfg 'enabled: true, onBehalfOf: "user:alice", namespaces: ["app-*-cicd"]')"
refuse "preflight with a namespace twice" "${K}/go" "$(pfcfg 'enabled: true, onBehalfOf: "user:alice", namespaces: [app-a-cicd, app-a-cicd]')"
refuse "preflight enabled that is not a bool" "${K}/go" "$(pfcfg 'enabled: "yes", onBehalfOf: "user:alice", namespaces: [app-a-cicd]')"
refuse "an unknown preflight key" "${K}/go" "$(pfcfg "${PFON}, audience: autopilot")"
refuse "clearanceAuditor without enabled" "${K}/go" "$(pfcfg 'clearanceAuditor: true')"
refuse "preflight with the Python gateway" "${K}/go" "autopilot: {gateway: {implementation: python, go: {preflight: {${PFON}}}}}"

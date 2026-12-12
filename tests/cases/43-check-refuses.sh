# tests/cases/43-check-refuses.sh (see tests/run.sh)
# group: render
# secs: 12
# needs: lab gate-agent targets
echo "== 3. check refuses"
python3 hack/check.py --cluster "${LAB}/dev/cluster.yaml" >/dev/null && ok "lab dev passes" || bad "lab dev fails check"
echo "== 1c-4c. clearance core's startup budget (clearance.core.startupSeconds, chart default when unset)"
new "${TMP}/sus-on" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set clearance.core.startupSeconds=900
render_ok "${TMP}/sus-on" "core startupSeconds on"
python3 hack/check.py --cluster "${TMP}/sus-on/cluster.yaml" >/dev/null && ok "core startupSeconds on passes check" || bad "core startupSeconds on fails check"
has "${TMP}/sus-on/${CA}" '^          startupSeconds: 900$' "core startupSeconds on: the chart's core.startupSeconds is 900"
if grep -rq 'startupSeconds' "${LAB}/dev" "${LAB}/prod"; then bad "core startupSeconds default: rendered"; else ok "core startupSeconds default: not rendered (chart default)"; fi
echo "== 1c-4d. clearance core's resources (clearance.core.resources over Apron's defaults)"
new "${TMP}/res-on" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set clearance.core.resources.requests.cpu=500m --set clearance.core.resources.limits.memory=512Mi
render_ok "${TMP}/res-on" "core resources on"
python3 hack/check.py --cluster "${TMP}/res-on/cluster.yaml" >/dev/null && ok "core resources on passes check" || bad "core resources on fails check"
has "${TMP}/res-on/${CA}" '^          resources: \{requests: \{cpu: 500m\}, limits: \{memory: 512Mi\}\}$' "core resources on: only the set keys (cpu request, memory limit)"
if grep -q '^          resources: ' "${LAB}/dev/${CA}"; then bad "core resources default: rendered"; else ok "core resources default: not rendered (chart defaults)"; fi
# core stays a mapping in every render: an empty `core:` is null, which Helm reads as deleting the chart's core defaults.
for f in "${LAB}/dev/${CA}" "${TMP}/res-on/${CA}" "${TMP}/sus-on/${CA}"; do
  if python3 - "$f" <<'PY'
import sys, yaml
def walk(o):
    if isinstance(o, dict):
        if "valuesObject" in o:
            yield o["valuesObject"]
        for x in o.values():
            yield from walk(x)
    elif isinstance(o, list):
        for x in o:
            yield from walk(x)
vals = [v for d in yaml.safe_load_all(open(sys.argv[1])) for v in walk(d)]
sys.exit(0 if vals and all(isinstance(v.get("core"), dict) for v in vals) else 1)
PY
  then ok "core is a mapping in ${f#${TMP}/}"; else bad "core is not a mapping (null deletes the chart's defaults) in ${f#${TMP}/}"; fi
done
# A cluster that pins an older chart is checked against that chart's defaults (256Mi limit before 0.64.0), not 0.64.0's.
d="$(mktemp -d "${TMP}/oldchart-XXXXXX")"
python3 tests/merge_yaml.py "${LAB}/dev/cluster.yaml" 'versions: {clearance: {chart: 0.63.0}}' 'clearance: {core: {resources: {limits: {memory: 96Mi}}}}' >"${d}/cluster.yaml" 2>/dev/null
if python3 hack/check.py --cluster "${d}/cluster.yaml" >/dev/null 2>&1; then ok "chart 0.63.0 with a 96Mi limit passes (its 64Mi request fits)"; else bad "chart 0.63.0 with a 96Mi limit refused"; fi

python3 hack/check.py --cluster "${LAB}/prod/cluster.yaml" >/dev/null && ok "lab prod passes" || bad "lab prod fails check"
P="${LAB}/prod"
D="${LAB}/dev"
refuse "web on over http" "${D}" 'clearance: {web: {enabled: true}}' 'gateway: {scheme: http}'
refuse "a coverage cache over 300 seconds" "${D}" 'clearance: {api: {coverageCacheSeconds: 301}}'
refuse "a core startupSeconds over 3600" "${D}" 'clearance: {core: {startupSeconds: 3601}}'
refuse "a core startupSeconds that is not a whole number" "${D}" 'clearance: {core: {startupSeconds: "15m"}}'
refuse "a core resources key other than requests and limits" "${D}" 'clearance: {core: {resources: {burst: {cpu: 1}}}}'
refuse "a core resources entry other than cpu and memory" "${D}" 'clearance: {core: {resources: {requests: {gpu: 1}}}}'
refuse "a core cpu request that is not a quantity" "${D}" 'clearance: {core: {resources: {requests: {cpu: "half"}}}}'
refuse "a core memory request above the default limit" "${D}" 'clearance: {core: {resources: {requests: {memory: 1Gi}}}}'
# The core's opt-in metrics listener and alerts (clearance 0.65.0): nothing renders unless cluster.yaml sets them; set, only the set keys.
refuse "core alerts enabled without a metrics listener" "${D}" 'clearance: {core: {alerts: {enabled: true}}}'
refuse "core alerts enabled with CLEARANCE_VERIFY_INTERVAL in the core's extraEnv" "${D}" 'clearance: {core: {metricsListen: ":9090", extraEnv: [{name: CLEARANCE_VERIFY_INTERVAL, value: 12h}], alerts: {enabled: true}}}'
refuse "a core metricsListen without a port" "${D}" 'clearance: {core: {metricsListen: "localhost"}}'
refuse "core alerts with an unknown key" "${D}" 'clearance: {core: {metricsListen: ":9090", alerts: {enabled: true, severity: page}}}'
refuse "core alerts verifiedStaleAfter with two units" "${D}" 'clearance: {core: {metricsListen: ":9090", alerts: {enabled: true, verifiedStaleAfter: 1h30m}}}'
refuse "core alerts verifiedStaleAfter not longer than the verify interval" "${D}" 'clearance: {core: {metricsListen: ":9090", alerts: {enabled: true, verifiedStaleAfter: 24h}}}'
echo "== 1c-4e. clearance core's alerts (clearance.core.metricsListen, clearance.core.alerts)"
new "${TMP}/alerts-on" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set clearance.core.metricsListen=:9090 --set clearance.core.alerts.enabled=true --set clearance.core.alerts.labels.release=prom --set clearance.core.alerts.verifiedStaleAfter=72h
render_ok "${TMP}/alerts-on" "core alerts on"
python3 hack/check.py --cluster "${TMP}/alerts-on/cluster.yaml" >/dev/null && ok "core alerts on passes check" || bad "core alerts on fails check"
has "${TMP}/alerts-on/${CA}" '^          metricsListen: ":9090"$' "core alerts on: the chart's core.metricsListen"
has "${TMP}/alerts-on/${CA}" '^          alerts: \{enabled: true, labels: \{"release": "prom"\}, verifiedStaleAfter: "72h"\}$' "core alerts on: only the keys set"
if grep -rqE 'metricsListen|alerts:' "${LAB}/dev/${CA}" "${LAB}/prod/${CA}"; then bad "core alerts default: rendered"; else ok "core alerts default: nothing rendered"; fi
# A-27 (c): who may scrape the core. Unset with components.observability on, Apron's own Prometheus; the alerts' labels stay as set.
has "${TMP}/alerts-on/${CA}" '^            metricsFrom: \[\{"namespaceSelector": \{"matchLabels": \{"kubernetes.io/metadata.name": "observability"\}\}, "podSelector": \{"matchLabels": \{"app.kubernetes.io/name": "prometheus"\}\}\}\]$' "core alerts on: metricsFrom defaults to Apron's Prometheus"
if grep -qE 'metricsFrom' "${LAB}/dev/${CA}" "${LAB}/prod/${CA}"; then bad "core metricsFrom default: rendered without metricsListen"; else ok "core metricsFrom: nothing rendered without metricsListen"; fi
new "${TMP}/alerts-nolabels" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set clearance.core.metricsListen=:9090 --set clearance.core.alerts.enabled=true \
  --set 'clearance.core.metricsFrom=[{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: monitoring}}}]'
render_ok "${TMP}/alerts-nolabels" "core alerts, own metricsFrom, no labels"
has "${TMP}/alerts-nolabels/${CA}" '^            metricsFrom: \[\{"namespaceSelector": \{"matchLabels": \{"kubernetes.io/metadata.name": "monitoring"\}\}\}\]$' "core metricsFrom: the cluster's own peers, as given"
has "${TMP}/alerts-nolabels/${CA}" '^          alerts: \{enabled: true, labels: \{"release": "kube-prometheus-stack"\}\}$' "core alerts on, no labels, own observability: the rule selector's label"
refuse "core alerts with metricsFrom: []" "${D}" 'clearance: {core: {metricsListen: ":9090", alerts: {enabled: true}, metricsFrom: []}}'
refuse "core alerts with nobody allowed to scrape" "${D}" 'components: {observability: false}' 'clearance: {core: {metricsListen: ":9090", alerts: {enabled: true}}}'
refuse "a core metricsFrom peer with an unknown key" "${D}" 'clearance: {core: {metricsListen: ":9090", metricsFrom: [{namespace: observability}]}}'
refuse "a core metricsFrom that is not a list" "${D}" 'clearance: {core: {metricsListen: ":9090", metricsFrom: {namespaceSelector: {}}}}'
refuse "a coverage cache that is not a whole number" "${D}" 'clearance: {api: {coverageCacheSeconds: "30s"}}'
# Slack refusals: each case is built from the working Slack cluster with one --set changed (the keys sit in a block cluster.yaml
# already has, so refuse() above, which appends a second top-level key, cannot reach them), and must be refused for the stated reason.
slack_refuse() { # slack_refuse LABEL WANT-IN-MESSAGE [--set k=v ...]   (SLACK_NODNS=1: without the dns01 block)
  local label="$1" want="$2"; shift 2
  local d base=("${SLACK_COMMON[@]}" "${SLACK_DNS[@]}")
  d="$(mktemp -d "${TMP}/slack-refuse-XXXXXX")"
  [ -n "${SLACK_NODNS:-}" ] && base=("${SLACK_COMMON[@]}")
  new "${d}" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "${base[@]}" "$@"
  if python3 hack/check.py --cluster "${d}/cluster.yaml" >/dev/null 2>"${d}/err"; then
    bad "check accepted: ${label}"
  elif grep -qF -- "${want}" "${d}/err"; then
    ok "refuses ${label}: $(head -1 "${d}/err" | cut -c8-110)"
  else
    bad "refused ${label}, but not for '${want}': $(head -1 "${d}/err")"
  fi
  if python3 hack/render.py --cluster "${d}/cluster.yaml" --out "${d}/out" >/dev/null 2>&1; then bad "render accepted: ${label}"; else ok "render refuses it too: ${label}"; fi
}
slack_refuse "slack on without a publicUrl" "clearance.slack.publicUrl is required" --set clearance.slack.publicUrl=
slack_refuse "slack on with an http publicUrl" "clearance.slack.publicUrl is required" --set clearance.slack.publicUrl=http://slack.clearance.example.com
slack_refuse "slack on with a publicUrl whose port is not a number" "clearance.slack.publicUrl is required" --set clearance.slack.publicUrl=https://slack.clearance.example.com:abc
slack_refuse "slack on with a publicUrl that has a path" "clearance.slack.publicUrl is required" --set clearance.slack.publicUrl=https://slack.clearance.example.com/link
slack_refuse "slack on without slackClientId" "clearance.slack.slackClientId is required" --set clearance.slack.slackClientId=
slack_refuse "slack on with an unknown transport" "clearance.slack.transport must be" --set clearance.slack.transport=webhook
slack_refuse "slack routes by channel name" "must be a Slack channel id" --set 'clearance.slack.routes.security=#security'
slack_refuse "slack routes with a misspelled key" "is not a route" --set clearance.slack.routes.secuirty=C0123456789
slack_refuse "slack webUrl without {id}" "clearance.slack.webUrl must be" --set clearance.slack.webUrl=https://clearance.example.com/changes
slack_refuse "slack on the old chart (no slack.*)" "versions.clearance.chart 0.47.1 or later" --set versions.clearance.chart=0.47.0
slack_refuse "slack without an image digest" "versions.clearance.slackImageDigest" --set versions.clearance.slackImageDigest=
slack_refuse "slack without Clearance" "needs components.clearance" --set components.clearance=false
slack_refuse "slack without people" "needs clearance.people" --set 'clearance.people=[]'
slack_refuse "slack dns01 without a hosted zone" "hostedZoneID is required" --set clearance.slack.tls.dns01.hostedZoneID=
slack_refuse "slack dns01 without an ACME email" "dns01.email is required" --set clearance.slack.tls.dns01.email=
slack_refuse "slack dns01 keyless without a role" "dns01.roleARN is required" --set clearance.slack.tls.dns01.roleARN=
slack_refuse "slack dns01 with an unknown auth" "dns01.auth must be" --set clearance.slack.tls.dns01.auth=password
slack_refuse "slack with an unknown tls mode" "tls.mode must be" --set clearance.slack.tls.mode=acme-http
slack_refuse "slack dns01 without cert-manager" "needs components.certManager" --set components.certManager=false
slack_refuse "slack dns01 behind a load balancer's TLS (https gateway)" "use tls.mode: gateway-existing" --set gateway.scheme=https
SLACK_NODNS=1 slack_refuse "slack gateway-existing on a plain-http gateway" "use tls.mode: dns01-route53"
slack_refuse "slack idp.hostAlias that is not an IP" "idp.hostAlias must be an IP" --set clearance.slack.idp.hostAlias=dex.example.com
slack_refuse "slack idp.cidrs that is not a CIDR" "idp.cidrs is a list of CIDRs" --set 'clearance.slack.idp.cidrs=[dex.example.com]'
refuse "web on without a gateway scheme" "${D}" 'clearance: {web: {enabled: true}}'
refuse "web idpCidrs that is not a CIDR" "${D}" 'clearance: {web: {idpCidrs: [dex.example.com]}}'
refuse "web idpCidrs with a slash that is not a CIDR" "${D}" 'clearance: {web: {idpCidrs: [dex.example.com/x]}}'
refuse "an invalid name" "${D}" 'name: Hangar_Dev'
refuse "a name longer than 63" "${D}" "name: $(printf 'a%.0s' {1..64})"
refuse "no scm owner" "${P}" 'scm: {owner: ""}'
refuse "an unknown runtime" "${P}" 'runtime: {type: minikube}'
refuse "the ledger without a witness" "${D}" 'clearance: {ledger: {enabled: true}}'
refuse "a ledger witness listed by the log's own key (not a cosignature key)" "${D}" 'clearance: {ledger: {enabled: true, witnesses: [{name: w, vkey: "hangarplatform.dev/clearance/hangar-dev+108edc37+AetdxRXum9f4nBr0a6ahyidBM9om7vJErTsu6/TYqQkc", url: "http://w.local"}]}}'
refuse "a ledger witness key with a bad hash" "${D}" 'clearance: {ledger: {enabled: true, witnesses: [{name: w, vkey: "hangarplatform.dev/witness/hangar-prod+df3c5654+BFmnD24M4mdUFnMP9nWpmurlGFfwfX3QK3zYcpjFtlEW", url: "http://w.local"}]}}'
refuse "the witness on a lower-zone cluster" "${D}" 'clearance: {witness: {enabled: true, name: w, logsVkeys: ["hangarplatform.dev/clearance/hangar-dev+108edc37+AetdxRXum9f4nBr0a6ahyidBM9om7vJErTsu6/TYqQkc"]}}'
refuse "the witness listing a cosignature key as a log" "${P}" 'clearance: {witness: {enabled: true, name: w, logsVkeys: ["hangarplatform.dev/witness/hangar-prod+df3c5653+BFmnD24M4mdUFnMP9nWpmurlGFfwfX3QK3zYcpjFtlEW"]}}'
refuse "providerGithub off the control plane" "${P}" 'components: {crossplane: {providerGithub: true}}'
refuse "glidepath off the control plane" "${P}" 'components: {glidepath: true}'
refuse "autopilot off the control plane" "${P}" 'components: {autopilot: true}'
refuse "scope full off the control plane" "${P}" 'components: {serviceCatalog: {enabled: true, scope: full}}'
refuse "signing.managedKeys: 1 (not a boolean)" "${D}" 'signing: {managedKeys: 1}'
refuse "signing.managedKeys off the control plane" "${P}" 'signing: {managedKeys: true}'
refuse "signing.trustedRoot off the control plane" "${P}" 'signing: {trustedRoot: true}'
refuse "keyless attestation off the control plane" "${P}" 'clearance: {attestation: {keyless: true}}'
refuse "keyless attestation without Clearance" "${D}" 'components: {clearance: false}' 'clearance: {attestation: {keyless: true}}'
refuse "targets publishers of a cluster the core does not trust" "${TMP}/tgt-bad" 'clearance: {targets: {enabled: true, publishers: [{cluster: other-prod}]}}'
refuse "ownedProject.create without the gate's agent" "${LAB}/dev" 'clearance: {gate: {agent: {ownedProject: {create: true}}}}'
refuse "targets on without a core" "${TMP}/gate-agent" 'components: {clearance: false}' 'clearance: {targets: {enabled: true}, gate: {url: ""}}'
refuse "autopilot.hardenedRuntime on kiac (no gVisor there)" "${D}" 'autopilot: {hardenedRuntime: gvisor}'
refuse "an unknown autopilot.hardenedRuntime" "${D}" 'autopilot: {hardenedRuntime: kata}'
refuse "autopilot.hardenedRuntime without autopilot" "${P}" 'autopilot: {hardenedRuntime: gvisor}'
refuse "autopilot without the full catalog" "${D}" 'components: {serviceCatalog: {enabled: true, scope: attached-tier-only}}'
refuse "a control plane in the upper zone" "${D}" 'zone: upper'
refuse "an unknown role" "${P}" 'roles: [workloads, gateway]'
refuse "an Infisical consumer without the catalog" "${P}" 'components: {serviceCatalog: {enabled: false}}'
refuse "Infisical on a non-control-plane cluster" "${P}" 'infisical: {host: true}'
refuse "the default issuer" "${D}" 'issuer: https://kubernetes.default.svc.cluster.local'
refuse "an issuer not ending in the name" "${D}" 'issuer: https://hangarplatform.dev/oidc/other'
refuse "a plain-http issuer" "${D}" 'issuer: http://hangarplatform.dev/oidc/hangar-dev'
refuse "towerAccessHub without tower.cluster" "${D}" 'tower: {cluster: ""}'
refuse "a tower.audience with a space" "${D}" 'tower: {audience: "not an audience"}'
refuse "a boolean tower.audience" "${D}" 'tower: {audience: false}'
refuse "an empty tower.audience" "${D}" 'tower: {audience: ""}'
refuse "an existing context that is not the name" "${P}" 'runtime: {type: existing, existing: {context: kind-old}}'
refuse "kind with a LoadBalancer Traefik" "${P}" 'traefik: {serviceType: LoadBalancer}'
refuse "kiac's own gateway" "${D}" 'runtime: {type: kiac, kiac: {gateway: true}}'
refuse "cloudTargets without an AWS account" "${D}" 'components: {cloudTargets: true}'
refuse "backstage and towerAccess together" "${P}" 'components: {backstage: true}'
refuse "a missing generated password" "${D}" 'generated: {}'
refuse "a consumer without fleet.hub" "${P}" 'fleet: {hub: ""}'
# fleet file rules
F="${TMP}/fleet.yaml"
cat >"${F}" <<'EOF'
clusters:
  - {name: hangar-dev, zone: lower, roles: [control-plane, workloads], airframe: {infisicalHost: true}}
  - {name: other, zone: lower, roles: [control-plane], airframe: {infisicalHost: true}}
  - {name: hangar-prod, zone: upper, roles: [workloads]}
EOF
errs="$(python3 hack/check.py --cluster "${D}/cluster.yaml" --fleet "${F}" 2>&1)"
for want in 'scm: \{owner' 'exactly one control-plane' 'exactly one airframe.infisicalHost' 'relaySecretName'; do
  grep -qE "${want}" <<<"${errs}" && ok "fleet: refuses ${want//\\/}" || bad "fleet: did not refuse ${want}"
done

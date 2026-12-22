# tests/cases/73-clearance-https-default.sh (see tests/run.sh)
# group: render
# secs: 25
# SEC-3c (A-26): with components.clearance and components.certManager on, trust-manager, the cluster CA, clearance.tls, the in-cluster
# https core URL and each client's CA ConfigMap default on; a key in cluster.yaml wins, and each default has a restore value.
echo "== 73. Clearance over https by default (SEC-3c)"
HD="${TMP}/https-def"
H_BASE=(--repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod --set components.clearance=true)
new "${HD}/on" dev hangar-dev kiac "${H_BASE[@]}"
render_ok "${HD}/on" "https default"
python3 hack/render.py --print-values --cluster "${HD}/on/cluster.yaml" >"${HD}/on.json" 2>/dev/null
for k in "components.trustManager" "components.clusterCA" "clearance.tls.enabled"; do
  python3 - "${HD}/on.json" "${k}" <<'PY' && ok "default: ${k} is true" || bad "default: ${k} is not true"
import json, sys
v = json.load(open(sys.argv[1]))
for p in sys.argv[2].split("."):
    v = v.get(p) if isinstance(v, dict) else None
sys.exit(0 if v is True else 1)
PY
done
has "${HD}/on/55-clearance/clearance/application.yaml" '^          enabled: true$' "default: the chart's tls is enabled"
# SEC-11 (A-28): the Autopilot gateway and read API and the Glidepath catalog are https by default too, with CLEARANCE_CA_FILE.
G="${HD}/on/55-autopilot/gateway"
has "${G}/gateway.yaml" 'CLEARANCE_CORE_URL, value: "https://clearance-core[.]clearance-system[.]svc:8443"' "default: the Autopilot gateway's core URL is https 8443"
has "${G}/gateway.yaml" 'CLEARANCE_CA_FILE, value: /etc/clearance-ca/ca.crt' "default: the gateway's CLEARANCE_CA_FILE"
has "${G}/gateway.yaml" 'name: "hangar-cluster-ca"' "default: the gateway mounts the cluster CA's ConfigMap"
has "${G}/autopilot-api.yaml" 'CLEARANCE_API_URL, value: "https://clearance-api[.]clearance-system[.]svc:8443"' "default: the read API's API URL is https 8443"
has "${G}/autopilot-api.yaml" 'CLEARANCE_CA_FILE, value: /etc/clearance-ca/ca.crt' "default: the read API's CLEARANCE_CA_FILE"
has "${HD}/on/50-glidepath/glidepath-catalog/application.yaml" 'clearanceUrl: "https://clearance-core[.]clearance-system[.]svc:8443"' "default: the Glidepath catalog's clearanceUrl is https 8443"
has "${HD}/on/50-glidepath/glidepath-catalog/application.yaml" 'clearanceCAConfigMap: "hangar-cluster-ca"' "default: the catalog trusts the cluster CA's ConfigMap"
if grep -rq 'SSL_CERT_FILE, value: /etc/clearance-ca' "${G}"; then bad "default: SSL_CERT_FILE still names the Clearance CA"; else ok "default: no SSL_CERT_FILE for the Clearance CA (CLEARANCE_CA_FILE replaced it)"; fi
# No rendered Clearance URL is http, anywhere (comments aside).
left="$(grep -rnE 'http://clearance-(core|api)' "${HD}/on" --include=*.yaml | grep -v '^[^:]*:[0-9]*: *#' | head -3)"
[ -z "${left}" ] && ok "default: no plain-http Clearance URL in the render" || bad "default: plain http left: ${left}"
python3 hack/check.py --cluster "${HD}/on/cluster.yaml" >/dev/null 2>&1 && ok "default: passes check" || bad "default: fails check"
# Restore values
new "${HD}/off" dev hangar-dev kiac "${H_BASE[@]}" --set clearance.tls.enabled=false
render_ok "${HD}/off" "clearance.tls.enabled false"
has "${HD}/off/55-autopilot/gateway/gateway.yaml" 'CLEARANCE_CORE_URL, value: "http://clearance-core[.]clearance-system[.]svc:8080"' "restore: tls false keeps the old gateway URL"
has "${HD}/off/50-glidepath/glidepath-catalog/application.yaml" 'clearanceUrl: "http://clearance-core[.]clearance-system[.]svc[.]cluster[.]local:8080"' "restore: tls false keeps the catalog's http URL"
new "${HD}/noca" dev hangar-dev kiac "${H_BASE[@]}" --set components.clusterCA=false --set components.dex=false
render_ok "${HD}/noca" "components.clusterCA false"
has "${HD}/noca/55-autopilot/gateway/gateway.yaml" 'CLEARANCE_CORE_URL, value: "http://clearance-core[.]clearance-system[.]svc:8080"' "restore: clusterCA false keeps the old gateway URL"
# The explicit keys still win (SEC-11 keeps them as overrides): the old http URLs and no CA restore Autopilot and the catalog alone.
new "${HD}/aphttp" dev hangar-dev kiac "${H_BASE[@]}" --set autopilot.gateway.clearanceCoreURL=http://clearance-core.clearance-system.svc:8080 \
  --set autopilot.gateway.clearanceApiURL=http://clearance-api.clearance-system.svc:8080 --set 'autopilot.gateway.clearanceCAConfigMap=""' \
  --set glidepath.clearanceUrl=http://clearance-core.clearance-system.svc.cluster.local:8080 --set 'glidepath.clearanceCAConfigMap=""'
render_ok "${HD}/aphttp" "autopilot and glidepath http restore"
has "${HD}/aphttp/55-autopilot/gateway/gateway.yaml" 'CLEARANCE_CORE_URL, value: "http://clearance-core[.]clearance-system[.]svc:8080"' "restore: the gateway's http core URL"
has "${HD}/aphttp/50-glidepath/glidepath-catalog/application.yaml" 'clearanceCAConfigMap: ""' "restore: the catalog has no CA ConfigMap"
if grep -rq "name: CLEARANCE_CA_FILE" "${HD}/aphttp/55-autopilot/gateway"; then bad "restore: CLEARANCE_CA_FILE still rendered"; else ok "restore: no CLEARANCE_CA_FILE"; fi
python3 hack/check.py --cluster "${HD}/aphttp/cluster.yaml" >/dev/null 2>&1 && ok "restore: passes check" || bad "restore: fails check"
new "${HD}/ap" dev hangar-dev kiac "${H_BASE[@]}" --set autopilot.gateway.clearanceCoreURL=https://clearance-core.clearance-system.svc:8443 \
  --set autopilot.gateway.clearanceApiURL=https://clearance-api.clearance-system.svc:8443 --set autopilot.gateway.clearanceCAConfigMap=hangar-cluster-ca
render_ok "${HD}/ap" "autopilot https explicit"
has "${HD}/ap/55-autopilot/gateway/gateway.yaml" 'CLEARANCE_CORE_URL, value: "https://clearance-core[.]clearance-system[.]svc:8443"' "opt-in: the gateway's https core URL"
has "${HD}/ap/55-autopilot/gateway/gateway.yaml" 'CLEARANCE_CA_FILE, value: /etc/clearance-ca/ca.crt' "explicit: the CA file"
has "${HD}/ap/55-autopilot/gateway/autopilot-api.yaml" 'CLEARANCE_API_URL, value: "https://clearance-api[.]clearance-system[.]svc:8443"' "opt-in: the read API's https URL"
python3 hack/check.py --cluster "${HD}/ap/cluster.yaml" >/dev/null 2>&1 && ok "opt-in: passes check" || bad "opt-in: fails check"
new "${HD}/apnoca" dev hangar-dev kiac "${H_BASE[@]}" --set autopilot.gateway.clearanceCoreURL=https://clearance-core.clearance-system.svc:8443 --set 'autopilot.gateway.clearanceCAConfigMap=""'
out="$(python3 hack/check.py --cluster "${HD}/apnoca/cluster.yaml" 2>&1)" && bad "autopilot https URL without a CA passed check" || { grep -qF "autopilot.gateway.clearanceCAConfigMap" <<<"${out}" && ok "autopilot https URL without a CA is refused" || bad "autopilot https without CA: ${out}"; }
# Explicit "" is the restore value of the CA defaults
new "${HD}/gate" dev hangar-dev kiac "${H_BASE[@]}" --set 'clearance.gate.url=""'
render_ok "${HD}/gate" "clearance.gate.url empty"
has "${HD}/gate/55-clearance/clearance/application.yaml" "^        tls:" "explicit empty gate.url keeps tls on"
# No Clearance, no https defaults (the prod profile); the cluster CA defaults on there only for Dex (SEC-4)
new "${HD}/prod" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev
python3 hack/render.py --print-values --cluster "${HD}/prod/cluster.yaml" 2>/dev/null | python3 -c 'import json,sys; v=json.load(sys.stdin); sys.exit(1 if (v.get("clearance",{}).get("tls",{}).get("enabled")) else 0)' \
  && ok "no components.clearance: no https default" || bad "no components.clearance: a default applied"
# CodeRabbit on SEC-3c: an explicit empty waitCAConfigMap must not default the injection on; a bad Autopilot URL is refused by check
new "${HD}/nowait" dev hangar-dev kiac "${H_BASE[@]}" --set clearance.gate.enabled=true --set 'clearance.gate.waitCAConfigMap=""'
python3 hack/render.py --print-values --cluster "${HD}/nowait/cluster.yaml" 2>/dev/null | python3 -c 'import json,sys; v=json.load(sys.stdin); sys.exit(1 if v["clearance"]["gate"].get("waitCAInject") else 0)' \
  && ok "waitCAConfigMap empty: waitCAInject is not defaulted on" || bad "waitCAConfigMap empty: waitCAInject defaulted on"
new "${HD}/apbad" dev hangar-dev kiac "${H_BASE[@]}" --set 'autopilot.gateway.clearanceCoreURL=https://['
python3 hack/check.py --cluster "${HD}/apbad/cluster.yaml" >/dev/null 2>&1 && bad "a bad autopilot.gateway.clearanceCoreURL passed check" || ok "a bad autopilot.gateway.clearanceCoreURL is refused by check"
# CodeRabbit on SEC-11: the Glidepath keys are checked where render checks them (components.glidepath)
new "${HD}/gpbad" dev hangar-dev kiac "${H_BASE[@]}" --set 'glidepath.clearanceCAConfigMap=bad/name'
python3 hack/check.py --cluster "${HD}/gpbad/cluster.yaml" >/dev/null 2>&1 && bad "a bad glidepath.clearanceCAConfigMap passed check" || ok "a bad glidepath.clearanceCAConfigMap is refused by check"
# SEC-3a step 7 prep: clearance-slack trusts the cluster CA (clearance.slack.caConfigMap -> the chart's slack.tls.caConfigMap, 0.68.0+).
# Defaulted with Slack on, https on and chart 0.68.0+; an explicit "" wins; an older chart gets no default and refuses an explicit value;
# plainHttp false names clearance-slack only without it.
SLK=(--set versions.clearance.chart=0.75.0 --set 'clearance.people=[alice]' --set clearance.slack.enabled=true
  --set clearance.slack.publicUrl=https://slack.clearance.example.com --set clearance.slack.slackClientId=1234.5678
  --set 'clearance.slack.routes={groups: {"group:default/payments": C0123456789}, security: C0SECURITY, ops: C0OPSOPSOPS}'
  --set clearance.slack.idp.hostAlias=192.0.2.10 --set clearance.slack.tls.mode=dns01-route53 --set clearance.slack.tls.dns01.hostedZoneID=Z0123456789ABC
  --set clearance.slack.tls.dns01.email=ops@example.com --set clearance.slack.tls.dns01.roleARN=arn:aws:iam::111122223333:role/dns01)
CRA="55-clearance/clearance/application.yaml"
new "${HD}/slk" dev hangar-dev kiac "${H_BASE[@]}" "${SLK[@]}"
render_ok "${HD}/slk" "slack on, https default"
python3 - "${HD}/slk/${CRA}" <<'PY' && ok "slack: tls.caConfigMap hangar-cluster-ca under slack:" || bad "slack: no slack.tls.caConfigMap"
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    for s in [(d or {}).get("spec", {}).get("source") or {}]:
        v = (s.get("helm") or {}).get("valuesObject") or {}
        if (v.get("slack") or {}).get("tls") == {"caConfigMap": "hangar-cluster-ca"}:
            sys.exit(0)
sys.exit(1)
PY
python3 hack/check.py --cluster "${HD}/slk/cluster.yaml" >/dev/null 2>&1 && ok "slack default: passes check" || bad "slack default: fails check"
new "${HD}/slk-empty" dev hangar-dev kiac "${H_BASE[@]}" "${SLK[@]}" --set 'clearance.slack.caConfigMap=""'
render_ok "${HD}/slk-empty" "slack caConfigMap empty"
if ! grep -q 'slackClientId: "1234.5678"' "${HD}/slk-empty/${CRA}"; then bad "slack empty: the slack values are not there"
elif python3 - "${HD}/slk-empty/${CRA}" <<'PY'
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    for s in [(d or {}).get("spec", {}).get("source") or {}]:
        if "tls" in ((s.get("helm") or {}).get("valuesObject") or {}).get("slack", {}):
            sys.exit(0)
sys.exit(1)
PY
then bad "slack: explicit empty caConfigMap still renders slack.tls"; else ok "slack: explicit empty caConfigMap wins, no slack.tls (restore)"; fi
new "${HD}/slk-old" dev hangar-dev kiac "${H_BASE[@]}" "${SLK[@]}" --set versions.clearance.chart=0.67.0
python3 hack/render.py --print-values --cluster "${HD}/slk-old/cluster.yaml" 2>/dev/null | python3 -c 'import json,sys; v=json.load(sys.stdin); sys.exit(1 if v["clearance"]["slack"].get("caConfigMap") else 0)' \
  && ok "slack, chart 0.67.0: no default" || bad "slack, chart 0.67.0: defaulted"
new "${HD}/slk-old2" dev hangar-dev kiac "${H_BASE[@]}" "${SLK[@]}" --set versions.clearance.chart=0.67.0 --set clearance.slack.caConfigMap=hangar-cluster-ca
out="$(python3 hack/check.py --cluster "${HD}/slk-old2/cluster.yaml" 2>&1)" && bad "slack caConfigMap on chart 0.67.0 passed check" || { grep -qF "clearance.slack.caConfigMap needs versions.clearance.chart 0.68.0" <<<"${out}" && ok "slack caConfigMap on chart 0.67.0 is refused" || bad "slack, chart 0.67.0: ${out}"; }
new "${HD}/slk-bad" dev hangar-dev kiac "${H_BASE[@]}" "${SLK[@]}" --set clearance.slack.caConfigMap=bad/name
python3 hack/check.py --cluster "${HD}/slk-bad/cluster.yaml" >/dev/null 2>&1 && bad "a bad clearance.slack.caConfigMap passed check" || ok "a bad clearance.slack.caConfigMap is refused by check"
# plainHttp false: clearance-slack is a plain-http caller only without the CA.
PH=(--set clearance.tls.gatewayBackendTLS=true --set clearance.tls.plainHttp=false)
new "${HD}/slk-ph" dev hangar-dev kiac "${H_BASE[@]}" "${SLK[@]}" "${PH[@]}"
out="$(python3 hack/check.py --cluster "${HD}/slk-ph/cluster.yaml" 2>&1)"
if grep -qF "clearance-slack" <<<"${out}"; then bad "plainHttp false with the slack CA: clearance-slack still named: ${out}"; else ok "plainHttp false with the slack CA: clearance-slack is not a plain-http caller"; fi
new "${HD}/slk-ph2" dev hangar-dev kiac "${H_BASE[@]}" "${SLK[@]}" "${PH[@]}" --set 'clearance.slack.caConfigMap=""'
out="$(python3 hack/check.py --cluster "${HD}/slk-ph2/cluster.yaml" 2>&1)"
grep -qF "clearance-slack (set clearance.slack.caConfigMap" <<<"${out}" && ok "plainHttp false without the slack CA: clearance-slack is named" || bad "plainHttp false, no slack CA: ${out}"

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
has "${HD}/on/55-autopilot/gateway/gateway.yaml" 'CLEARANCE_CORE_URL, value: "http://clearance-core[.]clearance-system[.]svc:8080"' "default: the Autopilot gateway stays on http (no published CA setting; opt-in keys below)"
has "${HD}/on/50-glidepath/glidepath-catalog/application.yaml" 'clearanceUrl: http://clearance-core' "default: the Glidepath catalog stays on http (its chart has no CA setting)"
# Every other rendered Clearance URL is https.
left="$(grep -rnE 'http://clearance-(core|api)' "${HD}/on" --include=*.yaml | grep -v 'glidepath-catalog/application.yaml' | grep -v '55-autopilot/gateway/' | grep -v '^[^:]*:[0-9]*: *#' | head -3)"
[ -z "${left}" ] && ok "default: no plain-http Clearance URL besides the catalog's and Autopilot's" || bad "default: plain http left: ${left}"
python3 hack/check.py --cluster "${HD}/on/cluster.yaml" >/dev/null 2>&1 && ok "default: passes check" || bad "default: fails check"
# Restore values
new "${HD}/off" dev hangar-dev kiac "${H_BASE[@]}" --set clearance.tls.enabled=false
render_ok "${HD}/off" "clearance.tls.enabled false"
has "${HD}/off/55-autopilot/gateway/gateway.yaml" 'CLEARANCE_CORE_URL, value: "http://clearance-core[.]clearance-system[.]svc:8080"' "restore: tls false keeps the old gateway URL"
new "${HD}/noca" dev hangar-dev kiac "${H_BASE[@]}" --set components.clusterCA=false --set components.dex=false
render_ok "${HD}/noca" "components.clusterCA false"
has "${HD}/noca/55-autopilot/gateway/gateway.yaml" 'CLEARANCE_CORE_URL, value: "http://clearance-core[.]clearance-system[.]svc:8080"' "restore: clusterCA false keeps the old gateway URL"
# Autopilot's https URLs are opt-in: URLs plus the CA ConfigMap mount it and drop the Go gateway's plain-http switch need
new "${HD}/ap" dev hangar-dev kiac "${H_BASE[@]}" --set autopilot.gateway.clearanceCoreURL=https://clearance-core.clearance-system.svc:8443 \
  --set autopilot.gateway.clearanceApiURL=https://clearance-api.clearance-system.svc:8443 --set autopilot.gateway.clearanceCAConfigMap=hangar-cluster-ca
render_ok "${HD}/ap" "autopilot https opt-in"
has "${HD}/ap/55-autopilot/gateway/gateway.yaml" 'CLEARANCE_CORE_URL, value: "https://clearance-core[.]clearance-system[.]svc:8443"' "opt-in: the gateway's https core URL"
has "${HD}/ap/55-autopilot/gateway/gateway.yaml" 'SSL_CERT_FILE, value: /etc/clearance-ca/ca.crt' "opt-in: the CA file"
has "${HD}/ap/55-autopilot/gateway/autopilot-api.yaml" 'CLEARANCE_API_URL, value: "https://clearance-api[.]clearance-system[.]svc:8443"' "opt-in: the read API's https URL"
python3 hack/check.py --cluster "${HD}/ap/cluster.yaml" >/dev/null 2>&1 && ok "opt-in: passes check" || bad "opt-in: fails check"
new "${HD}/apnoca" dev hangar-dev kiac "${H_BASE[@]}" --set autopilot.gateway.clearanceCoreURL=https://clearance-core.clearance-system.svc:8443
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

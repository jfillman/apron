# tests/cases/13-clearance-tls.sh (see tests/run.sh)
# group: render
# secs: 11
echo "== 1-tls. the Clearance core's and API's https (clearance.tls, A-19)"
# Off: no tls block, the routes on 8080, no BackendTLSPolicy, Traefik's status rule as before. On: the chart's tls.* with the cluster
# CA's ClusterIssuer and 90/30 days; gatewayBackendTLS moves exactly the core's and the API's routes to 8443 behind a v1 policy.
CLR="55-clearance/clearance/application.yaml"
TLSDIR="${TMP}/ctls"
TLS_BASE=(--repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod --set components.clearance=true)
new "${TLSDIR}/off" dev hangar-dev kiac "${TLS_BASE[@]}" --set clearance.tls.enabled=false   # SEC-3c: tls is on by default; false restores the old render
render_ok "${TLSDIR}/off" "dev clearance, tls off"
if grep -q '^        tls:' "${TLSDIR}/off/${CLR}"; then bad "tls off: the Clearance Application has a tls block"; else ok "tls off: no tls block"; fi
[ "$(grep -c 'port: 8080' "${TLSDIR}/off/55-clearance/clearance-config/routes.yaml")" -ge 2 ] && ok "tls off: the routes send to 8080" || bad "tls off: the routes do not send to 8080"
expect "${TLSDIR}/off" "tls off" '!55-clearance/clearance-config/backend-tls.yaml'
if grep -q 'backendtlspolicies/status' "${TLSDIR}/off/10-crds-operators/traefik/gateway.yaml"; then bad "tls off: Traefik's status rule changed"; else ok "tls off: Traefik's status rule as before"; fi
new "${TLSDIR}/on" dev hangar-dev kiac "${TLS_BASE[@]}" --set components.trustManager=true --set components.clusterCA=true \
  --set clearance.tls.enabled=true --set clearance.tls.gatewayBackendTLS=true
render_ok "${TLSDIR}/on" "dev clearance tls + gatewayBackendTLS"
has "${TLSDIR}/on/${CLR}" '^          plainHttp: true$' "tls on: plain http stays by default"
has "${TLSDIR}/on/${CLR}" 'issuerRef: \{"name": "hangar-cluster-ca", "kind": "ClusterIssuer"\}' "tls on: the cluster CA's ClusterIssuer signs the leaves"
has "${TLSDIR}/on/${CLR}" '^            duration: 2160h$' "tls on: 90-day leaves"
has "${TLSDIR}/on/${CLR}" '^            renewBefore: 720h$' "tls on: renewed 30 days early"
[ "$(grep -c 'port: 8080' "${TLSDIR}/on/55-clearance/clearance-config/routes.yaml")" = 0 ] && [ "$(grep -c 'port: 8443' "${TLSDIR}/on/55-clearance/clearance-config/routes.yaml")" -ge 2 ] \
  && ok "gatewayBackendTLS: every core and API route sends to 8443" || bad "gatewayBackendTLS: a route still sends to 8080"
has "${TLSDIR}/on/10-crds-operators/traefik/gateway.yaml" 'tlsroutes/status, backendtlspolicies/status\]' "gatewayBackendTLS: Traefik may report the policies' status"
BTP="${TLSDIR}/on/55-clearance/clearance-config/backend-tls.yaml"
if [ "${HAVE_YAML}" = true ]; then
  if out="$(python3 - "${BTP}" <<'PY' 2>&1
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
bad = []
if sorted(d["metadata"]["name"] for d in docs) != ["clearance-api", "clearance-core"]:
    bad.append("want two policies, clearance-core and clearance-api")
for d in docs:
    n = d["metadata"]["name"]
    if d["apiVersion"] != "gateway.networking.k8s.io/v1" or d["kind"] != "BackendTLSPolicy":
        bad.append(f"{n}: {d['apiVersion']} {d['kind']}")
    if d["spec"]["targetRefs"] != [{"group": "", "kind": "Service", "name": n, "sectionName": "https"}]:
        bad.append(f"{n}: targetRefs {d['spec']['targetRefs']}")
    want = {"caCertificateRefs": [{"group": "", "kind": "ConfigMap", "name": "hangar-cluster-ca"}], "hostname": f"{n}.clearance-system.svc"}
    if d["spec"]["validation"] != want:
        bad.append(f"{n}: validation {d['spec']['validation']}")
if bad:
    print("; ".join(bad))
    sys.exit(1)
PY
  )"; then
    ok "gatewayBackendTLS: a v1 BackendTLSPolicy per Service, section https, verified against hangar-cluster-ca for <service>.<ns>.svc"
  else
    bad "gatewayBackendTLS: ${out}"
  fi
fi
new "${TLSDIR}/own" dev hangar-dev kiac "${TLS_BASE[@]}" --set clearance.tls.enabled=true --set components.clusterCA=false --set components.dex=false
render_ok "${TLSDIR}/own" "dev clearance tls without the cluster CA"
has "${TLSDIR}/own/${CLR}" 'issuerRef: \{"name": "", "kind": "Issuer"\}' "tls without components.clusterCA: the chart's own CA"
[ "$(grep -c 'port: 8443' "${TLSDIR}/own/55-clearance/clearance-config/routes.yaml")" = 0 ] && ok "tls without gatewayBackendTLS: the routes stay on 8080" || bad "tls without gatewayBackendTLS moved a route"
tls_refused() { # tls_refused LABEL WANT --set ...
  local label="$1" want="$2"; shift 2
  new "${TLSDIR}/bad" dev hangar-dev kiac "${TLS_BASE[@]}" "$@"
  local out
  out="$(python3 hack/render.py --cluster "${TLSDIR}/bad/cluster.yaml" 2>&1)" && { bad "${label}: rendered"; return; }
  grep -qF "${want}" <<<"${out}" && ok "${label}: refused" || bad "${label}: refusal text: ${out}"
}
tls_refused "gatewayBackendTLS without tls" "clearance.tls.gatewayBackendTLS needs clearance.tls.enabled" --set components.trustManager=true --set components.clusterCA=true --set clearance.tls.enabled=false --set clearance.tls.gatewayBackendTLS=true
tls_refused "gatewayBackendTLS without the cluster CA" "needs components.clusterCA" --set components.clusterCA=false --set components.dex=false --set clearance.tls.enabled=true --set clearance.tls.gatewayBackendTLS=true
tls_refused "tls on an older chart" "versions.clearance.chart 0.54.0 or later" --set clearance.tls.enabled=true --set versions.clearance.chart=0.53.0
tls_refused "tls without cert-manager" "clearance.tls.enabled needs components.certManager" --set clearance.tls.enabled=true --set components.certManager=false
tls_refused "tls.enabled not a bool" "clearance.tls.enabled is true or false" --set clearance.tls.enabled=yes-please
tls_refused "plainHttp false with plain-http routes" "the Gateway's routes (set clearance.tls.gatewayBackendTLS)" --set clearance.tls.enabled=true --set clearance.tls.plainHttp=false
# SEC-11: Autopilot and the Glidepath catalog default to https, so they are refused only on the explicit http URLs (the restore values).
tls_refused "plainHttp false with Autopilot" "the Autopilot gateway and read API" --set components.trustManager=true --set components.clusterCA=true \
  --set clearance.tls.enabled=true --set clearance.tls.gatewayBackendTLS=true --set clearance.tls.plainHttp=false \
  --set autopilot.gateway.clearanceCoreURL=http://clearance-core.clearance-system.svc:8080 --set autopilot.gateway.clearanceApiURL=http://clearance-api.clearance-system.svc:8080
tls_refused "plainHttp false without tls" "clearance.tls.plainHttp false needs clearance.tls.enabled" --set clearance.tls.enabled=false --set clearance.tls.plainHttp=false
tls_refused "plainHttp false with Glidepath" "Glidepath's agent gates and deployment gate" --set components.trustManager=true --set components.clusterCA=true \
  --set clearance.tls.enabled=true --set clearance.tls.gatewayBackendTLS=true --set clearance.tls.plainHttp=false \
  --set glidepath.clearanceUrl=http://clearance-core.clearance-system.svc.cluster.local:8080
# The callers of clearance.gate.url are refused only while that URL is plain http (CodeRabbit on #270).
new "${TLSDIR}/gurl" dev hangar-dev kiac "${TLS_BASE[@]}" --set components.trustManager=true --set components.clusterCA=true \
  --set clearance.tls.enabled=true --set clearance.tls.gatewayBackendTLS=true --set clearance.tls.plainHttp=false --set clearance.targets.enabled=true --set clearance.gate.url=http://clearance-core.clearance-system.svc:8080
out="$(python3 hack/check.py --cluster "${TLSDIR}/gurl/cluster.yaml" 2>&1)"
grep -qF "the target registry publisher (clearance.gate.url is plain http)" <<<"${out}" && ok "plainHttp false: the publisher on a plain-http gate.url is named" || bad "plainHttp false, publisher on http: ${out}"
python3 - "${TLSDIR}/gurl/cluster.yaml" <<'PYG'
import sys, yaml
p = sys.argv[1]; d = yaml.safe_load(open(p))
d["clearance"].setdefault("gate", {})["url"] = "https://clearance-core.clearance-system.svc:8443"
d["clearance"]["gate"]["caConfigMap"] = ""   # SEC-3c: the default would set it; this case holds the refusal without it
yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PYG
out="$(python3 hack/check.py --cluster "${TLSDIR}/gurl/cluster.yaml" 2>&1)"
if grep -qF "target registry publisher (clearance.gate.url is plain http)" <<<"${out}"; then bad "plainHttp false: the publisher is named as a plain-http caller although gate.url is https"; else ok "plainHttp false: the publisher on an https gate.url is not a plain-http caller"; fi
# ...but an https gate.url to the in-cluster core is refused while the publisher (or the audit collector) cannot trust its private CA.
grep -qF "the target registry publisher (clearance.targets.enabled) is not set to trust it: set clearance.gate.caConfigMap" <<<"${out}" \
  && ok "https gate.url to the in-cluster core: refused while the publisher has no clearance.gate.caConfigMap (CodeRabbit on #270)" || bad "https gate.url, publisher without a CA: ${out}"
# ...and accepted for the publisher once clearance.gate.caConfigMap is set (it mounts the CA).
python3 - "${TLSDIR}/gurl/cluster.yaml" <<'PYG'
import sys, yaml
p = sys.argv[1]; d = yaml.safe_load(open(p))
d["clearance"]["gate"]["caConfigMap"] = "hangar-cluster-ca"
yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PYG
out="$(python3 hack/check.py --cluster "${TLSDIR}/gurl/cluster.yaml" 2>&1)"
if grep -qF "target registry publisher (clearance.targets.enabled)" <<<"${out}"; then bad "https gate.url with clearance.gate.caConfigMap: the publisher is still refused: ${out}"; else ok "https gate.url with clearance.gate.caConfigMap: the publisher is not refused"; fi
# SEC-7: the Gateway ends TLS for the core's and the API's hosts (gatewayHTTPS), and another cluster's CA is a Bundle source.
GW="10-crds-operators/traefik/gateway.yaml"
GWT="55-clearance/clearance-config/gateway-tls.yaml"
expect "${TLSDIR}/on" "gatewayHTTPS off" '!'"${GWT}"
if grep -q 'clearance-https' "${TLSDIR}/on/${GW}"; then bad "gatewayHTTPS off: the Gateway has an https listener for the core"; else ok "gatewayHTTPS off: no https listener, no certificate"; fi
new "${TLSDIR}/gw" dev hangar-dev kiac "${TLS_BASE[@]}" --set components.trustManager=true --set components.clusterCA=true \
  --set clearance.tls.enabled=true --set clearance.tls.gatewayBackendTLS=true --set clearance.tls.gatewayHTTPS=true
render_ok "${TLSDIR}/gw" "dev clearance gatewayHTTPS"
expect "${TLSDIR}/gw" "gatewayHTTPS on" "${GWT}" 55-clearance/clearance-config/backend-tls.yaml
has "${TLSDIR}/gw/${GW}" 'name: clearance-https' "gatewayHTTPS on: the core's host has an https listener"
has "${TLSDIR}/gw/${GW}" 'name: clearance-api-https' "gatewayHTTPS on: the API's host has an https listener"
has "${TLSDIR}/gw/${GWT}" 'issuerRef: \{name: hangar-cluster-ca, kind: ClusterIssuer, group: cert-manager.io\}' "gatewayHTTPS on: the certificate is the cluster CA's"
if [ "${HAVE_YAML}" = true ]; then
  if out="$(python3 - "${TLSDIR}/gw/${GW}" "${TLSDIR}/gw/${GWT}" <<'PY' 2>&1
import sys, yaml
gw = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "Gateway")
cert = next(d for d in yaml.safe_load_all(open(sys.argv[2])) if d)
ls = {l["name"]: l for l in gw["spec"]["listeners"]}
bad = []
for n in ("clearance-https", "clearance-api-https"):
    l = ls.get(n)
    if not l:
        bad.append(n + " missing"); continue
    if (l["protocol"], l["port"], l["tls"]["mode"]) != ("HTTPS", 443, "Terminate"):
        bad.append(f"{n}: {l['protocol']} {l['port']} {l['tls']['mode']}")
    if l["tls"]["certificateRefs"][0]["name"] != cert["spec"]["secretName"]:
        bad.append(n + ": certificate Secret differs")
    if l["hostname"] not in cert["spec"]["dnsNames"]:
        bad.append(n + ": host not in the certificate")
if bad:
    print("; ".join(bad)); sys.exit(1)
PY
  )"; then ok "gatewayHTTPS on: HTTPS/443/Terminate listeners whose hosts are in the certificate's names"; else bad "gatewayHTTPS: ${out}"; fi
fi
tls_refused "gatewayHTTPS without gatewayBackendTLS" "clearance.tls.gatewayHTTPS needs clearance.tls.gatewayBackendTLS" --set clearance.tls.enabled=true --set clearance.tls.gatewayHTTPS=true
tls_refused "gatewayHTTPS not a bool" "clearance.tls.gatewayHTTPS is true or false" --set clearance.tls.gatewayHTTPS=yes
# The caller's cluster: the core's cluster CA beside its own in the Bundle (and nowhere when unset).
if command -v openssl >/dev/null 2>&1; then
  PEM="$(openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj '/CN=other cluster CA' -days 2 -keyout /dev/null 2>/dev/null)"
  PEMJSON="$(python3 -c 'import json,sys; print(json.dumps([sys.argv[1]]))' "${PEM}")"
  new "${TLSDIR}/rem" dev hangar-dev kiac "${TLS_BASE[@]}" --set components.trustManager=true --set components.clusterCA=true \
    --set "clusterCA.trustedCAs=${PEMJSON}" --set clearance.gate.url=https://clearance.example.test --set clearance.gate.caConfigMap=hangar-cluster-ca
  render_ok "${TLSDIR}/rem" "clusterCA.trustedCAs"
  CAYAML="${TLSDIR}/rem/10-crds-operators/cluster-ca/ca.yaml"
  if [ "${HAVE_YAML}" = true ]; then
    if python3 - "${CAYAML}" "${PEM}" <<'PYB'
import sys, yaml
b = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "Bundle")
src = b["spec"]["sources"]
assert src[0] == {"secret": {"name": "hangar-cluster-ca", "key": "ca.crt"}}, src
assert [s["inLine"].strip() for s in src[1:]] == [sys.argv[2].strip()], src
PYB
    then ok "clusterCA.trustedCAs: the Bundle publishes the other cluster's CA beside its own"; else bad "clusterCA.trustedCAs: the Bundle sources are wrong"; fi
  fi
  if grep -q inLine "${TLSDIR}/on/10-crds-operators/cluster-ca/ca.yaml"; then bad "clusterCA.trustedCAs unset: the Bundle has an inLine source"; else ok "clusterCA.trustedCAs unset: the Bundle is unchanged"; fi
  tls_refused "trustedCAs without the cluster CA" "clusterCA.trustedCAs needs components.clusterCA" --set components.clusterCA=false --set components.dex=false --set "clusterCA.trustedCAs=${PEMJSON}"
else
  ok "openssl missing: the clusterCA.trustedCAs render is skipped"
fi
tls_refused "trustedCAs with a body that is not a certificate" "clusterCA.trustedCAs[0] is one PEM CERTIFICATE block" --set components.trustManager=true --set components.clusterCA=true --set 'clusterCA.trustedCAs=["-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----"]'
tls_refused "trustedCAs holding a key" "clusterCA.trustedCAs[0] is one PEM CERTIFICATE block" --set components.trustManager=true --set components.clusterCA=true --set 'clusterCA.trustedCAs=["-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----"]'

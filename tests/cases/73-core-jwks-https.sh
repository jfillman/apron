# tests/cases/73-core-jwks-https.sh (see tests/run.sh)
# group: render
# secs: 25
# needs: lab
# SEC-2 part 2: where people-dex serves its keys over https on the cluster CA (autopilot.peopleTls with peopleTlsClusterCA), Clearance's
# core and API fetch them over https too, trusting a second Bundle (the public roots plus the cluster CA) through SSL_CERT_FILE.
# Off (every other cluster), nothing of it renders. No new cluster.yaml key.
echo "== 73. clearance: people-dex keys over https (SEC-2 part 2)"
J="${TMP}/jwks-https"
JBASE=(--repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod --set components.clearance=true
  --set components.trustManager=true --set components.clusterCA=true)
CLR=55-clearance/clearance/application.yaml
CA=10-crds-operators/cluster-ca/ca.yaml
TM=10-crds-operators/trust-manager/application.yaml
mkpeople() { # mkpeople DIR [peopleTls] [peopleTlsClusterCA]: a cluster with people, the Go gateway and the given people-dex settings
  local dir="$1"; shift
  new "${dir}" dev hangar-dev kiac "${JBASE[@]}"
  python3 - "${dir}/cluster.yaml" "$@" <<'PY'
import sys, yaml
p = sys.argv[1]; d = yaml.safe_load(open(p))
a = d.setdefault("autopilot", {})
a["people"] = ["acme-user"]
a["gateway"] = {"implementation": "go", "go": {"tag": "gateway-go-v0.7.0", "digest": "sha256:" + "42a47dbb0ddd3d8b874910064abe57413dfaa5813db6d841f217e419c5d04c53", "brokerUrl": "https://broker.example.dev",
    "githubOwners": ["acme"], "airframeUpperClusters": ["prod-a"], "agentXRs": {"namespaces": ["app-gate-api-cicd"], "names": {"gate-reader": "app-gate-api-cicd"}},
    "egress": {"apiServerCIDRs": ["203.0.113.10/32"]}, "plainHttp": {"glidepath": True, "logs": True, "jwks": True, "clearanceApi": True, "catalog": True}}}
if "slack" in sys.argv[2:]:
    d.setdefault("clearance", {})["slack"] = {"enabled": True, "publicUrl": "https://slack.clearance.example.com", "slackClientId": "11111111111.22222222222",
        "tls": {"mode": "dns01-route53", "dns01": {"hostedZoneID": "ZEXAMPLE", "email": "ops@example.com", "auth": "serviceAccount", "roleARN": "arn:aws:iam::111111111111:role/example"}},
        "idp": {"hostAlias": "192.0.2.10"}}
if "peopleTls" in sys.argv[2:]:
    a["peopleTls"] = True
if "peopleTlsClusterCA" in sys.argv[2:]:
    a["peopleTlsClusterCA"] = True
yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PY
}

# Off: people-dex https unset, then https on its own namespace CA (the Bundle cannot carry that CA): the core keeps http 5556.
for variant in "" peopleTls; do
  label="${variant:-no peopleTls}"
  mkpeople "${J}/off-${variant:-none}" ${variant}
  render_ok "${J}/off-${variant:-none}" "dev clearance people, ${label}"
  O="${J}/off-${variant:-none}"
  has "${O}/${CLR}" 'jwksURL: "http://people-dex[.]autopilot-system[.]svc:5556/dex/keys"' "${label}: the core reads the http key listener"
  if grep -qE 'SSL_CERT_FILE|hangar-cluster-ca-with-public-roots|:5557' "${O}/${CLR}" "${O}/${CA}"; then bad "${label}: something of the public-roots bundle rendered"; else ok "${label}: no SSL_CERT_FILE, no second Bundle, no 5557"; fi
  grep -A1 'defaultPackage:' "${O}/${TM}" | grep -q 'enabled: false' && ok "${label}: trust-manager's default package stays off" || bad "${label}: defaultPackage is not off"
  grep -q 'defaultPackageImage' "${O}/${TM}" && bad "${label}: a package image is set" || ok "${label}: no package image"
done

# On.
mkpeople "${J}/on" peopleTls peopleTlsClusterCA
render_ok "${J}/on" "dev clearance people, peopleTls on the cluster CA"
python3 hack/check.py --cluster "${J}/on/cluster.yaml" >/dev/null && ok "on: check passes" || bad "on: check fails"
ON="${J}/on"
has "${ON}/${CLR}" 'jwksURL: "https://people-dex[.]autopilot-system[.]svc:5557/dex/keys"' "on: the core's key URL is people-dex's https listener"
[ "$(grep -c 'jwksURL: "http://people-dex' "${ON}/${CLR}")" = 0 ] && ok "on: no http people-dex key URL is left" || bad "on: an http people-dex key URL is left"
grep -A1 'defaultPackage:' "${ON}/${TM}" | grep -q 'enabled: true' && ok "on: trust-manager's default package is on (useDefaultCAs needs it)" || bad "on: defaultPackage is not on"
PKG="$(sed -n '/^  trustManager:/,/^[a-z]/s/^    packageImageDigest: \(sha256:[0-9a-f]*\)$/\1/p' versions.yaml)"
[ -n "${PKG}" ] && has "${ON}/${TM}" "^          digest: \"${PKG}\"$" "on: the package image is pinned by digest from versions.trustManager.packageImageDigest" || bad "on: no versions.trustManager.packageImageDigest"
if [ "${HAVE_YAML}" = true ]; then
  if out="$(python3 - "${ON}/${CA}" "${ON}/${CLR}" <<'PY' 2>&1
import sys, yaml
docs = {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(open(sys.argv[1])) if d}
bad = []
own = docs[("Bundle", "hangar-cluster-ca")]
if own["spec"]["sources"] != [{"secret": {"name": "hangar-cluster-ca", "key": "ca.crt"}}] or own["spec"]["target"] != {"configMap": {"key": "ca.crt"}}:
    bad.append("the existing Bundle changed")
b = docs[("Bundle", "hangar-cluster-ca-with-public-roots")]
if b["spec"]["sources"] != [{"useDefaultCAs": True}, {"secret": {"name": "hangar-cluster-ca", "key": "ca.crt"}}]:
    bad.append(f"sources {b['spec']['sources']}")
if b["spec"]["target"] != {"configMap": {"key": "bundle.pem"}, "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "clearance-system"}}}:
    bad.append(f"target {b['spec']['target']}")
# The chart values are the Application valuesObject.
app = yaml.safe_load(open(sys.argv[2]))
v = app["spec"]["source"]["helm"]["valuesObject"]
want_vol = [{"name": "hangar-ca", "configMap": {"name": "hangar-cluster-ca-with-public-roots", "items": [{"key": "bundle.pem", "path": "bundle.pem"}]}}]
for c in ("core", "api"):
    x = v[c]
    if x.get("extraEnv") != [{"name": "SSL_CERT_FILE", "value": "/etc/hangar-ca/bundle.pem"}]:
        bad.append(f"{c}.extraEnv {x.get('extraEnv')}")
    if x.get("extraVolumes") != want_vol:
        bad.append(f"{c}.extraVolumes {x.get('extraVolumes')}")
    if x.get("extraVolumeMounts") != [{"name": "hangar-ca", "mountPath": "/etc/hangar-ca", "readOnly": True}]:
        bad.append(f"{c}.extraVolumeMounts {x.get('extraVolumeMounts')}")
if v["oidc"]["jwksURL"] != "https://people-dex.autopilot-system.svc:5557/dex/keys":
    bad.append("oidc.jwksURL")
ports = []
def walk(o):
    if isinstance(o, dict):
        if "ports" in o and isinstance(o["ports"], list) and any(isinstance(q, dict) and q.get("port") == 5556 for q in o["ports"]):
            ports.append(sorted(q["port"] for q in o["ports"]))
        for x in o.values(): walk(x)
    elif isinstance(o, list):
        for x in o: walk(x)
walk(v["networkPolicy"])
if not ports or any(p[:2] != [5556, 5557] for p in ports):
    bad.append(f"people-dex egress ports {ports}")
if bad:
    print("; ".join(bad)); sys.exit(1)
PY
  )"; then ok "on: the second Bundle (public roots + cluster CA, bundle.pem, clearance namespace only), the old Bundle untouched, SSL_CERT_FILE on core and api, egress to 5557"; else bad "on: ${out}"; fi
fi
# The Clearance namespace is the selector, not a literal: a non-default namespace follows it.
mkpeople "${J}/ns" peopleTls peopleTlsClusterCA
python3 - "${J}/ns/cluster.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]; d = yaml.safe_load(open(p))
d.setdefault("clearance", {})["namespace"] = "clr-ns"
yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PY
if nsout="$(python3 hack/render.py --cluster "${J}/ns/cluster.yaml" 2>&1)"; then
  has "${J}/ns/${CA}" 'kubernetes.io/metadata.name: "clr-ns"' "namespace: the Bundle follows clearance.namespace"
elif grep -qiE "clearance[.]namespace.*(unknown|unsupported|not a (supported|valid|known)|unrecognized)|(unknown|unsupported|unrecognized).*clearance[.]namespace" <<<"${nsout}"; then
  ok "namespace: clearance.namespace is refused as an unsupported cluster.yaml key (nothing to follow)"
else bad "namespace: render failed for another reason: ${nsout}"; fi
# clearance-slack reads the same oidc.jwksURL: with Slack on (clearance 0.71.0+, slack.extraVolumes), part 2 renders for it too, and
# clearance-slack gets the same SSL_CERT_FILE, bundle mount and people-dex egress to 5557 as the core and the API.
mkpeople "${J}/slack" peopleTls peopleTlsClusterCA slack
render_ok "${J}/slack" "dev clearance people, peopleTls on the cluster CA, Slack on"
SL="${J}/slack"
has "${SL}/${CLR}" 'jwksURL: "https://people-dex[.]autopilot-system[.]svc:5557/dex/keys"' "slack: the key URL is people-dex's https listener"
[ "$(grep -c 'jwksURL: "http://people-dex' "${SL}/${CLR}")" = 0 ] && ok "slack: no http people-dex key URL is left" || bad "slack: an http people-dex key URL is left"
grep -A1 'defaultPackage:' "${SL}/${TM}" | grep -q 'enabled: true' && ok "slack: trust-manager's default package is on" || bad "slack: defaultPackage is not on"
has "${SL}/${CA}" 'name: hangar-cluster-ca-with-public-roots' "slack: the second Bundle renders"
if [ "${HAVE_YAML}" = true ]; then
  if out="$(python3 - "${SL}/${CLR}" <<'PY2' 2>&1
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))["spec"]["source"]["helm"]["valuesObject"]
bad = []
want_vol = [{"name": "hangar-ca", "configMap": {"name": "hangar-cluster-ca-with-public-roots", "items": [{"key": "bundle.pem", "path": "bundle.pem"}]}}]
for c in ("core", "api", "slack"):
    x = v[c]
    if x.get("extraEnv") != [{"name": "SSL_CERT_FILE", "value": "/etc/hangar-ca/bundle.pem"}]:
        bad.append(f"{c}.extraEnv {x.get('extraEnv')}")
    if x.get("extraVolumes") != want_vol:
        bad.append(f"{c}.extraVolumes {x.get('extraVolumes')}")
    if x.get("extraVolumeMounts") != [{"name": "hangar-ca", "mountPath": "/etc/hangar-ca", "readOnly": True}]:
        bad.append(f"{c}.extraVolumeMounts {x.get('extraVolumeMounts')}")
if not v["slack"].get("enabled"):
    bad.append("slack.enabled")
eg = v["networkPolicy"]["slack"]["extraEgress"]
dex = [r for r in eg if any((t.get("podSelector") or {}).get("matchLabels", {}).get("app.kubernetes.io/name") == "people-dex" for t in r.get("to", []) if isinstance(t, dict))]
if len(dex) != 1 or sorted(p["port"] for p in dex[0]["ports"]) != [5556, 5557]:
    bad.append(f"slack people-dex egress {dex}")
if len(eg) != 2:
    bad.append(f"slack extraEgress has {len(eg)} rules, want 2 (people-dex, the IdP peers)")
if bad:
    print("; ".join(bad)); sys.exit(1)
PY2
  )"; then ok "slack: SSL_CERT_FILE and the bundle on core, api and slack; slack egress to people-dex 5556 and 5557"; else bad "slack: ${out}"; fi
fi
has "${SL}/55-identity/people-dex/tls.yaml" 'hangar-cluster-ca' "slack: part 1 (people-dex https on the cluster CA) still renders"
out="$(python3 hack/check.py --cluster "${SL}/cluster.yaml" 2>&1)" && ok "slack: check passes" || bad "slack: check fails: ${out}"
grep -qF "SEC-2 part 2 is held" <<<"${out}" && bad "slack: the old 'held' warning is printed" || ok "slack: no 'held' warning"
# Slack with https keys needs clearance 0.71.0+ (slack.extraVolumes): an older chart is refused by check and render.
mkpeople "${J}/slack-old" peopleTls peopleTlsClusterCA slack
python3 - "${J}/slack-old/cluster.yaml" <<'PY2'
import sys, yaml
p = sys.argv[1]; d = yaml.safe_load(open(p))
d.setdefault("versions", {}).setdefault("clearance", {})["chart"] = "0.70.0"
yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PY2
out="$(python3 hack/check.py --cluster "${J}/slack-old/cluster.yaml" 2>&1)" && bad "slack, chart 0.70.0: check passes" || {
  grep -qF "0.71.0 or later" <<<"${out}" && ok "slack, chart 0.70.0: check refuses, naming 0.71.0" || bad "slack, chart 0.70.0: refused for another reason: ${out}"; }
python3 hack/render.py --cluster "${J}/slack-old/cluster.yaml" >/dev/null 2>&1 && bad "slack, chart 0.70.0: render passes" || ok "slack, chart 0.70.0: render refuses"
# Slack on without peopleTls: its people-dex egress stays 5556 only.
mkpeople "${J}/slack-off" slack
render_ok "${J}/slack-off" "dev clearance people, Slack on, no peopleTls"
SO="${J}/slack-off"
has "${SO}/${CLR}" 'jwksURL: "http://people-dex[.]autopilot-system[.]svc:5556/dex/keys"' "slack, no peopleTls: the key URL stays http 5556"
if grep -v '^ *#' "${SO}/${CLR}" | grep -qE 'SSL_CERT_FILE|hangar-cluster-ca-with-public-roots|port: 5557'; then bad "slack, no peopleTls: part 2 rendered"; else ok "slack, no peopleTls: no SSL_CERT_FILE, no bundle, no 5557"; fi
if out="$(python3 hack/check.py --cluster "${ON}/cluster.yaml" 2>&1)"; then
  grep -qF "SEC-2 part 2 is held" <<<"${out}" && bad "slack off: the warning is printed" || ok "slack off: no warning"
else bad "slack off: check fails: ${out}"; fi

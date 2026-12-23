# tests/cases/77-glidepath-jwks-https.sh (see tests/run.sh)
# group: render
# secs: 15
# needs: lab
# SEC-2 follow-up (glidepath#382): glidepath-api reads people-dex's keys over https, trusting the cluster CA's ConfigMap hangar-cluster-ca,
# only with autopilot.peopleTls and peopleTlsClusterCA (glidepath-api is in another namespace and cannot mount people-dex's Secret).
# Otherwise it keeps the http listener, as before. No new cluster.yaml key. The chart value api.oidc.jwksCAConfigMap exists only from
# glidepath#382 (main; the default pin v0.1.0 predates it), so the https URL also needs versions: {glidepath: main} (glidepath.oidcJwksCA).
echo "== 77. glidepath-api: people-dex keys over https (SEC-2 follow-up)"
G="${TMP}/glidepath-jwks"
GP=50-glidepath/glidepath-control-plane/values.yaml
mkgp() { # mkgp DIR [peopleTls] [peopleTlsClusterCA] [glidepathMain]
  local dir="$1"; shift
  new "${dir}" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
    --set components.glidepath=true --set components.trustManager=true --set components.clusterCA=true
  python3 - "${dir}/cluster.yaml" "$@" <<'PY'
import sys, yaml
p = sys.argv[1]; d = yaml.safe_load(open(p))
a = d.setdefault("autopilot", {})
a["people"] = ["acme-user"]
a["gateway"] = {"implementation": "go", "go": {"tag": "gateway-go-v0.7.0", "digest": "sha256:" + "42a47dbb0ddd3d8b874910064abe57413dfaa5813db6d841f217e419c5d04c53", "brokerUrl": "https://broker.example.dev",
    "githubOwners": ["acme"], "airframeUpperClusters": ["prod-a"], "agentXRs": {"namespaces": ["app-gate-api-cicd"], "names": {"gate-reader": "app-gate-api-cicd"}},
    "egress": {"apiServerCIDRs": ["203.0.113.10/32"]}, "plainHttp": {"glidepath": True, "logs": True, "jwks": True, "clearanceApi": True, "catalog": True}}}
if "peopleTls" in sys.argv[2:]:
    a["peopleTls"] = True
if "peopleTlsClusterCA" in sys.argv[2:]:
    a["peopleTlsClusterCA"] = True
if "glidepathMain" in sys.argv[2:]:
    d.setdefault("versions", {})["glidepath"] = "main"
yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PY
}

for variant in none peopleTls; do
  d="${G}/${variant}"
  if [ "${variant}" = none ]; then mkgp "${d}"; else mkgp "${d}" peopleTls; fi
  render_ok "${d}" "glidepath people, ${variant}"
  has "${d}/${GP}" 'jwksUrl: "http://people-dex[.]autopilot-system[.]svc:5556/dex/keys"' "${variant}: glidepath-api reads the http key listener"
  grep -qE '^ *jwksCAConfigMap:|svc:5557' "${d}/${GP}" && bad "${variant}: https or a CA ConfigMap rendered" || ok "${variant}: no 5557, no jwksCAConfigMap"
done

# All four switches on, default pin (v0.1.0, predates #382): the chart would ignore jwksCAConfigMap, so the http URL stays.
d="${G}/pin"
mkgp "${d}" peopleTls peopleTlsClusterCA
render_ok "${d}" "glidepath people, all switches, default pin"
has "${d}/${GP}" 'jwksUrl: "http://people-dex[.]autopilot-system[.]svc:5556/dex/keys"' "pin: default pin keeps the http key listener"
grep -qE '^ *jwksCAConfigMap:|svc:5557' "${d}/${GP}" && bad "pin: https or a CA ConfigMap rendered" || ok "pin: no 5557, no jwksCAConfigMap"
[ "$(grep -c 'jwksUrl:' "${d}/${GP}")" = 1 ] && ok "pin: exactly one jwksUrl" || bad "pin: not exactly one jwksUrl"

d="${G}/on"
mkgp "${d}" peopleTls peopleTlsClusterCA glidepathMain
render_ok "${d}" "glidepath people, peopleTls on the cluster CA"
python3 hack/check.py --cluster "${d}/cluster.yaml" >/dev/null && ok "on: check passes" || bad "on: check fails"
has "${d}/${GP}" 'jwksUrl: "https://people-dex[.]autopilot-system[.]svc:5557/dex/keys"' "on: glidepath-api reads the https key listener"
has "${d}/${GP}" 'jwksCAConfigMap: hangar-cluster-ca$' "on: glidepath-api trusts ConfigMap hangar-cluster-ca"
[ "$(grep -c 'jwksUrl:' "${d}/${GP}")" = 1 ] && ok "on: exactly one jwksUrl" || bad "on: not exactly one jwksUrl"
grep -q 'people-dex[.]autopilot-system[.]svc:5556' "${d}/${GP}" && bad "on: an http people-dex URL is left" || ok "on: no http people-dex URL left"

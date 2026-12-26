# tests/cases/84-platform-https.sh (see tests/run.sh)
# group: render
# secs: 20
echo "== 84. https for every platform host on the Gateway (gateway.platformHTTPS, SEC-13)"
# Unset or false: the render is what it was before the key existed. true: the wildcard listener and its certificate, and nothing else
# changes; with Clearance (its own https listeners on), without it, and on a cluster that runs only the witness.
PH="${TMP}/platform-https"
PH_GW="10-crds-operators/traefik/gateway.yaml"
PH_CERT="10-crds-operators/cluster-ca/platform-gateway-tls.yaml"
PH_DEV=(dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod)
PH_PROD=(prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme
  --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev)
new "${PH}/clearance/unset" "${PH_DEV[@]}" --set components.clearance=true --set clearance.tls.gatewayBackendTLS=true \
  --set clearance.tls.gatewayHTTPS=true --set 'autopilot.people=[alice]'
new "${PH}/plain/unset" "${PH_PROD[@]}" --set components.clearance=false
new "${PH}/witness/unset" "${PH_PROD[@]}" "${WIT_SET[@]}"
# The others are unset/'s cluster.yaml plus the key (merge_yaml), so the generated values are the same and the renders compare.
for c in clearance plain witness; do
  for x in false true; do
    mkdir -p "${PH}/${c}/${x}"
    python3 tests/merge_yaml.py "${PH}/${c}/unset/cluster.yaml" "gateway: {platformHTTPS: ${x}}" >"${PH}/${c}/${x}/cluster.yaml"
  done
  for x in unset false true; do render_ok "${PH}/${c}/${x}" "platform https, ${c}, ${x}"; done
  python3 hack/check.py --cluster "${PH}/${c}/true/cluster.yaml" >/dev/null 2>&1 && ok "platform https, ${c}: true passes check" || bad "platform https, ${c}: true fails check"
  expect "${PH}/${c}/unset" "platform https, ${c}, unset" "${PH_GW}" '!'"${PH_CERT}"
  expect "${PH}/${c}/true" "platform https, ${c}, true" "${PH_CERT}"
done
expect "${PH}/plain/true" "platform https without Clearance" '!55-clearance' '!56-clearance-witness'
expect "${PH}/witness/true" "platform https with only the witness" '!55-clearance' 56-clearance-witness/routes.yaml

if [ "${HAVE_YAML}" = true ]; then
  for c in clearance plain witness; do
    if out="$(python3 - "${PH}/${c}" "${c}" "${PH_GW}" "${PH_CERT}" <<'PY' 2>&1
import os, sys, yaml
root, case, GW, CERT = sys.argv[1:]

def tree(x):
    out = {}
    base = os.path.join(root, x)
    for d, _, fs in os.walk(base):
        for f in fs:
            rel = os.path.relpath(os.path.join(d, f), base)
            if rel != "cluster.yaml" and not f.startswith(".apron"):
                out[rel] = open(os.path.join(d, f), "rb").read()
    return out

unset, off, on = tree("unset"), tree("false"), tree("true")
# Not vacuous: a failed or empty render has no files to compare.
for name, t in (("unset", unset), ("false", off), ("true", on)):
    assert len(t) > 50 and b"kind: Gateway\n" in t.get(GW, b""), f"{name}: {len(t)} files, no whole render to compare"
assert unset == off, f"false differs from unset: {sorted(k for k in unset.keys() | off.keys() if unset.get(k) != off.get(k))[:5]}"
differ = {k for k in unset.keys() | on.keys() if unset.get(k) != on.get(k)}
assert differ == {GW, CERT}, f"files that differ: {sorted(differ)}"
# Without the key's one block the template is the one from before the key, and unset is true without that block.
lines = open(os.path.join("templates", GW)).read().split("\n")
at = [i for i, l in enumerate(lines) if l.startswith("#@if") and "gateway.platformHTTPS" in l]
assert len(at) == 1, at
end = next(i for i in range(at[0], len(lines)) if lines[i].strip() == "#@end")
assert "platform" not in "\n".join(lines[:at[0]] + lines[end + 1:]).lower(), "the key shows outside its block"
domain = yaml.safe_load(open(os.path.join(root, "true", "cluster.yaml"))).get("domain") or {"clearance": "hangar-dev.local"}.get(case, "hangar-prod.local")
block = ("\n".join(lines[at[0] + 1:end]) + "\n").replace("@@CLUSTER_DOMAIN@@", domain).encode()
assert on[GW].count(block) == 1 and on[GW].replace(block, b"") == unset[GW], "true is not unset plus the block"

docs = lambda b: [d for d in yaml.safe_load_all(b) if d]  # noqa: E731
gw = next(d for d in docs(on[GW]) if d["kind"] == "Gateway")
ls = {l["name"]: l for l in gw["spec"]["listeners"]}
assert ls["web"]["port"] == 80 and ls["web"]["protocol"] == "HTTP", "the http listener changed"
own = {"clearance-https", "clearance-api-https"} if case == "clearance" else set()
assert set(ls) == {"web", "platform-https"} | own, sorted(ls)
keys = [(l["protocol"], l["port"], l.get("hostname")) for l in ls.values()]
assert len(set(keys)) == len(keys), f"listeners that are not distinct: {keys}"
l, wild = ls["platform-https"], "*." + domain
assert (l["protocol"], l["port"], l["hostname"], l["tls"]["mode"], l["allowedRoutes"]) == \
    ("HTTPS", 443, wild, "Terminate", {"namespaces": {"from": "All"}}), l
cert, = docs(on[CERT])
assert cert["kind"] == "Certificate" and cert["metadata"]["namespace"] == gw["metadata"]["namespace"], cert["metadata"]
assert l["tls"]["certificateRefs"] == [{"kind": "Secret", "name": cert["spec"]["secretName"]}], l["tls"]
assert cert["spec"]["dnsNames"] == [wild], cert["spec"]["dnsNames"]
assert cert["spec"]["issuerRef"] == {"name": "hangar-cluster-ca", "kind": "ClusterIssuer", "group": "cert-manager.io"}, cert["spec"]["issuerRef"]

# Every platform host: one level under the domain, on this Gateway, on a route that names no listener.
want = {"argocd-apps", "rekor", "minio"} if case == "clearance" else {"argocd-apps"}
want |= {"clearance": {"autopilot", "autopilot-api"}, "witness": {"witness"}}.get(case, set())
seen = {}
for rel, body in on.items():
    if not rel.endswith(".yaml") or b"kind: HTTPRoute" not in body or "/chart/" in rel or rel.endswith("gateway-api/install.yaml"):
        continue
    for d in docs(body):
        if d.get("kind") == "HTTPRoute":
            for h in d["spec"]["hostnames"]:
                seen.setdefault(h, []).extend(d["spec"]["parentRefs"])
for h in sorted(want):
    refs = seen.get(f"{h}.{domain}")
    assert refs, f"no route for {h}.{domain}: {sorted(seen)}"
    for r in refs:
        assert (r["name"], r["namespace"]) == (gw["metadata"]["name"], gw["metadata"]["namespace"]), (h, r)
        assert "sectionName" not in r and "port" not in r, f"{h}: the route names a listener: {r}"
if case == "clearance":
    # glidepath-api's HTTPRoute is Glidepath's chart's; Apron gives it the host.
    vals = yaml.safe_load(on["50-glidepath/glidepath-control-plane/values.yaml"])
    assert vals["api"]["route"]["hostname"] == f"glidepath-api.{domain}", vals["api"].get("route")
PY
    )"; then ok "platform https, ${c}: unset and false are the old render; true adds the wildcard listener and its certificate, and covers the hosts"
    else bad "platform https, ${c}: $(tail -1 <<<"${out}")"; fi
  done
fi

ph_refused() { # ph_refused LABEL WANT PROFILE NAME RUNTIME ...: render and check both refuse, naming WANT
  local label="$1" want="$2" out; shift 2
  new "${PH}/bad" "$@"
  out="$(python3 hack/check.py --cluster "${PH}/bad/cluster.yaml" 2>&1)" && { bad "${label}: check accepted it"; return; }
  grep -qF -- "${want}" <<<"${out}" || { bad "${label}: check's refusal: ${out}"; return; }
  out="$(python3 hack/render.py --cluster "${PH}/bad/cluster.yaml" 2>&1)" && { bad "${label}: rendered"; return; }
  grep -qF -- "${want}" <<<"${out}" && ok "${label} is refused" || bad "${label}: render's refusal: ${out}"
}
ph_refused "platform https without the cluster CA" "gateway.platformHTTPS needs components.clusterCA" "${PH_PROD[@]}" \
  --set components.clusterCA=false --set components.dex=false --set gateway.platformHTTPS=true
ph_refused "platform https without the routes" "gateway.platformHTTPS needs components.gatewayRoutes" "${PH_PROD[@]}" \
  --set components.gatewayRoutes=false --set gateway.platformHTTPS=true
ph_refused "platform https behind a load balancer that ends TLS" "gateway.platformHTTPS cannot work with traefik.loadBalancer.certificateArn" \
  prod eks-prod eks --repo-url https://github.com/acme/gitops-cluster-eks-prod --scm-owner acme --fleet-hub eks-dev \
  --fleet-repo-url https://github.com/acme/gitops-cluster-eks-dev --set "traefik.loadBalancer.certificateArn=${CERT}" --set gateway.platformHTTPS=true
ph_refused "platform https that is not a bool" "gateway.platformHTTPS is true or false" "${PH_PROD[@]}" --set gateway.platformHTTPS=yes-please

# tests/cases/11-cluster-ca.sh (see tests/run.sh)
# group: render
# secs: 6
# needs: lab
echo "== 1-ca. trust-manager and the cluster CA (A-19)"
# Off by default without Clearance (on with it, SEC-3c): neither renders. On: the chart and its image are pinned (the image by digest), no public-CA package image runs,
# the CA is ECDSA P-256 with its key never rotated, and the Bundle writes ConfigMap hangar-cluster-ca (key ca.crt) to every namespace.
# SEC-3c: dev has Clearance and cert-manager, so both default on there; prod (no Clearance) keeps them off.
expect "${LAB}/dev" "dev/kiac default" '10-crds-operators/trust-manager/application.yaml' '10-crds-operators/cluster-ca/ca.yaml'
# SEC-4: prod (no Clearance, but Dex) defaults the CA on too: function-dex v0.1.13 and later need it
expect "${LAB}/prod" "prod/kind default (Dex needs the CA)" '10-crds-operators/trust-manager/application.yaml' '10-crds-operators/cluster-ca/ca.yaml'
CAD="${TMP}/cluster-ca"
new "${CAD}/on" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.trustManager=true --set components.clusterCA=true
render_ok "${CAD}/on" "dev trustManager + clusterCA"
TMA="${CAD}/on/10-crds-operators/trust-manager/application.yaml"
CAY="${CAD}/on/10-crds-operators/cluster-ca/ca.yaml"
TMV="$(sed -n 's/^    chart: \(v[0-9.]*\)$/\1/p' <(sed -n '/^  trustManager:/,/imageDigest/p' versions.yaml))"
TMD="$(sed -n 's/^    imageDigest: \(sha256:[0-9a-f]*\)$/\1/p' <(sed -n '/^  trustManager:/,/imageDigest/p' versions.yaml))"
[ -n "${TMV}" ] && [ -n "${TMD}" ] && ok "versions.trustManager: chart ${TMV}, image ${TMD:0:19}..." || bad "versions.trustManager: no chart or digest read"
has "${TMA}" "targetRevision: ${TMV}$" "trust-manager: the chart is pinned from versions.trustManager.chart"
has "${TMA}" "tag: \"${TMV}\"" "trust-manager: the image tag is the chart version"
has "${TMA}" "digest: \"${TMD}\"" "trust-manager: the image index is pinned by digest"
has "${TMA}" 'namespace: cert-manager$' "trust-manager: installs into cert-manager, its trust namespace"
grep -A1 'defaultPackage:' "${TMA}" | grep -q 'enabled: false' && ok "trust-manager: no public-CA package image" || bad "trust-manager: defaultPackage is not off"
grep -A1 'secretTargets:' "${TMA}" | grep -q 'enabled: false' && ok "trust-manager: no Secret targets" || bad "trust-manager: secretTargets is not off"
has "${CAD}/on/10-crds-operators/cluster-ca/application.yaml" 'path: 10-crds-operators/cluster-ca$' "cluster CA: its own Application"
if [ "${HAVE_YAML}" = true ]; then
  if out="$(python3 - "${CAY}" <<'PY' 2>&1
import sys, yaml
docs = {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(open(sys.argv[1])) if d}
bad = []
ca = docs[("Certificate", "hangar-cluster-ca")]
s = ca["spec"]
if not (s.get("isCA") is True and s.get("secretName") == "hangar-cluster-ca" and ca["metadata"].get("namespace") == "cert-manager"):
    bad.append("the CA Certificate is not isCA hangar-cluster-ca in cert-manager")
if s.get("privateKey") != {"algorithm": "ECDSA", "size": 256, "rotationPolicy": "Never"}:
    bad.append(f"CA key {s.get('privateKey')}")
if s.get("duration") != "87600h":
    bad.append("CA duration is not 10 years")
if s.get("issuerRef", {}).get("name") != "hangar-cluster-ca-bootstrap" or s["issuerRef"].get("kind") != "ClusterIssuer":
    bad.append("the CA is not signed by the bootstrap ClusterIssuer")
if docs[("ClusterIssuer", "hangar-cluster-ca-bootstrap")]["spec"] != {"selfSigned": {}}:
    bad.append("the bootstrap issuer is not self-signed")
if docs[("ClusterIssuer", "hangar-cluster-ca")]["spec"] != {"ca": {"secretName": "hangar-cluster-ca"}}:
    bad.append("the CA ClusterIssuer does not sign with hangar-cluster-ca")
b = docs[("Bundle", "hangar-cluster-ca")]
if b["apiVersion"] != "trust.cert-manager.io/v1alpha1":
    bad.append("Bundle apiVersion " + b["apiVersion"])
if b["spec"].get("sources") != [{"secret": {"name": "hangar-cluster-ca", "key": "ca.crt"}}]:
    bad.append(f"Bundle sources {b['spec'].get('sources')} (want only the CA Secret's ca.crt)")
if b["spec"].get("target") != {"configMap": {"key": "ca.crt"}}:
    bad.append(f"Bundle target {b['spec'].get('target')} (want a ConfigMap, key ca.crt, every namespace: no namespaceSelector)")
if bad:
    print("; ".join(bad))
    sys.exit(1)
PY
  )"; then
    ok "cluster CA: self-signed bootstrap -> CA (P-256, 10y, key kept) -> CA ClusterIssuer; the Bundle publishes only ca.crt to every namespace"
  else
    bad "cluster CA: ${out}"
  fi
fi
# SEC-4: function-dex's client certificate for Dex's mutual-TLS admin API: only with the cluster CA (and dex), from its ClusterIssuer, short-lived,
# mounted through function-dex's own runtime config; Crossplane may compose Certificates (the server's serving certificate).
XPD="${CAD}/on/10-crds-operators/crossplane"
FDC="${CAD}/on/10-crds-operators/function-dex-client"
expect "${CAD}/on" "dev trustManager + clusterCA" '10-crds-operators/function-dex-client/certificate.yaml' '10-crds-operators/function-dex-client/application.yaml' '!10-crds-operators/crossplane/function-dex-client-cert.yaml' '10-crds-operators/crossplane/function-dex-runtime.yaml'
# SEC-3c/SEC-4: dev defaults the cluster CA on (Clearance or Dex, with cert-manager), so the dex client certificate renders by default there and on prod.
expect "${LAB}/dev" "dev/kiac default (cluster CA on by default)" '10-crds-operators/function-dex-client/certificate.yaml' '10-crds-operators/crossplane/function-dex-runtime.yaml'
expect "${LAB}/prod" "prod/kind default (Dex needs the CA)" '10-crds-operators/function-dex-client/certificate.yaml' '10-crds-operators/crossplane/function-dex-runtime.yaml'
# SEC-4: function-dex v0.1.13 and later have no plaintext fallback, so Dex without the cluster CA is refused (components.dex: false is the way out)
new "${CAD}/noca" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.clusterCA=false
out="$(python3 hack/render.py --cluster "${CAD}/noca/cluster.yaml" 2>&1)" && bad "components.dex without components.clusterCA rendered" \
  || { grep -qF "components.dex needs components.clusterCA" <<<"${out}" && ok "components.dex without components.clusterCA is refused" || bad "dex without the cluster CA: ${out}"; }
new "${CAD}/nodex" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.clusterCA=false --set components.dex=false
render_ok "${CAD}/nodex" "dev with components.dex=false and components.clusterCA=false"
expect "${CAD}/nodex" "dev without dex or the cluster CA" '!10-crds-operators/function-dex-client/certificate.yaml' '!10-crds-operators/crossplane/function-dex-runtime.yaml'
has "${FDC}/certificate.yaml" 'name: hangar-cluster-ca,' "function-dex client certificate: signed by the cluster CA ClusterIssuer"
has "${FDC}/certificate.yaml" 'usages: \[digital signature, key encipherment, client auth\]' "function-dex client certificate: client auth"
has "${FDC}/certificate.yaml" 'duration: 24h' "function-dex client certificate: short-lived"
# SEC-4 follow-up (I-8): the Certificate needs cert-manager's webhook and the cluster CA, so it is not in crossplane-packages' directory; its own app retries with backoff.
has "${FDC}/application.yaml" 'name: function-dex-client$' "function-dex client certificate: its own Argo CD app"
has "${FDC}/application.yaml" 'path: 10-crds-operators/function-dex-client$' "function-dex client certificate app: syncs its own directory, not crossplane-packages'"
has "${FDC}/application.yaml" 'limit: 10$' "function-dex client certificate app: retries with backoff while cert-manager's webhook and the CA come up"
if grep -rq 'kind: Certificate' "${XPD}"; then bad "crossplane-packages holds a Certificate (it would wait on cert-manager's webhook)"; else ok "crossplane-packages holds no cert-manager object"; fi
has "${XPD}/function-dex-runtime.yaml" 'mountPath: /etc/function-dex/tls' "function-dex runtime config: mounts the client certificate where the function reads it"
has "${XPD}/function-dex-runtime.yaml" 'secretName: function-dex-client-tls' "function-dex runtime config: the certificate's Secret"
has "${XPD}/functions.yaml" 'name: function-dex-runtime$' "function-dex uses its own runtime config"
has "${XPD}/native-resources-rbac.yaml" 'cert-manager.io' "Crossplane may compose cert-manager Certificates"
if grep -q 'function-dex' "${CAD}/nodex/10-crds-operators/crossplane/functions.yaml"; then bad "function-dex rendered with components.dex off"; else ok "no dex: no function-dex package or runtime config ref"; fi
for c in "components.clusterCA=true:components.clusterCA needs components.certManager" \
         "components.trustManager=true:components.trustManager needs components.certManager"; do
  new "${CAD}/bad" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
    --set components.certManager=false --set "${c%%:*}" --set components.trustManager=true
  out="$(python3 hack/render.py --cluster "${CAD}/bad/cluster.yaml" 2>&1)" && bad "${c%%:*} without cert-manager rendered" \
    || { grep -qF "${c#*:}" <<<"${out}" && ok "${c%%:*} without cert-manager is refused" || bad "${c%%:*} without cert-manager: ${out}"; }
done
new "${CAD}/notm" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.trustManager=false --set components.clusterCA=true
out="$(python3 hack/render.py --cluster "${CAD}/notm/cluster.yaml" 2>&1)" && bad "clusterCA without trustManager rendered" \
  || { grep -qF "components.clusterCA needs" <<<"${out}" && ok "clusterCA without trustManager is refused" || bad "clusterCA without trustManager: ${out}"; }
new "${CAD}/nodig" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.trustManager=true --set versions.trustManager.imageDigest=latest
out="$(python3 hack/render.py --cluster "${CAD}/nodig/cluster.yaml" 2>&1)" && bad "trustManager with no image digest rendered" \
  || { grep -qF "versions.trustManager.imageDigest" <<<"${out}" && ok "trustManager without an image digest is refused" || bad "trustManager without a digest: ${out}"; }

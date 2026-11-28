# tests/cases/59-jwks-url.sh (see tests/run.sh)
# group: render
# secs: 6
# needs: lab eks go-gateway
echo "== AW-3: one JWKS helper, derived from the issuer"
# one test per issuer type (the helper itself), then what each consumer renders
out="$(python3 - <<'PY'
import sys
sys.path.insert(0, "hack")
from apronlib import ApronError, jwks_url
EKS = "https://oidc.eks.us-east-1.amazonaws.com/id/ABCDEF0123456789"
errs = []
def want(label, got, exp):
    if got != exp: errs.append(f"{label}: {got!r} != {exp!r}")
want("eks by type", jwks_url("https://x.example/a/", "eks"), "https://x.example/a/keys")
want("eks by shape", jwks_url(EKS), EKS + "/keys")
want("oidc (Dex)", jwks_url("https://dex.example/dex", "oidc"), "https://dex.example/dex/keys")
want("kubeadm", jwks_url("https://10.0.0.1:6443", "kubeadm"), "https://10.0.0.1:6443/openid/v1/jwks")
want("published", jwks_url("https://pub.example/oidc/lab/", "published"), "https://pub.example/oidc/lab/jwks.json")
want("explicit", jwks_url("https://i.example", "explicit", "https://i.example/custom/keys"), "https://i.example/custom/keys")
want("explicit beats the type", jwks_url(EKS, "eks", "https://k.example/jwks"), "https://k.example/jwks")
want("no issuer", jwks_url("", "", ""), "")
def refused(label, *a):
    try:
        jwks_url(*a)
    except ApronError:
        return
    errs.append(f"{label}: accepted")
refused("an unknown type with no explicit URL", "https://idp.example/x", "weird")
refused("no type on a non-EKS issuer", "https://idp.example/x")
refused("explicit without a URL", "https://idp.example/x", "explicit")
refused("an explicit URL that is not a URL", "https://idp.example/x", "", "ftp:/nope")
print("\n".join(errs))
PY
)"
[ -z "${out}" ] && ok "jwks_url: eks, oidc, kubeadm, published, explicit give the right URL; unknown, untyped non-EKS and URL-less explicit are refused" || bad "jwks_url: ${out}"
# consumers: EKS issuer -> /keys in Clearance's foreignCluster and in every gateway workload; the lab's published issuer -> /jwks.json
JW="${K}/dev"
has "${JW}/55-clearance/clearance/application.yaml" "jwksURL: \"${ISS}/CCC3/keys\"" "eks-dev: Clearance reads Tower's EKS key set at <issuer>/keys"
for f in 55-autopilot/gateway/gateway.yaml 55-autopilot/gateway/autopilot-api.yaml; do
  has "${JW}/${f}" "name: TOWER_JWKS_URL, value: \"${ISS}/CCC3/keys\"" "eks-dev: ${f} reads TOWER_JWKS_URL at <issuer>/keys"
done
has "${LAB}/dev/55-clearance/clearance/application.yaml" 'jwksURL: "https://hangarplatform.dev/oidc/hangar-prod/jwks.json"' "lab: Clearance reads the published issuer's /jwks.json (unchanged)"
has "${LAB}/dev/55-autopilot/gateway/gateway.yaml" 'name: TOWER_JWKS_URL, value: "https://hangarplatform.dev/oidc/hangar-prod/jwks.json"' "lab: the gateway reads the same URL"
# an issuer of a type Apron does not know, with no URL, is refused at check and at render; a URL or a type fixes it
BASE=(--repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod)
new "${TMP}/jw-bad" dev hangar-dev kiac "${BASE[@]}" --set tower.issuer=https://idp.example.com/oidc/hangar-prod
if python3 hack/check.py --cluster "${TMP}/jw-bad/cluster.yaml" >/dev/null 2>"${TMP}/jw-bad.err"; then bad "check accepted a Tower issuer of unknown type with no URL"
else grep -q 'tower.issuerType' "${TMP}/jw-bad.err" && ok "check refuses a Tower issuer of unknown type with no URL, naming tower.issuerType" || bad "check refused for another reason: $(head -1 "${TMP}/jw-bad.err")"; fi
if python3 hack/render.py --cluster "${TMP}/jw-bad/cluster.yaml" --no-check >/dev/null 2>"${TMP}/jw-bad.rerr"; then bad "render accepted a Tower issuer of unknown type with no URL"
else grep -q 'tower.issuerType' "${TMP}/jw-bad.rerr" && ok "render refuses it too" || bad "render refused for another reason: $(head -1 "${TMP}/jw-bad.rerr")"; fi
# no tower.cluster: nothing names a key set, so an issuer of unknown type does not stop the render (check does not look either)
new "${TMP}/jw-notower" prod hangar-prod kind --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --set tower.issuer=https://idp.example.com/oidc/x
python3 hack/check.py --cluster "${TMP}/jw-notower/cluster.yaml" >/dev/null 2>&1 && ok "no tower.cluster: check passes with an issuer of unknown type" || bad "no tower.cluster: check refused"
render_ok "${TMP}/jw-notower" "no tower.cluster, issuer of unknown type"
new "${TMP}/jw-kubeadm" dev hangar-dev kiac "${BASE[@]}" --set tower.issuer=https://idp.example.com/oidc/hangar-prod --set tower.issuerType=kubeadm
render_ok "${TMP}/jw-kubeadm" "Tower issuer type kubeadm"
has "${TMP}/jw-kubeadm/55-clearance/clearance/application.yaml" 'jwksURL: "https://idp.example.com/oidc/hangar-prod/openid/v1/jwks"' "kubeadm: Clearance reads <issuer>/openid/v1/jwks"
new "${TMP}/jw-exp" dev hangar-dev kiac "${BASE[@]}" --set tower.issuer=https://idp.example.com/oidc/hangar-prod --set tower.jwksUrl=https://idp.example.com/keys/set.json
render_ok "${TMP}/jw-exp" "Tower issuer with an explicit JWKS URL"
has "${TMP}/jw-exp/55-autopilot/gateway/gateway.yaml" 'name: TOWER_JWKS_URL, value: "https://idp.example.com/keys/set.json"' "explicit: the gateway reads the given URL"
# the Go gateway (case go-gateway renders eks-dev with it)
for f in 55-autopilot/gateway/gateway-go.yaml 55-autopilot/gateway/autopilot-api-go.yaml; do
  has "${K}/go/${f}" "name: TOWER_JWKS_URL, value: \"${ISS}/CCC3/keys\"" "eks-dev, Go gateway: ${f} reads TOWER_JWKS_URL at <issuer>/keys"
done
# no consumer builds the path: /jwks.json, /keys, /openid/v1/jwks are built only in the helper
leak="$(grep -rnE '"/(jwks\.json|openid/v1/jwks)"|\+ *"/jwks\.json|\{[a-z_.]*issuer[a-z_.]*\}/jwks' hack/*.py | grep -v '^hack/apronlib.py' | head -3)"
[ -z "${leak}" ] && ok "no JWKS path is built outside hack/apronlib.py" || bad "a JWKS path is built outside the helper: ${leak}"

# tests/cases/57-fleet-endpoint.sh (see tests/run.sh)
# group: render
# secs: 4
# needs: lab eks
# M-1: a fleet record may carry the cluster's API endpoint (apiServer, an https URL) and CA (caData, base64 of a PEM certificate).
# `apron fleet add` fills them from runtime.eks.apiServer / caData, `apron check` refuses a bad one, and a cluster without them
# gets a record byte for byte as before. A placeholder certificate stands in for a real one.
FE="${TMP}/fleet-endpoint"; mkdir -p "${FE}"
EP_API="https://ABCDEF0123456789.gr7.us-east-1.eks.example.test"
# A real (throwaway, self-signed) certificate: the check parses the DER body, so a placeholder body is refused.
EP_CA="$(openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout /dev/null -subj "/CN=example-ca" -days 3650 2>/dev/null | base64 | tr -d '\n')"
[ -n "${EP_CA}" ] || bad "openssl produced no test certificate"
mkdir -p "${FE}/prod"
cp "${K}/prod/cluster.yaml" "${FE}/prod/cluster.yaml"
printf 'runtime:\n  type: eks\n  eks: {region: us-east-1, apiServer: "%s", caData: "%s"}\n' "${EP_API}" "${EP_CA}" >"${FE}/prod/ep.yaml"
vals() { python3 hack/render.py --cluster "$1" --print-values --apron-root "${APRON}"; }
# The record without them: what fleet add writes for the unchanged eks-prod cluster.yaml.
python3 hack/apron_fleet.py add --fleet "${FE}/plain.yaml" --values-json "$(vals "${K}/prod/cluster.yaml")" >/dev/null 2>&1
if grep -q 'apiServer\|caData' "${FE}/plain.yaml"; then bad "fleet add: a cluster without an endpoint got apiServer or caData"
else ok "fleet add: a cluster without an endpoint gets a record without apiServer or caData"; fi
# With the endpoint in cluster.yaml (a second cluster.yaml, runtime.eks.* set through --set at init time).
new "${FE}/withep" prod eks-prod eks --repo-url https://github.com/acme/gitops-eks-prod --scm-owner acme \
  --domain eks-prod.aws.example.dev --fleet-hub eks-dev --fleet-repo-url https://github.com/acme/gitops-eks-dev \
  --set "infisical.url=${INF}" --set "issuer=${ISS}/BBB2" --set components.towerAccess=false \
  --set components.towerAccessHub=true --set fleet.relayUrl=https://relay.eks-dev.aws.example.dev \
  --set "runtime.eks.apiServer=${EP_API}" --set "runtime.eks.caData=${EP_CA}"
printf 'tower: {cluster: eks-man, issuer: %s/CCC3, domain: eks-man.aws.example.dev, baseUrl: https://backstage.eks-man.aws.example.dev}\n' "${ISS}" >>"${FE}/withep/cluster.yaml"
printf 'traefik: {loadBalancer: {certificateArn: %s, sourceRanges: [203.0.113.7/32]}}\nroles: [workloads]\n' "${CERT}" >>"${FE}/withep/cluster.yaml"
if python3 hack/apron_fleet.py add --fleet "${FE}/withep.yaml" --values-json "$(vals "${FE}/withep/cluster.yaml")" >/dev/null 2>"${FE}/err" \
   && grep -qF "apiServer: ${EP_API}" "${FE}/withep.yaml" && grep -qF "caData: ${EP_CA}" "${FE}/withep.yaml"; then
  ok "fleet add: apiServer and caData come from runtime.eks"
else bad "fleet add: endpoint from runtime.eks: $(cat "${FE}/err" 2>/dev/null)"; fi
python3 hack/check.py --cluster "${FE}/withep/cluster.yaml" --fleet "${FE}/withep.yaml" >/dev/null 2>"${FE}/err" \
  && ok "check: a record with a good endpoint passes" || bad "check: a good endpoint refused: $(cat "${FE}/err")"
# Negative: http, credentials in the URL, a non-PEM CA, a private key, a CA that is not base64. fleet add and check both refuse.
KEYB64="$(printf -- '-----BEGIN PRIVATE KEY-----\nQUJD\n-----END PRIVATE KEY-----\n' | base64 | tr -d '\n')"
NOTPEM="$(printf 'not a certificate' | base64 | tr -d '\n')"
neg() { # neg LABEL FIELD VALUE WANT
  local f="${FE}/neg.yaml"; cp "${FE}/withep.yaml" "${f}"
  python3 - "${f}" "$2" "$3" <<'PY'
import sys, yaml
p, k, v = sys.argv[1:]
d = yaml.safe_load(open(p)); d["clusters"][0][k] = v; yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PY
  local out; out="$(python3 hack/check.py --cluster "${FE}/withep/cluster.yaml" --fleet "${f}" 2>&1)" && { bad "$1: check accepted it"; return; }
  grep -qF -- "$4" <<<"${out}" && ok "$1 is refused by check" || bad "$1: check's refusal: ${out}"
  python3 hack/apron_fleet.py add --fleet "${FE}/neg-add.yaml" --values-json "$(vals "${FE}/withep/cluster.yaml")" \
    "--$5" "$3" >/dev/null 2>"${FE}/err" && { bad "$1: fleet add accepted it"; return; }
  grep -qF -- "$4" "${FE}/err" && ok "$1 is refused by fleet add" || bad "$1: fleet add's refusal: $(cat "${FE}/err")"
}
neg "an http apiServer" apiServer "http://plain.example.test" "apiServer must be an https URL" api-server
neg "an apiServer with credentials" apiServer "https://user:pw@api.example.test" "must not carry credentials" api-server
neg "an apiServer with a non-numeric port" apiServer "https://api.example.test:not-a-port" "apiServer must be an https URL" api-server
neg "an apiServer with an out-of-range port" apiServer "https://api.example.test:99999" "apiServer must be an https URL" api-server
neg "a caData whose certificate body is not DER" caData "$(printf -- '-----BEGIN CERTIFICATE-----\nQUJD\n-----END CERTIFICATE-----\n' | base64 | tr -d '\n')" "caData must be the base64 of a PEM certificate" ca-data
neg "a non-PEM caData" caData "${NOTPEM}" "caData must be the base64 of a PEM certificate" ca-data
neg "a caData holding a private key" caData "${KEYB64}" "caData must be the base64 of a PEM certificate" ca-data
neg "a caData that is not base64" caData "not base64!" "caData must be the base64 of a PEM certificate" ca-data
# A bad runtime.eks value is refused at the cluster too.
sed "s#apiServer: ${EP_API}#apiServer: http://x.example.test#" "${FE}/withep/cluster.yaml" >"${FE}/bad-cluster.yaml"
out="$(python3 hack/check.py --cluster "${FE}/bad-cluster.yaml" 2>&1)" && bad "check: runtime.eks.apiServer http accepted" \
  || { grep -qF "runtime.eks.apiServer must be an https URL" <<<"${out}" && ok "check: runtime.eks.apiServer over http is refused" || bad "check: ${out}"; }
# runtime.eks is read only on an eks cluster: a leftover block on another runtime writes nothing.
python3 - "${FE}/withep/cluster.yaml" "${FE}/leftover.json" <<'PY'
import json, sys, yaml
v = json.loads(__import__("subprocess").check_output(["python3", "hack/render.py", "--cluster", sys.argv[1], "--print-values", "--apron-root", "."]))
v["runtime"]["type"] = "existing"
json.dump(v, open(sys.argv[2], "w"))
PY
python3 hack/apron_fleet.py add --fleet "${FE}/leftover.yaml" --values-json "$(cat "${FE}/leftover.json")" >/dev/null 2>"${FE}/err"
if [ -f "${FE}/leftover.yaml" ] && ! grep -q 'apiServer\|caData' "${FE}/leftover.yaml"; then ok "fleet add: a leftover runtime.eks on an existing cluster is not read"
else bad "fleet add: read runtime.eks on a non-eks runtime: $(cat "${FE}/err")"; fi

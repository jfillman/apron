# tests/cases/47-go-gateway-checks.sh (see tests/run.sh)
# group: render
# secs: 5
# needs: eks go-gateway
G="${K}/go/55-autopilot/gateway"
GD="${K}/dev"
refuse "go without the cluster's own settings" "${GD}" 'autopilot: {gateway: {implementation: go}}'
refuse "an unknown implementation" "${GD}" 'autopilot: {gateway: {implementation: rust}}'
GODIG='sha256:42a47dbb0ddd3d8b874910064abe57413dfaa5813db6d841f217e419c5d04c53'
GOREST='brokerUrl: https://b.example.dev, githubOwners: [acme], airframeUpperClusters: [eks-prod], agentXRs: {namespaces: [app-a-cicd]}'
GOEGR='egress: {apiServerCIDRs: [203.0.113.10/32]}'
GOHTTP='plainHttp: {glidepath: true, logs: true, clearanceApi: true}'
GOHTTPBAD='plainHttp: {glidepath: true, logs: true, clearanceApi: true, everything: true}'  # in a variable: bash 3.2 brace-expands it inside the $(...) below
GOHTTPNOCA='plainHttp: {glidepath: true, logs: true}'
gocfg() { printf 'autopilot: {gateway: {implementation: go, go: {%s}}}' "$*"; }
refuse "go without a plain-http switch for glidepath-api's in-cluster URL" "${GD}" "$(gocfg "tag: gateway-go-v0.7.0, digest: ${GODIG}, ${GOREST}, ${GOEGR}")"
refuse "go with a mutable digest" "${GD}" "$(gocfg "tag: gateway-go-v0.7.0, digest: latest, ${GOREST}, ${GOEGR}, ${GOHTTP}")"
refuse "go with a tag that is not a Go release" "${GD}" "$(gocfg "tag: gateway-v0.9.1, digest: ${GODIG}, ${GOREST}, ${GOEGR}, ${GOHTTP}")"
refuse "go without the API server's addresses" "${GD}" "$(gocfg "tag: gateway-go-v0.7.0, digest: ${GODIG}, ${GOREST}, ${GOHTTP}")"
refuse "go without the namespaces the loader reads" "${GD}" "$(gocfg "tag: gateway-go-v0.7.0, digest: ${GODIG}, brokerUrl: https://b.example.dev, githubOwners: [acme], airframeUpperClusters: [eks-prod], ${GOEGR}, ${GOHTTP}")"
refuse "an airframeOwner outside githubOwners" "${GD}" "$(gocfg "tag: gateway-go-v0.7.0, digest: ${GODIG}, ${GOREST}, airframeOwner: other, ${GOEGR}, ${GOHTTP}")"
refuse "a plain-http switch that does not exist" "${GD}" "$(gocfg "tag: gateway-go-v0.7.0, digest: ${GODIG}, ${GOREST}, ${GOEGR}, ${GOHTTPBAD}")"
mkdir -p "${K}/gonoca" && python3 tests/merge_yaml.py "${GD}/cluster.yaml" "autopilot: {gateway: {implementation: go, clearanceCoreURL: 'http://clearance-core.clearance-system.svc:8080', clearanceApiURL: 'http://clearance-api.clearance-system.svc:8080', go: {tag: gateway-go-v0.7.0, digest: ${GODIG}, ${GOREST}, ${GOEGR}, ${GOHTTPNOCA}}}}" >"${K}/gonoca/cluster.yaml"
if python3 hack/check.py --cluster "${K}/gonoca/cluster.yaml" >/dev/null 2>"${TMP}/gonoca"; then bad "check accepted go without plainHttp.clearanceApi"
elif grep -q 'plainHttp.clearanceApi must be true' "${TMP}/gonoca"; then ok "check names go.plainHttp.clearanceApi when clearance-api's URL is plain http and the switch is off"
else bad "go without clearanceApi refused for another reason: $(head -1 "${TMP}/gonoca")"; fi
# CLEARANCE_API_URL and its allow-http switch are on serve; the read API names the URL and never gets the switch; egress reaches clearance-api (namespace rule, 8080)
has "${G}/gateway-go.yaml" 'name: CLEARANCE_API_URL, value: "http://clearance-api\.[^"]*\.svc:8080"' "go: serve has CLEARANCE_API_URL"
has "${G}/gateway-go.yaml" 'name: CLEARANCE_API_ALLOW_HTTP, value: "1"' "go: plainHttp.clearanceApi renders CLEARANCE_API_ALLOW_HTTP on serve"
if grep -q 'CLEARANCE_API_ALLOW_HTTP' "${G}/autopilot-api-go.yaml"; then bad "go: the read API got CLEARANCE_API_ALLOW_HTTP"; else ok "go: the read API does not get CLEARANCE_API_ALLOW_HTTP"; fi
CNS="$(grep -o 'name: CLEARANCE_API_URL, value: "http://clearance-api\.[^.]*' "${G}/gateway-go.yaml" | sed 's/.*clearance-api\.//')"
if python3 - "${G}/gateway-go-egress.yaml" "${CNS}" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
pol = {d["metadata"]["name"]: d for d in docs}
def reaches(d):
    for r in d["spec"]["egress"]:
        for t in r.get("to", []):
            ns = t.get("namespaceSelector", {}).get("matchLabels", {}).get("kubernetes.io/metadata.name")
            if ns == sys.argv[2] and any(p["port"] == 8080 for p in r["ports"]):
                return True
    return False
sys.exit(0 if reaches(pol["autopilot-gateway-egress"]) and not reaches(pol["autopilot-api-egress"]) else 1)
PY
then ok "go: egress lets serve reach clearance-api on 8080 and the read API has no such rule"; else bad "go: egress for clearance-api wrong (namespace ${CNS})"; fi
# a plain-http catalog opens port 80 to Tower's catalog and nothing else new
mkdir -p "${K}/gocat" && sed 's/plainHttp: {glidepath: true, logs: true, jwks: true, clearanceApi: true}/plainHttp: {glidepath: true, logs: true, jwks: true, clearanceApi: true, catalog: true}/' "${K}/go/cluster.yaml" >"${K}/gocat/cluster.yaml"
render_ok "${K}/gocat" "go with a plain-http catalog"
n80="$(grep -c 'port: 80}' "${K}/gocat/55-autopilot/gateway/gateway-go-egress.yaml")"; n80b="$(grep -c 'port: 80}' "${K}/go/55-autopilot/gateway/gateway-go-egress.yaml")"
[ "${n80}" = 3 ] && ok "go: plainHttp.catalog opens port 80 (gateway, read API; Loki's :80 is the third)" || bad "go: plainHttp.catalog port 80 rules: ${n80}"
[ "${n80b}" = 1 ] && ok "go: without plainHttp.catalog port 80 is only Loki's" || bad "go: port 80 rules without plainHttp.catalog: ${n80b}"
# SEC-11: with the https default, the Go gateway needs no plainHttp.clearanceApi and gets no CLEARANCE_API_ALLOW_HTTP
mkdir -p "${K}/gohttps" && python3 tests/merge_yaml.py "${GD}/cluster.yaml" "$(gocfg "tag: gateway-go-v0.7.0, digest: ${GODIG}, ${GOREST}, ${GOEGR}, ${GOHTTPNOCA}")" >"${K}/gohttps/cluster.yaml"
if python3 hack/check.py --cluster "${K}/gohttps/cluster.yaml" >/dev/null 2>"${TMP}/gohttps"; then ok "go: the https default passes check without plainHttp.clearanceApi"; else bad "go: https default refused: $(head -3 "${TMP}/gohttps")"; fi
render_ok "${K}/gohttps" "go with the https Clearance default"
has "${K}/gohttps/55-autopilot/gateway/gateway-go.yaml" 'name: CLEARANCE_API_URL, value: "https://clearance-api\.[^"]*\.svc:8443"' "go: serve's CLEARANCE_API_URL is https 8443 by default"
has "${K}/gohttps/55-autopilot/gateway/gateway-go.yaml" 'name: CLEARANCE_CA_FILE, value: /etc/clearance-ca/ca\.crt' "go: serve gets CLEARANCE_CA_FILE by default"
if grep -rq 'name: CLEARANCE_API_ALLOW_HTTP' "${K}/gohttps/55-autopilot/gateway"; then bad "go: CLEARANCE_API_ALLOW_HTTP rendered with an https URL"; else ok "go: no CLEARANCE_API_ALLOW_HTTP with an https URL"; fi
# the same values, complete, pass: the refusals above are each about the one thing left out
mkdir -p "${K}/gook" && python3 tests/merge_yaml.py "${GD}/cluster.yaml" "$(gocfg "tag: gateway-go-v0.7.0, digest: ${GODIG}, ${GOREST}, ${GOEGR}, ${GOHTTP}")" >"${K}/gook/cluster.yaml"
python3 hack/check.py --cluster "${K}/gook/cluster.yaml" >/dev/null 2>"${TMP}/gook" && ok "go: the complete values pass check" || bad "go: complete values refused: $(cat "${TMP}/gook")"
# SEC-11 version floor: a Go gateway older than gateway-go-v0.7.0 cannot trust the cluster CA, so it is refused while the Clearance URL is https
mkdir -p "${K}/gofloor" && python3 tests/merge_yaml.py "${GD}/cluster.yaml" "$(gocfg "tag: gateway-go-v0.6.0, digest: ${GODIG}, ${GOREST}, ${GOEGR}, ${GOHTTPNOCA}")" >"${K}/gofloor/cluster.yaml"
if python3 hack/check.py --cluster "${K}/gofloor/cluster.yaml" >/dev/null 2>"${TMP}/gofloor"; then bad "go v0.6.0 with https defaults: accepted"; elif grep -q 'gateway-go-v0\.7\.0' "${TMP}/gofloor" && grep -q 'clearance\.tls\.enabled: false' "${TMP}/gofloor"; then ok "go v0.6.0 with https defaults: refused naming gateway-go-v0.7.0 and how to restore http"; else bad "go v0.6.0 refusal lacks the v0.7.0 message: $(head -3 "${TMP}/gofloor")"; fi
mkdir -p "${K}/gofloorhttp" && python3 tests/merge_yaml.py "${GD}/cluster.yaml" "$(gocfg "tag: gateway-go-v0.6.0, digest: ${GODIG}, ${GOREST}, ${GOEGR}, ${GOHTTP}")" "clearance: {tls: {enabled: false}}" >"${K}/gofloorhttp/cluster.yaml"
python3 hack/check.py --cluster "${K}/gofloorhttp/cluster.yaml" >/dev/null 2>"${TMP}/gofloorhttp" && ok "go v0.6.0 with clearance.tls.enabled: false: passes check" || bad "go v0.6.0 with http restored refused: $(head -3 "${TMP}/gofloorhttp")"

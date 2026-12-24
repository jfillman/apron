# tests/cases/78-argocd-webhook.sh (see tests/run.sh)
# group: render
# secs: 12
# needs: lab
echo "== 1-aw. Argo CD GitHub webhook (argocd.webhook, off by default): ExternalSecrets + webhook-only routes"
# Off (the profiles' default): none of the four files and no trace of them. On: the two ExternalSecrets (Merge into each
# instance's argocd-secret) and the two HTTPRoutes routing only the webhook paths, and no other file changes. Enabled with an
# empty host or key (or without the Gateway routes) is refused by check and render.
AW="${TMP}/argocd-webhook"
ESP="01-argocd-platform/repo-creds/github-webhook-secret-external-secret.yaml"
ESA="02-argocd-apps/repo-creds/github-webhook-secret-external-secret.yaml"
RTP="60-gateway-routes/argocd-webhook-httproute.yaml"
RTA="60-gateway-routes/argocd-apps-webhook-httproute.yaml"
for d in "${LAB}/dev" "${LAB}/prod"; do
  expect "${d}" "argocd webhook default (${d##*/})" "!${ESP}" "!${ESA}" "!${RTP}" "!${RTA}"
  grep -rqE 'webhook\.github\.secret|argocd-(apps-)?webhook' "${d}" --exclude=cluster.yaml --exclude='.apron*' \
    && bad "argocd webhook default (${d##*/}): a webhook object rendered" || ok "argocd webhook default (${d##*/}): nothing webhook-related"
done

aw_new() { # aw_new DIR [more --set flags]
  local dir="$1"; shift
  new "${dir}" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "$@"
}
AWON=(--set argocd.webhook.enabled=true --set argocd.webhook.host=argocd-webhook.example.com --set argocd.webhook.secretRef.key=argocd-gh-webhook)
# on/ is off/'s cluster.yaml plus the block (merge_yaml), so the generated passwords are the same and the render can be diffed.
aw_new "${AW}/off"
mkdir -p "${AW}/on"
python3 tests/merge_yaml.py "${AW}/off/cluster.yaml" \
  'argocd: {webhook: {enabled: true, host: argocd-webhook.example.com, secretRef: {key: argocd-gh-webhook}}}' >"${AW}/on/cluster.yaml"
render_ok "${AW}/off" "argocd webhook off"
render_ok "${AW}/on" "argocd webhook on"
python3 hack/check.py --cluster "${AW}/on/cluster.yaml" >/dev/null && ok "argocd webhook on passes check" || bad "argocd webhook on fails check"
expect "${AW}/on" "argocd webhook on" "${ESP}" "${ESA}" "${RTP}" "${RTA}"
expect "${AW}/off" "argocd webhook off" "!${ESP}" "!${ESA}" "!${RTP}" "!${RTA}"
# Nothing else changes: the only differences are the four new files.
diff -rq -x cluster.yaml -x '.apron*' "${AW}/off" "${AW}/on" >"${TMP}/aw.diff"
want="$(printf 'Only in %s: %s\n' "${AW}/on/01-argocd-platform/repo-creds" github-webhook-secret-external-secret.yaml \
  "${AW}/on/02-argocd-apps/repo-creds" github-webhook-secret-external-secret.yaml \
  "${AW}/on/60-gateway-routes" argocd-apps-webhook-httproute.yaml "${AW}/on/60-gateway-routes" argocd-webhook-httproute.yaml | sort)"
[ "$(sort "${TMP}/aw.diff")" = "${want}" ] && ok "argocd webhook on: only the four new files differ from off" \
  || bad "argocd webhook on: unexpected differences: $(cat "${TMP}/aw.diff")"
if [ "${HAVE_YAML}" = true ]; then
  out="$(python3 - "${AW}/on" "${ESP}" "${ESA}" "${RTP}" "${RTA}" <<'PY' 2>&1
import os, sys, yaml
root, esp, esa, rtp, rta = sys.argv[1:]
load = lambda p: yaml.safe_load(open(os.path.join(root, p)))
for p, ns in ((esp, "argocd"), (esa, "argocd-apps")):
    es = load(p)
    assert es["kind"] == "ExternalSecret" and es["metadata"]["namespace"] == ns, (p, es["metadata"])
    t = es["spec"]["target"]
    assert t == {"name": "argocd-secret", "creationPolicy": "Merge", "deletionPolicy": "Retain"}, (p, t)
    assert es["spec"]["secretStoreRef"] == {"name": "platform-secret-store", "kind": "ClusterSecretStore"}, p
    assert es["spec"]["data"] == [{"secretKey": "webhook.github.secret", "remoteRef": {"key": "argocd-gh-webhook"}}], (p, es["spec"]["data"])
want = {rtp: ("argocd", {"/api/webhook": ("argocd-server", 80, None),
                         "/applicationset/api/webhook": ("argocd-applicationset-controller", 7000, "/api/webhook")}),
        rta: ("argocd-apps", {"/argocd-apps/api/webhook": ("argocd-apps-server", 80, "/api/webhook"),
                              "/argocd-apps/applicationset/api/webhook": ("argocd-apps-applicationset-controller", 7000, "/api/webhook")})}
for p, (ns, paths) in want.items():
    r = load(p)
    assert r["kind"] == "HTTPRoute" and r["metadata"]["namespace"] == ns, p
    assert r["spec"]["hostnames"] == ["argocd-webhook.example.com"], (p, r["spec"]["hostnames"])
    assert r["spec"]["parentRefs"] == [{"name": "hangar", "namespace": "hangar-gateway"}], (p, r["spec"]["parentRefs"])
    got = {}
    for rule in r["spec"]["rules"]:
        (m,) = rule["matches"]
        assert m["path"]["type"] == "Exact", (p, m)
        assert m.get("method") == "POST", (p, m)
        (b,) = rule["backendRefs"]
        rw = [f["urlRewrite"]["path"] for f in rule.get("filters", []) if f["type"] == "URLRewrite"]
        assert all(x == {"type": "ReplaceFullPath", "replaceFullPath": "/api/webhook"} for x in rw), (p, rw)
        rw = [x["replaceFullPath"] for x in rw]
        got[m["path"]["value"]] = (b["name"], b["port"], rw[0] if rw else None)
    assert got == paths, (p, got)
PY
  )" && ok "argocd webhook on: ExternalSecrets merge into argocd-secret; routes carry only the webhook paths, POST only" || bad "argocd webhook on: ${out}"
fi

aw_refused() { # aw_refused LABEL WANT --set ...: check and render both refuse, naming WANT
  local label="$1" want="$2" out; shift 2
  aw_new "${AW}/bad" "$@"
  out="$(python3 hack/check.py --cluster "${AW}/bad/cluster.yaml" 2>&1)" && { bad "${label}: check accepted it"; return; }
  grep -qF -- "${want}" <<<"${out}" || { bad "${label}: check's refusal: ${out}"; return; }
  out="$(python3 hack/render.py --cluster "${AW}/bad/cluster.yaml" 2>&1)" && { bad "${label}: rendered"; return; }
  grep -qF -- "${want}" <<<"${out}" && ok "${label} is refused" || bad "${label}: render's refusal: ${out}"
}
aw_refused "webhook enabled with no host" "argocd.webhook.enabled needs argocd.webhook.host" \
  --set argocd.webhook.enabled=true --set argocd.webhook.secretRef.key=argocd-gh-webhook
aw_refused "webhook enabled with no secret key" "argocd.webhook.enabled needs argocd.webhook.secretRef.key" \
  --set argocd.webhook.enabled=true --set argocd.webhook.host=argocd-webhook.example.com
aw_refused "webhook host with a scheme" "argocd.webhook.host is 'https://argocd-webhook.example.com'" \
  --set argocd.webhook.enabled=true --set argocd.webhook.host=https://argocd-webhook.example.com --set argocd.webhook.secretRef.key=k
aw_refused "webhook host in upper case" "argocd.webhook.host is 'Argocd-Webhook.example.com'" \
  --set argocd.webhook.enabled=true --set argocd.webhook.host=Argocd-Webhook.example.com --set argocd.webhook.secretRef.key=k
aw_refused "webhook enabled as text" "argocd.webhook.enabled must be true or false" --set argocd.webhook.enabled=yes
aw_refused "webhook without gateway routes" "argocd.webhook.enabled needs components.gatewayRoutes" "${AWON[@]}" --set components.gatewayRoutes=false

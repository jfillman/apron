# tests/cases/34-observe-k8s.sh (see tests/run.sh)
# group: render
# secs: 4
# needs: ledger
echo "== 1c-2. the Kubernetes audit collector (clearance O-3)"
new "${TMP}/obs-prod" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}"
render_ok "${TMP}/obs-prod" "collector on"
OA="${TMP}/obs-prod/57-clearance-observe/application.yaml"
has "${OA}" 'tag: "v[0-9.]+@sha256:[0-9a-f]{64}"' "collector on: the image is pinned by digest"
has "${OA}" 'clusterIP: "10.96.200.50"' "collector on: the pinned ClusterIP"
has "${OA}" 'kubeletNodes: \["node-a"\]' "collector on: the kubelet nodes"
has "${OA}" 'namespace: argocd-apps$' "collector on: the Argo CD namespace"
has "${OA}" 'argocd-apps/argocd-application-controller' "collector on: that instance's controller"
expect "${TMP}/led-prod" "collector off" '!57-clearance-observe/application.yaml'
new "${TMP}/obs-bad" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev --set clearance.observe.enabled=true --set 'clearance.observe.protectedNamespaces=[app-a-prod]'
# Capture first: under pipefail, the render's own exit 1 would fail a `render | grep` even when grep matches.
OBS_ERR="$(python3 hack/render.py --cluster "${TMP}/obs-bad/cluster.yaml" 2>&1 || true)"
grep -q 'clearance.observe.serviceIP is required' <<<"${OBS_ERR}" && ok "collector on without a serviceIP refuses" || bad "collector on without a serviceIP should be refused by name: ${OBS_ERR}"
# clearance OS-10 (clearance#350): Apron sets Hangar's own rule-set values. Up to observeK8sChart 0.68.x the chart's defaults hold the
# two Hangar-only noise rules, so only values equal to those defaults render; from 0.69.0 Apron supplies the rules (as text, at the
# place the old defaults had them) and names the controller as argocd.applicationControllerServiceAccount.
has "${OA}" '^          name: observe-hangar$' "OS-10: the rule-set name is set"
has "${OA}" '^          crossplaneCompositeKinds: \[RolloutWatch, SLO, PostgreSQL\]$' "the Crossplane composite kinds: RolloutWatch, SLO, PostgreSQL"
has "${OA}" '^          crossplaneComposedKinds: \[ServiceAccount, PrometheusServiceLevel, ConfigMap, Cluster, NetworkPolicy\]$' "the kinds those composites compose"
has "${OA}" '^          extraGovernedNamespaces: \[kube-system\]$' "OS-10: the governed extra namespace is set"
new "${TMP}/obs-pre" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set versions.clearance.observeK8sChart=0.68.2
render_ok "${TMP}/obs-pre" "collector on, observe-k8s chart 0.68.2"
OPRE="${TMP}/obs-pre/57-clearance-observe/application.yaml"
if grep -qE 'applicationControllerServiceAccount|# after:' "${OPRE}"; then bad "OS-10, chart before 0.69.0: the new-chart values rendered"; else ok "OS-10, chart before 0.69.0: no new-chart values"; fi
has "${OPRE}" '^          argoControllerSubject: "system:serviceaccount:argocd-apps:argocd-application-controller"$' "OS-10, chart before 0.69.0: argoControllerSubject stays"
new "${TMP}/obs-os10" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set versions.clearance.observeK8sChart=0.69.0
render_ok "${TMP}/obs-os10" "collector on, observe-k8s chart 0.69.0"
OS10="${TMP}/obs-os10/57-clearance-observe/application.yaml"
has "${OS10}" '^          applicationControllerServiceAccount: "argocd-apps/argocd-application-controller"$' "OS-10, chart 0.69.0: the controller as namespace/name"
if grep -qE '^ *argoControllerSubject:' "${OS10}"; then bad "OS-10, chart 0.69.0: the deprecated argoControllerSubject rendered"; else ok "OS-10, chart 0.69.0: no argoControllerSubject"; fi
has "${OS10}" '^              # after: applicationset-status$' "OS-10, chart 0.69.0: the prometheus rule sits after applicationset-status"
has "${OS10}" '^              # after: crossplane-owned-crds$' "OS-10, chart 0.69.0: the calico rule sits after crossplane-owned-crds"
if [ "${HAVE_YAML}" = true ]; then
  if out="$(python3 - "${OS10}" <<'PY' 2>&1
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))["spec"]["source"]["helm"]["valuesObject"]
noise = v["rules"]["extraNoise"]
assert [type(e).__name__ for e in noise] == ["str", "str", "dict"], noise
calico = yaml.safe_load(noise[1].split("\n", 1)[1])[0]
gov = list(dict.fromkeys(v["protectedNamespaces"] + [v["argocd"]["namespace"]] + v["rules"]["extraGovernedNamespaces"]))
assert calico["shape"]["namespaces"] == gov, (calico["shape"]["namespaces"], gov)
assert yaml.safe_load(noise[0].split("\n", 1)[1])[0]["name"] == "prometheus-operator-kubelet-service"
print(gov)
PY
)"; then ok "OS-10, chart 0.69.0: the calico rule names the chart's governed namespaces (${out})"; else bad "OS-10, chart 0.69.0: ${out}"; fi
fi

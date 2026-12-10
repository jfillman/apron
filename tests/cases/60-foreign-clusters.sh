# tests/cases/60-foreign-clusters.sh (see tests/run.sh)
# group: render
# secs: 8
# needs: eks
echo "== AW-7: the core's trusted clusters come from the fleet's clusters.yaml"
FC="${TMP}/foreign-clusters"; mkdir -p "${FC}/dev"
cp "${K}/dev/cluster.yaml" "${FC}/dev/cluster.yaml"
APP="${FC}/dev/55-clearance/clearance/application.yaml"
fleet() { # fleet FILE [extra record lines for eks-prod's clearance: block]
  cat >"$1" <<YML
scm: {owner: acme}
clusters:
  - name: eks-dev
    zone: lower
    roles: [control-plane, workloads]
    serviceAccountIssuer: ${ISS}/AAA1
  - name: eks-man
    zone: upper
    roles: [platform-services]
    tenantsRepo: gitops-eks-man-tenants
    serviceAccountIssuer: ${ISS}/CCC3
  - name: eks-prod
    zone: upper
    roles: [workloads]
    tenantsRepo: gitops-eks-prod-tenants
    serviceAccountIssuer: ${ISS}/BBB2
${2:-}
YML
}
# jfc FILE: the foreignClusters list of the rendered Application, as `cluster issuer jwks sa,sa` lines
jfc() { python3 - "$1" <<'PY'
import sys, json, re
t = open(sys.argv[1]).read()
m = re.search(r"^\s+foreignClusters: (\[.*\])$", t, re.M)
if not m: print("none"); raise SystemExit
for e in json.loads(m.group(1)):
    print(e["cluster"], e["issuer"], e["jwksURL"], ",".join(e["serviceAccounts"]))
PY
}
rend() { python3 hack/render.py --cluster "${FC}/dev/cluster.yaml" 2>&1; }
# 1. no record carries the gate flag: nothing is added, the single form renders as before (the lab path)
fleet "${FC}/dev/clusters.yaml"
rend >"${FC}/out" || bad "render with a fleet and no gate record failed: $(head -3 "${FC}/out")"
if [ "$(jfc "${APP}")" = none ] && grep -q '^        foreignCluster:' "${APP}"; then ok "a fleet with no gate role adds no entry: the single foreignCluster renders"
else bad "no gate record: $(jfc "${APP}")"; fi
# 2. eks-prod runs the gate: eks-man and eks-prod are both in the list, each under its own issuer, the single form is gone
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true}"
rend >"${FC}/out" || bad "render with a gate record failed: $(head -3 "${FC}/out")"
got="$(jfc "${APP}")"
want_man="eks-man ${ISS}/CCC3 ${ISS}/CCC3/keys app-backstage-prod/backstage-ingestor"
want_prod="eks-prod ${ISS}/BBB2 ${ISS}/BBB2/keys argocd-apps/argocd-apps-repo-server,clearance-system/clearance-argocd-agent"
[ "$(sed -n 1p <<<"${got}")" = "${want_man}" ] && ok "foreignClusters: eks-man keeps Tower's service accounts under its issuer, key set <issuer>/keys" || bad "eks-man entry: ${got}"
[ "$(sed -n 2p <<<"${got}")" = "${want_prod}" ] && ok "foreignClusters: eks-prod has the repo-server and the agent only (no wait Job glob) under its own issuer" || bad "eks-prod entry: ${got}"
grep -q '^        foreignCluster:' "${APP}" && bad "the single foreignCluster renders beside the list (the core refuses a repeated issuer)" || ok "the single foreignCluster is not rendered beside the list"
has "${APP}" 'backstage:' "Tower's catalog settings still render with the list"
# 3. a cluster added to the fleet adds its entry with no change to Apron
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true}
  - name: eks-stg
    zone: upper
    roles: [workloads]
    tenantsRepo: gitops-eks-stg-tenants
    serviceAccountIssuer: ${ISS}/DDD4
    clearance: {gate: true, serviceAccounts: [argocd-apps/argocd-apps-repo-server]}"
rend >"${FC}/out" || bad "render with a fourth cluster failed: $(head -3 "${FC}/out")"
got="$(jfc "${APP}")"
[ "$(wc -l <<<"${got}" | tr -d ' ')" = 3 ] && grep -q "^eks-stg ${ISS}/DDD4 ${ISS}/DDD4/keys argocd-apps/argocd-apps-repo-server\$" <<<"${got}" \
  && ok "a cluster added to the fleet adds its entry (its own account list when the record gives one), no apron change" || bad "added cluster: ${got}"
# 3a. a gate record for Tower's own cluster merges into Tower's entry: one entry, both accounts, no repeated issuer
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true}"
sed -i.bak '/name: eks-man/,/serviceAccountIssuer/ s#serviceAccountIssuer: \(.*\)#serviceAccountIssuer: \1\n    clearance: {gate: true}#' "${FC}/dev/clusters.yaml"; rm -f "${FC}/dev/clusters.yaml.bak"
rend >"${FC}/out" && [ "$(jfc "${APP}" | grep -c '^eks-man ')" = 1 ] && jfc "${APP}" | grep '^eks-man ' | grep -q 'backstage-ingestor,argocd-apps/argocd-apps-repo-server' \
  && ok "a gate record for Tower's cluster merges into Tower's entry (one issuer once, both account sets)" || bad "tower merge: $(jfc "${APP}")"
# 3b. the wait Job's account is `default` in the namespaces the record lists, never a glob
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true, waitNamespaces: [app-gate-api-prod]}"
rend >"${FC}/out" && jfc "${APP}" | grep -q "clearance-argocd-agent,app-gate-api-prod/default\$" && ok "waitNamespaces adds <ns>/default for each listed namespace" || bad "waitNamespaces: $(head -3 "${FC}/out")"
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true, waitNamespaces: ['app-*']}"
rend >/dev/null 2>&1 && bad "a glob in waitNamespaces: accepted" || ok "a glob in waitNamespaces is refused"
# 4. negatives: a gate record with no issuer, a non-EKS issuer of no known type, two records with one issuer, a bad list; an old chart
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true}
  - name: eks-x
    zone: upper
    roles: [workloads]
    tenantsRepo: gitops-eks-x-tenants
    clearance: {gate: true}"
out="$(rend)" && bad "a gate record with no serviceAccountIssuer: accepted" || { grep -q "eks-x: clearance.gate needs serviceAccountIssuer" <<<"${out}" && ok "a gate record with no issuer is refused, naming the record" || bad "no-issuer refusal: ${out}"; }
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true}
  - name: eks-y
    zone: upper
    roles: [workloads]
    tenantsRepo: gitops-eks-y-tenants
    serviceAccountIssuer: https://idp.example.com/oidc/eks-y
    clearance: {gate: true}"
out="$(rend)" && bad "a non-EKS issuer of no known type: accepted" || { grep -q "issuerType" <<<"${out}" && ok "an issuer of no known type with no URL is refused (AW-3 helper)" || bad "non-EKS refusal: ${out}"; }
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true}
  - name: eks-y
    zone: upper
    roles: [workloads]
    tenantsRepo: gitops-eks-y-tenants
    serviceAccountIssuer: https://idp.example.com/oidc/eks-y
    clearance: {gate: true, issuerType: oidc}"
rend >"${FC}/out" && jfc "${APP}" | grep -q "^eks-y https://idp.example.com/oidc/eks-y https://idp.example.com/oidc/eks-y/keys " \
  && ok "issuerType oidc on the record gives <issuer>/keys" || bad "issuerType oidc: $(head -3 "${FC}/out")"
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true}
  - name: eks-z
    zone: upper
    roles: [workloads]
    tenantsRepo: gitops-eks-z-tenants
    serviceAccountIssuer: ${ISS}/BBB2
    clearance: {gate: true}"
out="$(rend)" && bad "two records with one issuer: accepted" || { grep -q "share issuer" <<<"${out}" && ok "two gate records with one issuer are refused" || bad "shared issuer refusal: ${out}"; }
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true, serviceAccounts: [no-slash]}"
out="$(rend)" && bad "a bad serviceAccounts entry: accepted" || { grep -q "<namespace>/<name> globs" <<<"${out}" && ok "a serviceAccounts entry that is not <namespace>/<name> is refused" || bad "bad SA refusal: ${out}"; }
# the chart must carry foreignClusters (0.58.0+): an older pin with a gate record in the fleet is refused, not rendered into a core that ignores it
fleet "${FC}/dev/clusters.yaml" "    clearance: {gate: true}"
mkdir -p "${FC}/old"; cp "${FC}/dev/clusters.yaml" "${FC}/old/clusters.yaml"; cp "${K}/dev/cluster.yaml" "${FC}/old/cluster.yaml"
printf 'versions:\n  clearance:\n    chart: 0.57.3\n' >>"${FC}/old/cluster.yaml"
out="$(python3 hack/render.py --cluster "${FC}/old/cluster.yaml" 2>&1)" && bad "an older clearance chart with a gate record: accepted" || { grep -q "0.58.0 or later" <<<"${out}" && ok "a chart before 0.58.0 with a gate record in the fleet is refused" || bad "old chart refusal: ${out}"; }
# apron fleet add writes the gate flag for a cluster that runs the gate, and keeps what a person set
python3 - "${FC}" <<'PY'
import json, subprocess, sys, os
fc = sys.argv[1]
f = os.path.join(fc, "add.yaml")
v = {"name": "eks-prod", "zone": "upper", "roles": ["workloads"], "scm": {"owner": "acme"}, "serviceAccountIssuer": "https://oidc.eks.us-east-1.amazonaws.com/id/BBB2",
     "clearance": {"gate": {"enabled": True}}}
run = lambda: subprocess.run([sys.executable, "hack/apron_fleet.py", "add", "--fleet", f, "--values-json", json.dumps(v)], capture_output=True, text=True)
assert run().returncode == 0
import re
t = open(f).read()
assert re.search(r"clearance:\n\s+gate: true", t), t
# a person narrows the list; a second add keeps it
sys.path.insert(0, "hack")
import apron_fleet  # the fleet writer's own loader and dumper: ruamel.yaml when installed, else PyYAML
d = apron_fleet.load(f); d["clusters"][0]["clearance"]["serviceAccounts"] = ["argocd-apps/argocd-apps-repo-server"]
apron_fleet.dump(d, f)
assert run().returncode == 0
assert "serviceAccounts: [argocd-apps/argocd-apps-repo-server]" in open(f).read() or "- argocd-apps/argocd-apps-repo-server" in open(f).read()
v["clearance"] = {}
f2 = os.path.join(fc, "add2.yaml"); f = f2
assert run().returncode == 0 and "clearance" not in open(f2).read()
PY
[ $? -eq 0 ] && ok "apron fleet add: the gate flag is written for a gate cluster, kept on a re-add, absent for a cluster without a gate" || bad "apron fleet add and the gate flag"

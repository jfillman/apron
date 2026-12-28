# tests/cases/88-grafana-admin.sh (see tests/run.sh)
# group: render
# secs: 6
# needs: lab eks
echo "== Grafana: the admin password is generated in the cluster, never rendered"
KPS=40-observability/kube-prometheus-stack
if [ "${HAVE_YAML}" = true ]; then
  out="$(python3 - "${LAB}/dev/${KPS}" <<'PY'
import sys, yaml
d = sys.argv[1]
g = yaml.safe_load(open(f"{d}/application.yaml"))["spec"]["source"]["helm"]["valuesObject"]["grafana"]
if "adminPassword" in g:
    print("grafana.adminPassword is set")
docs = {x["kind"]: x for x in yaml.safe_load_all(open(f"{d}/grafana-admin-secret.yaml")) if x}
if sorted(docs) != ["ExternalSecret", "Password"]:
    print(f"kinds are {sorted(docs)}")
es, pw = docs["ExternalSecret"], docs["Password"]
t = es["spec"]["target"]
if g.get("admin") != {"existingSecret": t["name"]}:
    print(f"grafana.admin is {g.get('admin')}, the ExternalSecret makes {t['name']}")
if set(t["template"]["data"]) != {"admin-user", "admin-password"}:
    print(f"keys are {set(t['template']['data'])}, the chart reads admin-user and admin-password")
if t["template"]["data"]["admin-password"] != "{{ .password }}":
    print("admin-password is not the generated value")
if es["spec"].get("refreshPolicy") != "CreatedOnce":
    print("the password could change on a later sync")
if t.get("immutable"):
    print("immutable: a new pod can still get the old password after the Secret is deleted and made again")
if es["spec"]["dataFrom"][0]["sourceRef"]["generatorRef"]["name"] != pw["metadata"]["name"]:
    print("the generatorRef names another Password")
sp = yaml.safe_load(open(f"{d}/secret-application.yaml"))["spec"]["syncPolicy"]
if "SkipDryRunOnMissingResource=true" not in sp["syncOptions"] or sp.get("retry") != {"limit": 15, "backoff": {"duration": "30s", "factor": 2, "maxDuration": "5m"}}:
    print("grafana-admin does not wait for External Secrets' CRDs (OPS-4)")
PY
)"; rc=$?
  [ "${rc}" -eq 0 ] && [ -z "${out}" ] && ok "grafana admin: one generated Secret, made once, and the chart reads it" || bad "grafana admin: exit ${rc}: ${out}"
else
  ok "grafana admin: skipped (no PyYAML)"
fi
if grep -rnE 'adminPassword|prom-operator' "${LAB}/dev/40-observability"; then bad "grafana admin: a password is left in the render"; else ok "grafana admin: no password in the render"; fi
for d in "${LAB}/prod" "${K}/prod"; do
  if [ -e "${d}/${KPS}/secret-application.yaml" ] || [ -e "${d}/${KPS}/grafana-admin-secret.yaml" ]; then bad "grafana admin (${d##*/}): rendered without observability.full"; else ok "grafana admin (${d##*/}): not rendered without observability.full"; fi
done
new "${TMP}/gf-noes" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod --set components.externalSecrets=false
err="$(python3 hack/check.py --cluster "${TMP}/gf-noes/cluster.yaml" 2>&1)" && bad "grafana admin: observability.full accepted without External Secrets" \
  || { grep -q "observability.full needs components.externalSecrets" <<<"${err}" && ok "grafana admin: observability.full refused without External Secrets" || bad "grafana admin: refused for another reason (${err})"; }

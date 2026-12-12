# tests/cases/72-crd-consumers-retry.sh (see tests/run.sh)
# group: render
# secs: 6
# needs: lab eks
echo "== OPS-4: Applications that need a CRD another Application installs retry, and skip the dry run for a missing kind"
if [ "${HAVE_YAML}" = true ]; then
  out="$(python3 - "${LAB}/dev" "${LAB}/prod" "${K}/dev" "${K}/prod" "${K}/man" <<'PY'
import os, sys, yaml
want_retry = {"limit": 15, "backoff": {"duration": "30s", "factor": 2, "maxDuration": "5m"}}
apps = ["10-crds-operators/sloth", "10-crds-operators/opentelemetry-operator", "10-crds-operators/mongodb-kubernetes", "20-service-catalog/analysis-catalog"]
seen = 0
for d in sys.argv[1:]:
    for a in apps:
        p = os.path.join(d, a, "application.yaml")
        if not os.path.isfile(p):
            continue
        doc = yaml.safe_load(open(p))
        sp = ((doc or {}).get("spec") or {}).get("syncPolicy") or {}
        seen += 1
        if "SkipDryRunOnMissingResource=true" not in sp.get("syncOptions", []):
            print(f"{p}: syncPolicy.syncOptions lacks SkipDryRunOnMissingResource=true")
        if sp.get("retry") != want_retry:
            print(f"{p}: syncPolicy.retry is {sp.get('retry')}, want {want_retry}")
if seen < 8:
    print(f"only {seen} Applications found; the check is vacuous")
PY
)"; rc=$?
  [ "${rc}" -eq 0 ] && [ -z "${out}" ] && ok "crd consumers: sloth, opentelemetry-operator, mongodb-kubernetes and analysis-catalog skip the dry run for a missing kind and retry 15 times, 30s doubling to 5m" || bad "crd consumers: validator exit ${rc}: ${out}"
else
  ok "crd consumers: skipped (no PyYAML)"
fi

# I-8 backstop: crossplane-packages (Provider/Function packages whose runtimes start slowly) gets the cluster-ca budget.
for d in "${LAB}/dev" "${LAB}/prod"; do
  XP="${d}/10-crds-operators/crossplane/packages-application.yaml"
  [ -f "${XP}" ] || continue
  has "${XP}" '^    retry:$' "crossplane-packages (${d##*/}): has a sync retry"
  has "${XP}" 'backoff: \{duration: 30s, factor: 2, maxDuration: 10m\}' "crossplane-packages (${d##*/}): backoff 30s doubling to 10m"
  has "${XP}" '^      limit: 10$' "crossplane-packages (${d##*/}): retry limit 10"
done

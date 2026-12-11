# tests/cases/72-crd-consumers-retry.sh (see tests/run.sh)
# group: render
# secs: 6
# needs: lab eks
echo "== OPS-4: Applications that need a CRD another Application installs retry, and skip the dry run for a missing kind"
for d in "${LAB}/dev" "${LAB}/prod" "${K}/dev" "${K}/prod" "${K}/man"; do
  for f in 10-crds-operators/sloth 10-crds-operators/opentelemetry-operator 10-crds-operators/mongodb-kubernetes 20-service-catalog/analysis-catalog; do
    A="${d}/${f}/application.yaml"
    [ -f "${A}" ] || continue
    has "${A}" '^      - SkipDryRunOnMissingResource=true$' "crd consumer ${f##*/} (${d##*/}): skips the dry run for a kind not served yet"
    has "${A}" '^      limit: 15$' "crd consumer ${f##*/} (${d##*/}): retries 15 times"
    has "${A}" '^        duration: 30s$' "crd consumer ${f##*/} (${d##*/}): backs off from 30s"
    has "${A}" '^        maxDuration: 5m$' "crd consumer ${f##*/} (${d##*/}): backs off to 5m at most"
  done
done

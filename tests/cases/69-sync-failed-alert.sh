# tests/cases/69-sync-failed-alert.sh (see tests/run.sh)
# group: render
# secs: 6
# needs: lab eks
echo "== OPS-2: a failed sync older than an hour (an expired release approval) raises ArgoCDSyncFailed"
for d in "${LAB}/dev" "${K}/dev" "${K}/man"; do
  R="${d}/40-observability/argocd-sync-alerts/rule-sync-failed.yaml"
  has "${R}" 'alert: ArgoCDSyncFailed' "sync-failed alert (${d##*/}): rendered"
  has "${R}" 'phase=~"Failed\|Error"' "sync-failed alert (${d##*/}): selects failed and errored operations"
  has "${R}" '> 3600' "sync-failed alert (${d##*/}): older than an hour"
  has "${R}" 'release: kube-prometheus-stack' "sync-failed alert (${d##*/}): carries the stack's ruleSelector label"
  has "${R}" 'name, exported_namespace, phase, revision, target_revision' "sync-failed alert (${d##*/}): labels carry the Application and its revision"
  has "${d}/40-observability/kube-prometheus-stack/application.yaml" 'argocd_application' "sync-failed alert (${d##*/}): the stack exports the Application operation state"
done
if [ "${HAVE_YAML}" = true ]; then
  if command -v promtool >/dev/null 2>&1; then
    PT="${TMP}/sync-failed-promtool"; rm -rf "${PT}"; mkdir -p "${PT}"
    python3 - "${LAB}/dev/40-observability/argocd-sync-alerts/rule-sync-failed.yaml" "${PT}/rules.yaml" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
yaml.safe_dump({"groups": doc["spec"]["groups"]}, open(sys.argv[2], "w"))
PY
    cp tests/fixtures/argocd-sync-failed-rule-test.yaml "${PT}/test.yaml"
    out="$(cd "${PT}" && promtool check rules rules.yaml 2>&1 && promtool test rules test.yaml 2>&1)" \
      && ok "sync-failed alert: promtool rule unit test (fires after an hour, not before; not for Succeeded, Running or a recent failure)" \
      || bad "sync-failed alert: promtool: ${out}"
  elif [ -n "${APRON_REQUIRE_PROMTOOL:-}" ]; then
    bad "sync-failed alert: promtool is not installed (APRON_REQUIRE_PROMTOOL is set)"
  else
    ok "sync-failed alert: promtool unit test skipped (no promtool)"
  fi
else
  ok "sync-failed alert: skipped (no PyYAML)"
fi

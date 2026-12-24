# tests/cases/61-sync-policy.sh (see tests/run.sh)
# group: render
# secs: 6
# needs: lab eks
echo "== AW-11: no Application renders manual unless tests/fixtures/sync-inventory.yaml says so, with its reason"
INV="${APRON}/tests/fixtures/sync-inventory.yaml"
if [ "${HAVE_YAML}" = true ]; then
  DIRS=("${LAB}/dev" "${LAB}/prod" "${K}/dev" "${K}/prod" "${K}/man")
  out="$(python3 tests/sync_policy_check.py "${INV}" "${DIRS[@]}" 2>"${TMP}/sync-policy-count")"
  [ -z "${out}" ] && ok "sync policy: every Application is in the inventory, none the inventory marks automated renders manual, every manual one carries its reason ($(cat "${TMP}/sync-policy-count"))" \
    || bad "sync policy: ${out}"
  # Negative: an app the inventory marks automated, rendered manual, is refused (and the check is not vacuous).
  NEG="${TMP}/sync-policy-neg"; rm -rf "${NEG}"; cp -R "${K}/man" "${NEG}"
  python3 - "${NEG}/10-crds-operators/traefik/application.yaml" <<'PY' 2>/dev/null
import re, sys
p = sys.argv[1]
t = open(p).read()
open(p, "w").write(re.sub(r"\n    automated:\n(?:      .*\n)+", "\n", t, count=1))
PY
  if [ -f "${NEG}/10-crds-operators/traefik/application.yaml" ] && ! grep -q '^    automated:' "${NEG}/10-crds-operators/traefik/application.yaml"; then
    out="$(python3 tests/sync_policy_check.py "${INV}" "${NEG}" 2>&1)" && bad "sync policy: an automated app rendered manual was accepted" \
      || { grep -q "marked automated in the inventory but renders manual" <<<"${out}" && ok "sync policy: an inventory-automated app rendered manual is refused" || bad "sync policy negative: ${out}"; }
  else bad "sync policy negative: could not strip automated from the traefik Application"; fi
  # Negative: a manual app with no reason is refused.
  python3 - "${NEG}/10-crds-operators/cert-manager/application.yaml" <<'PY'
import re, sys
p = sys.argv[1]
t = open(p).read()
open(p, "w").write(re.sub(r"\n  annotations:\n    hangar.io/sync-manual-reason:[^\n]*", "", t, count=1))
PY
  out="$(python3 tests/sync_policy_check.py "${INV}" "${NEG}" 2>&1)"
  grep -q "cert-manager renders manual with no hangar.io/sync-manual-reason" <<<"${out}" && ok "sync policy: a manual app without its reason is refused" || bad "sync policy negative (reason): ${out}"
else
  ok "sync policy: skipped (no PyYAML)"
fi
# The alert: a manual app OutOfSync for an hour, routed as the other Hangar rules are (release label, warning severity).
for d in "${LAB}/dev" "${K}/dev" "${K}/man"; do
  R="${d}/40-observability/argocd-sync-alerts/rule.yaml"
  has "${R}" 'argocd_app_info\{autosync_enabled="false", sync_status="OutOfSync"\}' "sync alert (${d##*/}): selects manual apps that are OutOfSync"
  has "${R}" 'alert: ArgoCDAutomatedAppOutOfSync' "sync alert (${d##*/}): also covers automated apps that stay OutOfSync"
  has "${R}" '^          for: 1h$' "sync alert (${d##*/}): for more than an hour"
  has "${R}" 'release: kube-prometheus-stack' "sync alert (${d##*/}): carries the stack's ruleSelector label"
  has "${d}/40-observability/argocd-sync-alerts/servicemonitor.yaml" 'app.kubernetes.io/name: argocd-metrics' "sync alert (${d##*/}): scrapes Argo CD's metrics Service"
  SA="${d}/40-observability/argocd-sync-alerts/servicemonitor-apps.yaml"
  has "${SA}" 'matchNames: \[argocd-apps\]' "sync alert (${d##*/}): also scrapes the argocd-apps instance's namespace"
  has "${SA}" 'app.kubernetes.io/name: argocd-metrics' "sync alert (${d##*/}): argocd-apps ServiceMonitor selects the controller metrics Service"
  has "${SA}" 'port: http-metrics' "sync alert (${d##*/}): argocd-apps ServiceMonitor uses the chart's port name"
  python3 -I -c 'import re,sys; sys.exit(0 if re.search(r"\n        controller:\n(?:          #[^\n]*\n)*          metrics:\n            enabled: true\n", open(sys.argv[1]).read()) else 1)' "${d}/01-argocd-platform/argocd-apps-install/application.yaml" \
    && ok "sync alert (${d##*/}): argocd-apps controller metrics Service is enabled (controller.metrics.enabled: true)" \
    || bad "sync alert (${d##*/}): argocd-apps controller.metrics.enabled is not true"
  has "${R}" 'alert: ArgoCDAppsMetricsMissing' "sync alert (${d##*/}): argocd-apps has its own missing-metrics alert"
  has "${R}" 'max by \(namespace, name, project, repo, dest_namespace\)' "sync alert (${d##*/}): instances stay separate series"
done
# RO-2: the Argo Rollouts controller is scraped on every profile that runs it with observability on.
for d in "${LAB}/dev" "${LAB}/prod" "${K}/dev" "${K}/prod" "${K}/man"; do
  RM="${d}/40-observability/argo-rollouts-metrics/servicemonitor.yaml"
  has "${RM}" 'app.kubernetes.io/name: argo-rollouts-metrics' "rollouts metrics (${d#${TMP}/}): selects the controller's metrics Service"
  has "${RM}" 'matchNames: \[argo-rollouts\]' "rollouts metrics (${d#${TMP}/}): in the argo-rollouts namespace"
  has "${RM}" 'port: metrics$' "rollouts metrics (${d#${TMP}/}): uses the Service's port name"
  has "${RM}" 'honorLabels: true' "rollouts metrics (${d#${TMP}/}): the Rollout's namespace label is kept"
done

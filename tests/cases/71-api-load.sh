# tests/cases/71-api-load.sh (see tests/run.sh)
# group: render
# secs: 15
# needs: lab
echo "== 1-al. API-server load knobs (argocd.reconciliationTimeout/Jitter/statusProcessors/operationProcessors; kyverno.backgroundScanInterval/backgroundScanSkipResourceFilters/reportsResyncPeriod/admissionReports; all off by default)"
# Unset: none of the keys renders (the render is what it was before). Set: each lands in both Argo CD instances' ConfigMaps / the Kyverno
# chart values, and an explicit value wins over argocd.light's. A value that is malformed is refused.
AI="01-argocd-platform/install.yaml"
AA="01-argocd-platform/argocd-apps-install/application.yaml"
KV="30-policy/kyverno/application.yaml"
for d in "${LAB}/dev" "${LAB}/prod"; do
  grep -qE 'backgroundScan|admissionReports|resyncPeriod|skipResourceFilters' "${d}/${KV}" \
    && bad "api-load default (${d##*/}): a Kyverno report knob rendered" || ok "api-load default (${d##*/}): no Kyverno report knob"
done
# dev (light: false): no re-check or processor keys at all; prod (light: true): exactly the light values, once each.
for f in "${AI}" "${AA}"; do
  grep -qE '^ *(timeout\.reconciliation(\.jitter)?|controller\.(status|operation)\.processors): ' "${LAB}/dev/${f}" \
    && bad "api-load default (dev ${f##*/}): a re-check or processor key rendered" || ok "api-load default (dev ${f##*/}): none (Argo CD's stock)"
  [ "$(grep -cE '^ *timeout\.reconciliation: 600s$' "${LAB}/prod/${f}")" = 1 ] && [ "$(grep -cE '^ *timeout\.reconciliation\.jitter: 120s$' "${LAB}/prod/${f}")" = 1 ] \
    && [ "$(grep -cE '^ *controller\.status\.processors: "10"$' "${LAB}/prod/${f}")" = 1 ] && [ "$(grep -cE '^ *controller\.operation\.processors: "5"$' "${LAB}/prod/${f}")" = 1 ] \
    && ok "api-load default (prod ${f##*/}): argocd.light's four values, once each" || bad "api-load default (prod ${f##*/}): argocd.light's values changed"
done

# A `*` in a git generator's file path stops at `/` on both instances: without the option tenants/*/identity.yaml also reads
# an environment's tenants/<app>/<env>/identity.yaml.
for f in "${AI}" "${AA}"; do
  for d in dev prod; do
    [ "$(grep -cE '^ *applicationsetcontroller\.enable\.new\.git\.file\.globbing: "true"$' "${LAB}/${d}/${f}")" = 1 ] \
      && ok "git file globbing (${d} ${f##*/}): on, once" || bad "git file globbing (${d} ${f##*/}): the option is missing or repeated"
  done
done

AL="${TMP}/api-load"
ON=(--set argocd.reconciliationTimeout=15m --set argocd.reconciliationJitter=3m --set argocd.statusProcessors=8 --set argocd.operationProcessors=4
    --set kyverno.backgroundScanInterval=6h --set kyverno.backgroundScanSkipResourceFilters=false --set kyverno.reportsResyncPeriod=1h
    --set kyverno.admissionReports=false)
new "${AL}/on" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "${ON[@]}"
render_ok "${AL}/on" "dev api-load knobs on"
has "${AL}/on/${AI}" '^  timeout\.reconciliation: "15m"$' "api-load: platform argocd-cm timeout.reconciliation"
has "${AL}/on/${AI}" '^  timeout\.reconciliation\.jitter: "3m"$' "api-load: platform argocd-cm jitter"
has "${AL}/on/${AI}" '^  controller\.status\.processors: "8"$' "api-load: platform status processors"
has "${AL}/on/${AI}" '^  controller\.operation\.processors: "4"$' "api-load: platform operation processors"
has "${AL}/on/${AA}" '^            timeout\.reconciliation: 15m$' "api-load: argocd-apps cm timeout.reconciliation"
has "${AL}/on/${AA}" '^            timeout\.reconciliation\.jitter: 3m$' "api-load: argocd-apps cm jitter"
has "${AL}/on/${AA}" '^            controller\.status\.processors: "8"$' "api-load: argocd-apps status processors"
has "${AL}/on/${AA}" '^            controller\.operation\.processors: "4"$' "api-load: argocd-apps operation processors"
if [ "${HAVE_YAML}" = true ]; then
  out="$(python3 - "${AL}/on/${KV}" "${LAB}/dev/${KV}" "${AL}/on/${AA}" <<'PY' 2>&1
import sys, yaml
on, off = (yaml.safe_load(open(p))["spec"]["source"]["helm"]["valuesObject"] for p in sys.argv[1:3])
want = {k: dict(v) if isinstance(v, dict) else v for k, v in off.items()}
want["features"]["admissionReports"] = {"enabled": False}
want["features"]["backgroundScan"] = {"backgroundScanInterval": "6h", "skipResourceFilters": False}
want["reportsController"] = dict(want.get("reportsController", {}), resyncPeriod="1h")
if on != want:
    print(f"valuesObject {on} (want {want})")
    sys.exit(1)
cm = yaml.safe_load(open(sys.argv[3]))["spec"]["source"]["helm"]["valuesObject"]["configs"]
assert cm["cm"]["timeout.reconciliation"] == "15m" and cm["params"]["controller.status.processors"] == "8", cm
PY
  )" && ok "api-load: Kyverno gets exactly the four chart values, argocd-apps parses" || bad "api-load: ${out}"
fi
# Each Kyverno key alone, and the prod profile's light values being overridden (not duplicated).
new "${AL}/one" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set kyverno.backgroundScanInterval=12h
render_ok "${AL}/one" "dev kyverno.backgroundScanInterval only"
has "${AL}/one/${KV}" '^          backgroundScan:$' "api-load: backgroundScan block"
has "${AL}/one/${KV}" '^            backgroundScanInterval: 12h$' "api-load: scan interval"
grep -qE 'skipResourceFilters|admissionReports|resyncPeriod' "${AL}/one/${KV}" && bad "api-load: a key not asked for rendered" || ok "api-load: only the asked-for key rendered"
new "${AL}/light" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme \
  --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev \
  --set argocd.reconciliationTimeout=30m --set argocd.statusProcessors=5
render_ok "${AL}/light" "prod argocd.light with an explicit timeout and processors"
for f in "${AI}" "${AA}"; do
  has "${AL}/light/${f}" '^ *timeout\.reconciliation: "?30m"?$' "api-load: ${f##*/}: the explicit timeout"
  [ "$(grep -cE '^ *timeout\.reconciliation: ' "${AL}/light/${f}")" = 1 ] && [ "$(grep -cE '^ *controller\.status\.processors: ' "${AL}/light/${f}")" = 1 ] \
    && ok "api-load: ${f##*/}: one timeout and one status-processors key (no duplicate beside argocd.light's)" || bad "api-load: ${f##*/}: duplicate keys"
  has "${AL}/light/${f}" '^ *timeout\.reconciliation\.jitter: 120s$' "api-load: ${f##*/}: argocd.light's jitter kept"
  has "${AL}/light/${f}" '^ *controller\.operation\.processors: "5"$' "api-load: ${f##*/}: argocd.light's operation processors kept"
done
# A cluster without the reports controller (not the control plane): reportsResyncPeriod renders nothing, and no duplicate reportsController key.
new "${AL}/up" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme \
  --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev \
  --set kyverno.reportsResyncPeriod=1h
render_ok "${AL}/up" "prod kyverno.reportsResyncPeriod"
[ "$(grep -c '^        reportsController:$' "${AL}/up/${KV}")" = 1 ] && ! grep -q 'resyncPeriod' "${AL}/up/${KV}" \
  && ok "api-load: no reports controller, no resync period, one reportsController key" || bad "api-load: reportsResyncPeriod on a cluster without the reports controller"

al_refused() { # al_refused LABEL WANT --set ...
  local label="$1" want="$2"; shift 2
  new "${AL}/bad" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "$@"
  out="$(python3 hack/render.py --cluster "${AL}/bad/cluster.yaml" 2>&1)" && bad "${label} rendered" \
    || { grep -qF -- "${want}" <<<"${out}" && ok "${label} is refused" || bad "${label}: ${out}"; }
}
al_refused "a re-check interval of 0" "argocd.reconciliationTimeout is '0s'" --set argocd.reconciliationTimeout=0s
al_refused "a re-check interval without a unit" "argocd.reconciliationTimeout is '600'" --set argocd.reconciliationTimeout=600
al_refused "a compound jitter" "argocd.reconciliationJitter is '1m30s'" --set argocd.reconciliationJitter=1m30s
al_refused "0 status processors" "argocd.statusProcessors is 0" --set argocd.statusProcessors=0
al_refused "a text operation-processors count" "argocd.operationProcessors is 'many'" --set argocd.operationProcessors=many
al_refused "a scan interval in days" "kyverno.backgroundScanInterval is '1d'" --set kyverno.backgroundScanInterval=1d
al_refused "a text resync period" "kyverno.reportsResyncPeriod is 'soon'" --set kyverno.reportsResyncPeriod=soon
al_refused "admissionReports as text" "kyverno.admissionReports is 'no'" --set kyverno.admissionReports=no
al_refused "admissionReports as 0" "kyverno.admissionReports is 0" --set kyverno.admissionReports=0
al_refused "backgroundScanSkipResourceFilters as 1" "kyverno.backgroundScanSkipResourceFilters is 1" --set kyverno.backgroundScanSkipResourceFilters=1

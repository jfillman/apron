# tests/cases/63-runtime-owned.sh (see tests/run.sh)
# group: render
# secs: 14
# needs: lab eks
echo "== AW-1: runtimes/<type>.yaml owns every runtime difference (one cluster per runtime, a lab default cannot leak)"
TC="50-glidepath/tekton-operator/tektonconfig.yaml"
CA_APP="55-clearance/clearance/application.yaml"
# eks: coschedule per PipelineRun, the affinity assistant pinned to one zone (I-92), no Cilium entity
has "${K}/dev/${TC}" '^    coschedule: pipelineruns$' "eks-dev: coschedule pipelineruns (from runtimes/eks.yaml)"
has "${K}/dev/${TC}" '^    default-affinity-assistant-pod-template: \|$' "eks-dev: the affinity assistant has a pod template (I-92)"
has "${K}/dev/${TC}" '^        topology\.kubernetes\.io/zone: us-east-1b$' "eks-dev: the affinity assistant is pinned to <region><zoneSuffix>"
has "${K}/dev/${CA_APP}" '^            ciliumEntity: false$' "eks-dev: ciliumEntity false (from runtimes/eks.yaml)"
# kiac (lab dev) and kind (lab prod): no lab default leaks the other way either
for c in dev prod; do
  [ -f "${LAB}/${c}/${TC}" ] && has "${LAB}/${c}/${TC}" '^    coschedule: disabled$' "lab ${c}: coschedule disabled (from the runtime file)" || ok "lab ${c}: no Tekton to configure"
  if grep -q 'default-affinity-assistant-pod-template' "${LAB}/${c}/${TC}" 2>/dev/null; then bad "lab ${c}: the zone pin leaked from eks"; else ok "lab ${c}: no zone pin"; fi
done
# ciliumEntity: kiac (lab dev) runs Cilium; kind (lab prod) runs Calico, which enforces the ipBlock and has no cilium.io CRDs (W-85)
[ -f "${LAB}/dev/${CA_APP}" ] && has "${LAB}/dev/${CA_APP}" '^            ciliumEntity: true$' "lab dev (kiac): ciliumEntity true (from the runtime file)" || ok "lab dev: no Clearance application"
[ -f "${LAB}/prod/${CA_APP}" ] && has "${LAB}/prod/${CA_APP}" '^            ciliumEntity: false$' "lab prod (kind): ciliumEntity false (from the runtime file)" || ok "lab prod: no Clearance application"
# the runtime files themselves: every runtime states every runtime-owned key
python3 - <<'PY' && ok "every runtime file states ci.coschedule, ci.pinZone and networkPolicy.ciliumEntity" || bad "a runtime file lacks a runtime-owned key"
import sys
sys.path.insert(0, "hack")
from apronlib import RUNTIME_OWNED_KEYS, get, load_yaml
exp = {"eks": ("pipelineruns", True, False), "kind": ("disabled", False, False), "kiac": ("disabled", False, True), "existing": ("disabled", False, True)}
for rt, want in exp.items():
    d = load_yaml(f"runtimes/{rt}.yaml")
    got = tuple(get(d, k) for k in RUNTIME_OWNED_KEYS)
    assert got == want, (rt, got, want)
PY
# the zone suffix is the cluster's own fact: one cluster may name another zone
Z="${TMP}/eks-zone"; mkdir -p "${Z}"
python3 tests/merge_yaml.py "${K}/dev/cluster.yaml" 'ci: {zoneSuffix: a}' >"${Z}/cluster.yaml"
if python3 hack/render.py --cluster "${Z}/cluster.yaml" --out "${Z}" >/dev/null 2>"${Z}/err"; then
  has "${Z}/${TC}" '^        topology\.kubernetes\.io/zone: us-east-1a$' "ci.zoneSuffix: a pins us-east-1a"
else bad "render with ci.zoneSuffix a: $(head -1 "${Z}/err")"; fi
refuse "a ci.zoneSuffix that is not one letter" "${K}/dev" 'ci: {zoneSuffix: us-east-1b}'
# negatives: a runtime-owned key set by hand is refused, naming the key (even when it equals the runtime's value)
refuse "ciliumEntity set by hand on eks" "${K}/dev" 'networkPolicy: {ciliumEntity: true}'
refuse "ciliumEntity set by hand to the runtime's own value" "${K}/dev" 'networkPolicy: {ciliumEntity: false}'
refuse "coschedule set by hand on eks" "${K}/dev" 'ci: {coschedule: disabled}'
refuse "pinZone set by hand on eks" "${K}/dev" 'ci: {pinZone: false}'
refuse "ciliumEntity set to null on eks" "${K}/dev" 'networkPolicy: {ciliumEntity: null}'
refuse "coschedule set to null on eks" "${K}/dev" 'ci: {coschedule: null}'
refuse "pinZone set to null on eks" "${K}/dev" 'ci: {pinZone: null}'
refuse "ci set to null on eks (a parent that is not a mapping)" "${K}/dev" 'ci: null'
refuse "networkPolicy set to null on eks" "${K}/dev" 'networkPolicy: null'
refuse "ci set to a string on eks" "${K}/dev" 'ci: pipelineruns'
refuse "coschedule set by hand on a lab" "${LAB}/dev" 'ci: {coschedule: pipelineruns}'
for k in networkPolicy.ciliumEntity ci.coschedule ci.pinZone; do
  d="$(mktemp -d "${TMP}/refuse-named-XXXXXX")"
  case "${k}" in networkPolicy.*) y='networkPolicy: {ciliumEntity: true}';; ci.coschedule) y='ci: {coschedule: disabled}';; *) y='ci: {pinZone: false}';; esac
  python3 tests/merge_yaml.py "${K}/dev/cluster.yaml" "${y}" >"${d}/cluster.yaml"
  python3 hack/check.py --cluster "${d}/cluster.yaml" >/dev/null 2>"${d}/err"
  grep -q "${k} is owned by runtimes/eks.yaml" "${d}/err" && ok "the refusal names ${k}" || bad "refusal does not name ${k}: $(head -1 "${d}/err")"
  if python3 hack/render.py --cluster "${d}/cluster.yaml" --out "${d}" >/dev/null 2>&1; then bad "render accepted ${k} set by hand"; else ok "render refuses ${k} set by hand too"; fi
done

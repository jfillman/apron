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
exp = {"eks": ("pipelineruns", True, 65532, False), "kind": ("disabled", False, 65532, False), "kiac": ("disabled", False, 65532, True), "existing": ("disabled", False, 65532, True)}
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
# AW-1 (rest): the fsGroup policy, the NLB annotations and the JWKS path come from the runtime file too
FSG="30-policy/kyverno-policies/tekton-workspace-fsgroup.yaml"
TRF="10-crds-operators/traefik/traefik.yaml"
has "${K}/dev/${FSG}" '^                fsGroup: 65532,$' "eks-dev: the TaskRun-pod fsGroup comes from ci.workspaceFsGroup"
has "${K}/dev/${FSG}" 'kind: MutatingPolicy' "eks-dev: the fsGroup rule is a MutatingPolicy on the Pod"
has "${K}/dev/${TRF}" 'aws-load-balancer-alpn-policy: HTTP2Preferred$' "eks-dev: the NLB's ALPN policy (from runtimes/eks.yaml)"
has "${K}/dev/${TRF}" 'aws-load-balancer-nlb-target-type: ip$' "eks-dev: the NLB's target type (from runtimes/eks.yaml)"
has "${K}/dev/${TRF}" 'aws-load-balancer-ssl-ports: "443"$' "eks-dev: the NLB's TLS port"
has "${K}/dev/${TRF}" 'loadBalancerSourceRanges: \["203\.0\.113\.7/32"' "eks-dev: the source ranges (the cluster's own allow-list)"
for c in dev prod; do
  [ -f "${LAB}/${c}/${FSG}" ] && has "${LAB}/${c}/${FSG}" '^                fsGroup: 65532,$' "lab ${c}: the fsGroup policy is unchanged" || ok "lab ${c}: no Glidepath, so no fsGroup policy (as before)"
  if grep -q 'aws-load-balancer' "${LAB}/${c}/${TRF}"; then bad "lab ${c}: NLB annotations leaked"; else ok "lab ${c}: no NLB annotations"; fi
done
python3 - <<'PY' && ok "the runtime files state the fsGroup, the NLB annotations and the EKS issuer type" || bad "a runtime file's AW-1 (rest) values are wrong"
import sys
sys.path.insert(0, "hack")
from apronlib import get, load_yaml, jwks_url
e = load_yaml("runtimes/eks.yaml")
assert get(e, "traefik.loadBalancer.alpnPolicy") == "HTTP2Preferred" and get(e, "traefik.loadBalancer.targetType") == "ip"
assert get(e, "tower.issuerType") == "eks"
for rt in ("eks", "kind", "kiac", "existing"):
    assert get(load_yaml(f"runtimes/{rt}.yaml"), "ci.workspaceFsGroup") == 65532, rt
for rt in ("kind", "kiac", "existing"):
    d = load_yaml(f"runtimes/{rt}.yaml")
    assert get(d, "traefik.loadBalancer.alpnPolicy") is None and get(d, "tower.issuerType") is None, rt
assert jwks_url("https://oidc.eks.us-east-1.amazonaws.com/id/AB12", get(e, "tower.issuerType")).endswith("/id/AB12/keys")
PY
# the JWKS URL an eks cluster renders is <issuer>/keys, with the type from the runtime file (the cluster sets none)
if grep -q 'issuerType' "${K}/dev/cluster.yaml"; then bad "eks-dev: the test cluster sets tower.issuerType by hand"; else ok "eks-dev: no tower.issuerType in cluster.yaml"; fi
if grep -rqE 'jwksURL: .*/id/[0-9A-Za-z]+/keys|TOWER_JWKS_URL.*/keys|https://[^ ]*/id/[0-9A-Za-z]+/keys' "${K}/dev"; then ok "eks-dev: a rendered JWKS URL ends in /keys"; else bad "eks-dev: no <issuer>/keys JWKS URL rendered"; fi
refuse "alpnPolicy set by hand on eks" "${K}/dev" 'traefik: {loadBalancer: {alpnPolicy: None}}'
refuse "targetType set by hand on eks" "${K}/dev" 'traefik: {loadBalancer: {targetType: instance}}'
refuse "tower.issuerType set by hand on eks" "${K}/dev" 'tower: {issuerType: oidc}'
refuse "ci.workspaceFsGroup set by hand on eks" "${K}/dev" 'ci: {workspaceFsGroup: 1000}'
refuse "ci.workspaceFsGroup set by hand on a lab" "${LAB}/dev" 'ci: {workspaceFsGroup: 1000}'
# a lab hand-sets tower.issuerType legitimately (the runtime file does not own it there)
Lq="${TMP}/lab-issuertype"; mkdir -p "${Lq}"
python3 tests/merge_yaml.py "${LAB}/dev/cluster.yaml" 'tower: {issuerType: oidc}' >"${Lq}/cluster.yaml"
if python3 hack/check.py --cluster "${Lq}/cluster.yaml" >/dev/null 2>"${Lq}/err" || ! grep -q 'owned by' "${Lq}/err"; then ok "a lab may set tower.issuerType (not owned there)"; else bad "lab tower.issuerType refused as owned: $(head -1 "${Lq}/err")"; fi
for k in traefik.loadBalancer.alpnPolicy tower.issuerType ci.workspaceFsGroup; do
  d="$(mktemp -d "${TMP}/refuse-named2-XXXXXX")"
  case "${k}" in traefik.*) y='traefik: {loadBalancer: {alpnPolicy: None}}';; tower.*) y='tower: {issuerType: oidc}';; *) y='ci: {workspaceFsGroup: 1000}';; esac
  python3 tests/merge_yaml.py "${K}/dev/cluster.yaml" "${y}" >"${d}/cluster.yaml"
  python3 hack/check.py --cluster "${d}/cluster.yaml" >/dev/null 2>"${d}/err"
  grep -q "${k} is owned by runtimes/eks.yaml" "${d}/err" && ok "the refusal names ${k}" || bad "refusal does not name ${k}: $(head -1 "${d}/err")"
done

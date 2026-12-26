# tests/cases/83-argocd-exclude-runs.sh (see tests/run.sh)
# group: render
# secs: 8
# needs: lab
echo "== 1-ar. Argo CD without Tekton's runs (argocd.excludePipelineRuns, off by default): one more entry in resource.exclusions"
# Unset or false: both instances' argocd-cm render what they did before the key existed. true: each instance's exclusions keep every
# entry and get one more, and no other line of any file changes. A value that is not true or false is refused by check and render.
AR="${TMP}/argocd-exclude-runs"
AR_FILES=(01-argocd-platform/install.yaml 01-argocd-platform/argocd-apps-install/application.yaml)
for d in dev prod; do for f in "${AR_FILES[@]}"; do
  grep -qE 'PipelineRun|TaskRun|excludePipelineRuns' "${LAB}/${d}/${f}" && bad "exclude runs default (${d} ${f##*/}): a run kind rendered" \
    || ok "exclude runs default (${d} ${f##*/}): no run kind"
done; done

ar_new() { # ar_new DIR [more --set flags]
  local dir="$1"; shift
  new "${dir}" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "$@"
}
# The others are unset/'s cluster.yaml plus the key (merge_yaml), so the generated passwords are the same and the renders compare.
ar_new "${AR}/unset"
for x in false true; do
  mkdir -p "${AR}/${x}"
  python3 tests/merge_yaml.py "${AR}/unset/cluster.yaml" "argocd: {excludePipelineRuns: ${x}}" >"${AR}/${x}/cluster.yaml"
done
for x in unset false true; do render_ok "${AR}/${x}" "exclude runs ${x}"; done
python3 hack/check.py --cluster "${AR}/true/cluster.yaml" >/dev/null && ok "exclude runs true passes check" || bad "exclude runs true fails check"
diff -r -x cluster.yaml -x '.apron*' "${AR}/unset" "${AR}/false" >"${TMP}/ar.diff" && ok "exclude runs false: byte for byte the same as unset" \
  || bad "exclude runs false differs from unset: $(head -5 "${TMP}/ar.diff")"

# Byte for byte: each template without its `#@if argocd.excludePipelineRuns` block (that is, before the key existed) renders the same
# as unset; and true is unset plus exactly the block's own lines, in the two files only.
if out="$(python3 - "${AR}" "${AR_FILES[@]}" <<'PY' 2>&1
import os, sys
sys.path.insert(0, "hack")
import render
from apronlib import resolve
root, files = sys.argv[1], sys.argv[2:]
read = lambda *p: open(os.path.join(*p)).read()
changed = set()
for d, _, fs in os.walk(os.path.join(root, "unset")):
    for f in fs:
        rel = os.path.relpath(os.path.join(d, f), os.path.join(root, "unset"))
        if rel != "cluster.yaml" and not f.startswith(".apron") and read(root, "unset", rel) != read(root, "true", rel):
            changed.add(rel)
assert changed == set(files), f"files that differ: {sorted(changed)}"
for rel in files:
    lines = read("templates", rel).split("\n")
    at = [i for i, l in enumerate(lines) if l.strip() == "#@if argocd.excludePipelineRuns"]
    assert len(at) == 1, (rel, at)
    end = next(i for i in range(at[0], len(lines)) if lines[i].strip() == "#@end")
    block = lines[at[0] + 1:end]
    assert [l.strip() for l in block if not l.strip().startswith("#")] == \
        ["- apiGroups:", "- tekton.dev", "kinds:", "- PipelineRun", "- TaskRun"], (rel, block)
    before = "\n".join(lines[:at[0]] + lines[end + 1:])
    on, off = read(root, "true", rel), read(root, "unset", rel)
    added = "\n".join(block) + "\n"
    assert on.count(added) == 1 and on.replace(added, "") == off, f"{rel}: true is not unset plus the block"
    v = resolve(os.path.join(root, "unset", "cluster.yaml"))
    errors = []
    assert "excludePipelineRuns" not in before
    got = render.render_text(before, rel, dict(v, _dir=root), render.tokens(v), errors)
    assert not errors, errors
    assert got == off, f"{rel}: unset is not what the template rendered before the key"
PY
)"; then ok "exclude runs: unset is the render before the key; true adds only the block, in the two argocd-cm files"; else bad "exclude runs: ${out}"; fi

if [ "${HAVE_YAML}" = true ]; then
  out="$(python3 - "${AR}" "${AR_FILES[@]}" <<'PY' 2>&1
import os, sys, yaml
root, platform, apps = sys.argv[1:]
def cms(x):
    p = [d for d in yaml.safe_load_all(open(os.path.join(root, x, platform))) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "argocd-cm"]
    a = yaml.safe_load(open(os.path.join(root, x, apps)))["spec"]["source"]["helm"]["valuesObject"]["configs"]["cm"]
    assert len(p) == 1, len(p)
    return {"platform": p[0]["data"], "argocd-apps": a}
off, on = cms("unset"), cms("true")
run = {"apiGroups": ["tekton.dev"], "kinds": ["PipelineRun", "TaskRun"]}
# The default list of Argo CD 3.5 itself: setting resource.exclusions replaces it, so both instances must carry it.
default = {"Endpoints", "EndpointSlice", "Lease", "SelfSubjectReview", "TokenReview", "LocalSubjectAccessReview", "SelfSubjectAccessReview",
           "SelfSubjectRulesReview", "SubjectAccessReview", "CertificateSigningRequest", "CertificateRequest", "CiliumIdentity", "CiliumEndpoint",
           "CiliumEndpointSlice", "PolicyReport", "ClusterPolicyReport", "EphemeralReport", "ClusterEphemeralReport", "AdmissionReport",
           "ClusterAdmissionReport", "BackgroundScanReport", "ClusterBackgroundScanReport", "UpdateRequest"}
for k in off:
    a, b = (yaml.safe_load(c[k]["resource.exclusions"]) for c in (off, on))
    assert b == a + [run], (k, b)
    assert default <= {x for e in b for x in e["kinds"]}, (k, "a default exclusion is missing")
    rest = lambda c: {x: y for x, y in c[k].items() if x != "resource.exclusions"}
    assert rest(off) == rest(on), k
assert yaml.safe_load(on["platform"]["resource.exclusions"]) == yaml.safe_load(on["argocd-apps"]["resource.exclusions"])
PY
  )" && ok "exclude runs true: both instances keep every exclusion, Argo CD's defaults included, and add the runs" || bad "exclude runs true: ${out}"
fi

ar_refused() { # ar_refused LABEL YAML WANT: check and render both refuse, naming WANT
  local label="$1" out; mkdir -p "${AR}/bad"
  python3 tests/merge_yaml.py "${AR}/unset/cluster.yaml" "$2" >"${AR}/bad/cluster.yaml"
  out="$(python3 hack/check.py --cluster "${AR}/bad/cluster.yaml" 2>&1)" && { bad "${label}: check accepted it"; return; }
  grep -qF -- "$3" <<<"${out}" || { bad "${label}: check's refusal: ${out}"; return; }
  out="$(python3 hack/render.py --cluster "${AR}/bad/cluster.yaml" 2>&1)" && { bad "${label}: rendered"; return; }
  grep -qF -- "$3" <<<"${out}" && ok "${label} is refused" || bad "${label}: render's refusal: ${out}"
}
ar_refused "excludePipelineRuns as text" 'argocd: {excludePipelineRuns: "no"}' "argocd.excludePipelineRuns is 'no'"
ar_refused "excludePipelineRuns as 1" 'argocd: {excludePipelineRuns: 1}' "argocd.excludePipelineRuns is 1"

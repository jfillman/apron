# tests/cases/58-tower-rbac.sh (see tests/run.sh)
# group: render
# secs: 2
# needs: lab eks
echo "== Tower's read roles: one list, read verbs only"
if [ "${HAVE_YAML}" != true ]; then
  ok "Tower's read roles: skipped (no PyYAML)"
else
  if ! out="$(python3 - "${K}/man" "${K}/dev" "${K}/prod" "${LAB}/dev" <<'PY'
import os, sys, yaml
sys.path.insert(0, "hack")
import tower_reads as tr

man, dev, prod, lab = sys.argv[1:5]
LOCAL = "66-tower-access/rbac.yaml"
REMOTE = "00-bootstrap/backstage-ingestor-rbac/rbac.yaml"
errs = []

def docs(root, rel):
    p = os.path.join(root, rel)
    return [d for d in yaml.safe_load_all(open(p)) if d] if os.path.exists(p) else None

def roles(ds):
    return {d["metadata"]["name"]: d["rules"] for d in ds if d["kind"] in ("Role", "ClusterRole") and "rules" in d}

def bindings_of(ds, role):
    return [d for d in ds if d["kind"] in ("RoleBinding", "ClusterRoleBinding") and d["roleRef"]["name"] == role]

def granted(rules):
    return {(g, r) for ru in rules for g in ru["apiGroups"] for r in ru["resources"] if set(ru["verbs"]) & set(tr.READ_VERBS)}

def writes(rules):
    return sorted({v for ru in rules for v in ru["verbs"]} - set(tr.READ_VERBS))

def uncovered(kinds, rules):
    have = granted(rules)
    return [f"{g}/{r}" for g, r in kinds if (g, r) not in have or (g, r + "/status") not in have]

want = sorted(map(list, tr.TOWER_CATALOG_KINDS))
seen = 0
for root, rel, role, kind in [(man, LOCAL, "tower-local-catalog-reader", "ServiceAccount"),
                              (dev, REMOTE, "tower-catalog-reader", "User"),
                              (prod, REMOTE, "tower-catalog-reader", "User"),
                              (lab, REMOTE, "tower-catalog-reader", "User")]:
    ds = docs(root, rel)
    label = f"{os.path.basename(root)}:{rel}"
    if ds is None:
        errs.append(f"{label}: not rendered"); continue
    rs = roles(ds)
    if role not in rs:
        errs.append(f"{label}: no {role}"); continue
    seen += 1
    # the rendered role is exactly the list's rules, so the in-cluster and the remote role cannot differ
    if rs[role] != yaml.safe_load(tr.catalog_rules()):
        errs.append(f"{label}: {role} rules differ from hack/tower_reads.py")
    miss = uncovered(tr.TOWER_CATALOG_KINDS, rs[role])
    if miss:
        errs.append(f"{label}: no grant for {miss}")
    b = bindings_of(ds, role)
    if len(b) != 1 or b[0]["subjects"][0]["kind"] != kind:
        errs.append(f"{label}: {role} is not bound to exactly one {kind}")
    # nothing in the file grants write: every role defined here uses read verbs only
    for name, rules in rs.items():
        for ru in rules:
            if writes([ru]):
                errs.append(f"{label}: {name} grants {writes([ru])}")
            if "*" in ru["resources"] or "*" in ru["apiGroups"]:
                errs.append(f"{label}: {name} uses a wildcard")
if seen != 4:
    errs.append(f"checked {seen} of 4 renders")

# negative: a kind Tower reads that no role grants is reported
rendered = roles(docs(man, LOCAL))["tower-local-catalog-reader"]
if uncovered(tr.TOWER_CATALOG_KINDS + [("catalog.hangar.io", "newkinds")], rendered) != ["catalog.hangar.io/newkinds"]:
    errs.append("negative: an ungranted kind was not reported")
# negative: a write verb is caught by the same check
if writes([{"verbs": ["get", "create"]}, {"verbs": ["patch"]}]) != ["create", "patch"]:
    errs.append("negative: a write verb was not reported")

# when a Backstage checkout is given, every custom resource its app-config reads has a grant in the rendered Tower roles
repo = os.environ.get("APRON_BACKSTAGE_REPO")
if repo:
    cfg = yaml.safe_load(open(os.path.join(repo, "app-config.yaml")))
    crs = []
    def walk(x):
        if isinstance(x, dict):
            if "customResources" in x:
                crs.extend((c["group"], c["plural"]) for c in x["customResources"])
            for v in x.values(): walk(v)
        elif isinstance(x, list):
            for v in x: walk(v)
    walk(cfg)
    allr = []
    for rel in (LOCAL, REMOTE):
        for root in (man, dev):
            ds = docs(root, rel)
            if ds: allr += [ru for rs in roles(ds).values() for ru in rs]
    # tekton.dev is read through `view`'s aggregation (Tekton ships an aggregate-to-view role), not a grant here
    for g, p in sorted(set(crs)):
        if g != "tekton.dev" and (g, p) not in granted(allr):
            errs.append(f"backstage app-config reads {g}/{p}: no grant in Tower's read roles")
print("\n".join(errs))
PY
)"; then
    bad "Tower's read roles: the check raised an exception (${out:-see stderr})"
  elif [ -z "${out}" ]; then
    ok "Tower's read roles: one list renders the in-cluster role (eks-man) and the federated-user role (eks-dev, eks-prod, lab); read verbs only; an ungranted kind is reported"
  else
    bad "Tower's read roles: ${out}"
  fi
fi

"""The custom resources Tower reads that need a grant of their own: one list, read by every Tower read role.

Tower's read access to a cluster is `view` plus `crossplane-browse`, and `crossplane-browse` only reaches an XR kind
through the aggregated role Crossplane's RBAC manager builds for its XRD. That role came late or not at all on EKS (bug
14: Tower's in-cluster ServiceAccount on eks-man got 403 on catalog.hangar.io XRs), so these kinds are also granted
explicitly, by `@@TOWER_CATALOG_RULES@@` in two templates that render the same rules:

  - 66-tower-access/rbac.yaml: the in-cluster role (tower-local-catalog-reader) for Tower's ServiceAccount, on the
    cluster Tower runs on;
  - 00-bootstrap/backstage-ingestor-rbac/rbac.yaml: tower-catalog-reader for Tower's federated user, on every remote.

Where the list comes from: the catalog.hangar.io kinds are Airframe's catalog XRDs (idp-service-catalog); Tower's
backend lists them through the kubernetes-ingestor and its own XR views (backstage packages/backend/src/componentCatalog.ts
and clusterPickerFields.ts). Backstage keeps no static list of what it reads (the kubernetes.customResources entries in
its app-config.yaml name only argoproj.io and gateway.networking.k8s.io, which have their own grants in the same
templates), so tests/cases/58-tower-rbac.sh diffs this list against the XRDs in a Backstage checkout when
APRON_BACKSTAGE_REPO points at one, and always checks the rendered roles against it. Add a kind here when Tower starts
reading one; the test fails on a kind Tower reads that no role grants.

Read verbs only, by construction (READ_VERBS); tests/cases/58-tower-rbac.sh fails on any other verb in a rendered Tower
read role.
"""
import json

READ_VERBS = ["get", "list", "watch"]

# (apiGroup, resource): each also grants its /status subresource.
TOWER_CATALOG_KINDS = [
    ("catalog.hangar.io", "dexes"),
    ("catalog.hangar.io", "mongodbs"),
    ("catalog.hangar.io", "postgresqls"),
    ("catalog.hangar.io", "rabbitmqs"),
    ("catalog.hangar.io", "redis"),
    ("catalog.hangar.io", "rolloutwatches"),
    ("catalog.hangar.io", "secretstores"),
    ("catalog.hangar.io", "slos"),
]


def catalog_rules():
    """The RBAC rules for TOWER_CATALOG_KINDS, one per group, as a single-line JSON array (a valid YAML flow sequence)."""
    groups = {}
    for group, resource in TOWER_CATALOG_KINDS:
        groups.setdefault(group, []).extend([resource, f"{resource}/status"])
    return json.dumps([{"apiGroups": [g], "resources": r, "verbs": READ_VERBS} for g, r in groups.items()])

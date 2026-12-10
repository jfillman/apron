#!/usr/bin/env python3
"""Edit the fleet's clusters.yaml for `apron fleet` (docs/clusters-file.md).

Uses ruamel.yaml when installed, which keeps comments; otherwise PyYAML, which drops them (a warning says so).
  add           --fleet FILE --values-json JSON [--api-server URL] [--ca-data B64]
                add or update one cluster record; ensure scm: {owner}. apiServer and caData (the cluster's API endpoint and
                CA, public values, never a credential) come from --api-server/--ca-data, else runtime.eks.apiServer/caData
  set-infisical --fleet FILE --org-id X --url U [--in-cluster-url U]
"""
import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from apronlib import ApronError, endpoint_problems, fleet_scm_host, fleet_tenants_repo, strict_safe_load  # noqa: E402

try:
    from ruamel.yaml import YAML
    _yaml = YAML()
    _yaml.preserve_quotes = True
    _yaml.width = 1 << 20  # a base64 caData is over 1000 characters: never fold it onto the next line
    _yaml.indent(mapping=2, sequence=4, offset=2)

    def load(path):
        with open(path) as f:
            return _yaml.load(f) or {}

    def dump(doc, path):
        with open(path, "w") as f:
            _yaml.dump(doc, f)
except ImportError:
    import yaml

    def load(path):
        with open(path) as f:
            try:
                return strict_safe_load(f.read(), path) or {}
            except ApronError as e:
                sys.exit(str(e))

    def dump(doc, path):
        print(f"note: ruamel.yaml is not installed, so comments in {path} were not preserved "
              "(pip install ruamel.yaml, or restore them from git)", file=sys.stderr)
        with open(path, "w") as f:
            yaml.safe_dump(doc, f, sort_keys=False, width=1 << 20)  # a base64 caData is over 1000 characters: never fold it


def read_fleet(path):
    return load(path) if os.path.exists(path) else {}


def record_for(v, api_server=None, ca_data=None, fleet_host="github.com"):
    name = v["name"]
    rec = {"name": name, "zone": v.get("zone"), "roles": list(v.get("roles") or [])}
    # A bare name only under the fleet's own host and owner; any other repository keeps its full URL (apronlib.fleet_tenants_repo).
    tenants = fleet_tenants_repo(v, fleet_host)
    if tenants:
        rec["tenantsRepo"] = tenants
    rt_cfg = v.get("runtime")
    rt = rt_cfg.get("type") if isinstance(rt_cfg, dict) else rt_cfg
    # A managed (existing) cluster publishes its own issuer; Apron's issuer applies to kiac/kind only.
    issuer = v.get("serviceAccountIssuer") or (v.get("issuer") if rt != "existing" else None)
    if issuer:
        rec["serviceAccountIssuer"] = issuer
    # The endpoint Tower reads this cluster from (M-1): explicit flags win, then runtime.eks.apiServer / caData
    # (hangar-infra's `terraform output -raw endpoint` / `ca_data`). Absent stays absent.
    eks = (rt_cfg.get("eks") if isinstance(rt_cfg, dict) and rt == "eks" else None) or {}  # a leftover runtime.eks on another runtime is not read
    api_server = api_server or eks.get("apiServer") or None
    ca_data = ca_data or eks.get("caData") or None
    problems = endpoint_problems(api_server, ca_data)
    if problems:
        sys.exit(f"{name}: " + "; ".join(problems))
    if api_server:
        rec["apiServer"] = str(api_server)
    if ca_data:
        rec["caData"] = str(ca_data)
    flags = {"cicdReady": False, "crossplaneReady": False}
    if (v.get("infisical") or {}).get("host"):
        flags["infisicalHost"] = True
    rec["airframe"] = flags
    # AW-7: a cluster that runs the Argo CD gate says so, and the cluster that runs the core renders it as a foreign cluster
    # it trusts (apronlib.fleet_foreign_clusters). Absent stays absent.
    if (((v.get("clearance") or {}).get("gate") or {}).get("enabled")):
        rec["clearance"] = {"gate": True}
    # Every record but the control plane's is a release target: Glidepath's relay reads that cluster's token from
    # this Secret (synced from Infisical key relay-token-<name> on the hub), so the field is required there.
    if "control-plane" not in rec["roles"]:
        rec["glidepath"] = {"relaySecretName": f"cluster-{name}-relay-token"}
    return {k: x for k, x in rec.items() if x is not None}


def cmd_add(a):
    v = json.loads(a.values_json)
    doc = read_fleet(a.fleet)
    owner = (v.get("scm") or {}).get("owner")
    if not owner:
        sys.exit("resolved values have no scm.owner")
    scm = doc.get("scm")
    if scm is None:
        doc["scm"] = {"owner": owner}
    elif scm.get("owner") != owner:
        sys.exit(f"{a.fleet} has scm.owner {scm.get('owner')!r}, this cluster has {owner!r}: one owner per fleet")
    clusters = doc.setdefault("clusters", [])
    try:
        fleet_host = fleet_scm_host(doc)
    except ApronError as e:
        sys.exit(str(e))
    new = record_for(v, a.api_server, a.ca_data, fleet_host)
    for rec in clusters:
        if rec.get("name") == new["name"]:
            # Update the shared fields; keep readiness flags a person already attested, and anything else.
            flags = rec.get("airframe") or {}
            for k, x in new.items():
                if k == "airframe":
                    for fk, fx in x.items():
                        flags.setdefault(fk, fx)
                    rec["airframe"] = flags
                elif k == "clearance":
                    cl = rec.get("clearance") or {}
                    for ck, cx in x.items():
                        cl.setdefault(ck, cx)
                    rec["clearance"] = cl
                elif k == "glidepath":
                    gp = rec.get("glidepath") or {}
                    for gk, gx in x.items():
                        gp.setdefault(gk, gx)
                    rec["glidepath"] = gp
                else:
                    rec[k] = x
            print(f"updated {new['name']} in {a.fleet}")
            break
    else:
        clusters.append(new)
        print(f"added {new['name']} to {a.fleet}")
    dump(doc, a.fleet)


def cmd_set_infisical(a):
    doc = read_fleet(a.fleet)
    inf = doc.get("infisical") or {}
    inf["orgId"] = a.org_id
    inf["url"] = a.url
    if a.in_cluster_url:
        inf["inClusterUrl"] = a.in_cluster_url
    if not inf.get("inClusterUrl"):
        sys.exit("infisical.inClusterUrl is required too (--in-cluster-url): the chart refuses a block with an empty field")
    doc["infisical"] = inf
    dump(doc, a.fleet)
    print(f"set infisical in {a.fleet}")


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("add")
    s.add_argument("--fleet", required=True)
    s.add_argument("--values-json", required=True)
    s.add_argument("--api-server")
    s.add_argument("--ca-data")
    s = sub.add_parser("set-infisical")
    s.add_argument("--fleet", required=True)
    s.add_argument("--org-id", required=True)
    s.add_argument("--url", required=True)
    s.add_argument("--in-cluster-url")
    a = p.parse_args()
    {"add": cmd_add, "set-infisical": cmd_set_infisical}[a.cmd](a)


if __name__ == "__main__":
    main()

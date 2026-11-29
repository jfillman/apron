#!/usr/bin/env python3
"""tests/sync_policy_check.py INVENTORY RENDER_DIR... - AW-11: no Argo CD Application renders manual unless the inventory says so.

INVENTORY (tests/fixtures/sync-inventory.yaml) lists every Application Apron renders by name, as `automated` or `manual`.
Checked over every render dir given:
  1. an Application the inventory marks automated renders with syncPolicy.automated;
  2. an Application that renders without it is in the inventory's `manual` list and carries the reason, the annotation
     hangar.io/sync-manual-reason (a non-empty string), in its template;
  3. an Application that renders automated carries no reason annotation (a stale reason is a lie);
  4. every rendered Application is in the inventory (a new app is classified when it is added), and every inventory entry is
     rendered by at least one dir (no stale entries).
Prints one line per problem and exits 1 if there is any."""
import os, sys
import yaml

REASON = "hangar.io/sync-manual-reason"


def apps(root):
    for d, _, fs in os.walk(root):
        # Helm chart templates (Go templates) and ApplicationSet templates are not plain YAML, and generate tenant apps.
        if "/chart/" in d + "/":
            continue
        for f in fs:
            if not f.endswith((".yaml", ".yml")) or f.endswith(".tmpl.yaml"):
                continue
            p = os.path.join(d, f)
            try:
                docs = list(yaml.safe_load_all(open(p)))
            except yaml.YAMLError:
                continue
            for doc in docs:
                if isinstance(doc, dict) and doc.get("kind") == "Application" and str(doc.get("apiVersion", "")).startswith("argoproj.io/"):
                    yield os.path.relpath(p, root), doc


def main(inv_path, roots):
    inv = yaml.safe_load(open(inv_path))
    automated, manual = set(inv.get("automated") or []), set(inv.get("manual") or {})
    problems, seen = [], set()
    if automated & manual:
        problems.append(f"inventory lists both automated and manual: {sorted(automated & manual)}")
    count = 0
    for root in roots:
        for rel, doc in apps(root):
            count += 1
            name = doc["metadata"]["name"]
            seen.add(name)
            where = f"{os.path.basename(root.rstrip('/'))}:{rel}"
            sp = (doc.get("spec") or {}).get("syncPolicy") or {}
            auto = sp.get("automated")
            # Argo CD: automated sync is on when the block is present and `enabled` is absent or true (not merely non-empty).
            is_auto = isinstance(auto, dict) and auto.get("enabled") is not False
            reason = ((doc["metadata"].get("annotations") or {}).get(REASON) or "").strip()
            if name not in automated and name not in manual:
                problems.append(f"{where}: {name} is not in the inventory (add it to automated or manual)")
            if name in automated and not is_auto:
                problems.append(f"{where}: {name} is marked automated in the inventory but renders manual")
            if not is_auto and name not in manual:
                problems.append(f"{where}: {name} renders manual but is not in the inventory's manual list")
            if not is_auto and not reason:
                problems.append(f"{where}: {name} renders manual with no {REASON} annotation")
            if is_auto and reason:
                problems.append(f"{where}: {name} renders automated but still carries {REASON}")
    if count == 0:
        problems.append("no Application found in any render dir (vacuous)")
    for name in sorted((automated | manual) - seen):
        problems.append(f"inventory entry {name} is rendered by none of the dirs (stale)")
    print("\n".join(problems))
    print(f"{count} Applications checked, {len(seen)} distinct", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2:]))

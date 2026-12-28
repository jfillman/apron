#!/usr/bin/env python3
"""tests/fresh-cluster/apps.py - judge a fresh cluster's Argo CD Applications (AW-5).

    apps.py expected DIR                      the Applications DIR's render declares (name per line)
    apps.py manual DIR                        the manual ones (no automated sync policy), in docs/after-up.md's sync order
    apps.py leftout FULL_DIR SLIM_DIR         the apps the full dev render declares and the slim one does not; exit 1 unless that is
                                              exactly LEFT_OUT (the observability stack the fresh-cluster test leaves out)
    apps.py judge --render DIR APPS.json      judge one `kubectl get applications -A -o json`; exit 1 if any app fails
    apps.py wait --render DIR --context C --timeout S [--interval S] [--no-secret-store]
                                              poll until every app passes or S seconds pass; exit 1 on timeout

An app passes when it exists, its sync status is Synced, its health is Healthy and its last operation did not fail. An app
the render declares that the cluster does not have fails as "not created". On failure the first failing app is printed
first, with its last sync message: apps are ordered by the render's sync order (sync wave, then the docs/after-up.md order,
then name), so the first one is the likeliest cause of the rest. Standard library plus PyYAML.
"""
import argparse
import json
import os
import subprocess
import sys
import time

import yaml

# The Application manifests root-app-of-apps.yaml includes (its directory.include glob).
INCLUDED = ("application.yaml", "packages-application.yaml", "secret-application.yaml", "applicationset.yaml")


# Apps that cannot sync on the CI runner, and why. The runner has no credentials for a private repository, so an app whose
# source is one fails there with "authentication required: Repository not found" however good the render is. Such an app
# must still exist (a missing one is "not created"); only its sync/health is not judged. Add to this only for a source CI
# cannot read, never for an app that is broken.
CI_UNSYNCABLE = {
    "check-rides": "its source, the private check-rides repo, needs repo credentials the CI runner does not have",
}


# Apps whose health depends on an ExternalSecret reading the platform secret store (ClusterSecretStore platform-secret-store,
# backed by Infisical). The fresh-cluster test has no secret provider by design: no Infisical project or machine identity
# exists (a person makes them by hand, docs/after-up.md), so the store never becomes Ready and these apps stay Degraded or
# Progressing however good the render is. Judged only when run.sh passes --no-secret-store, i.e. it saw the store not Ready
# itself, and then only their HEALTH is excused: the app must exist and no resource that failed to sync may be anything but an ExternalSecret.
# That keeps the namespace-order and CRD-order mistakes this test exists for (a sync failure) visible, including the
# negative's glidepath-control-plane/fulcio-system failure. glidepath-catalog and cdevents-broker-auth must never be added
# here: step 6b requires them. Add to this only for an app that waits on a secret from the store, never for a broken one.
# The apps this test leaves out on purpose (I-8, M-57): the observability stack, switched off in the TEST cluster only with
# `--set components.observability=false` (run.sh; FRESH_OBSERVABILITY=true keeps it). On the 4-CPU runner the dev profile's
# kind node went NotReady (docs/fresh-cluster.md has the runs). `leftout` compares the full dev render with the slim one and
# fails unless the difference is exactly these names, so the list cannot drift silently: a new observability app, or a switch
# that stops dropping one, fails the test before any cluster exists. Every other app is judged as before.
# Never add an app here for being broken or slow: only for being part of the observability component.
LEFT_OUT = {
    "kube-prometheus-stack": "the metrics stack (Prometheus, Alertmanager, Grafana)",
    "grafana-admin": "Grafana's admin login, generated in the cluster",
    "argocd-sync-alerts": "alert rules for kube-prometheus-stack",
    "argo-rollouts-metrics": "ServiceMonitor for the Argo Rollouts controller",
    "loki": "log storage",
    "tempo": "trace storage",
    "thanos": "long-term metrics",
    "thanos-receive-access": "Thanos Receive access for the Tower cluster",
    "minio": "object storage for Thanos, Loki and Tempo",
    "minio-secrets": "MinIO credentials from the platform secret store",
    "otel-collector": "OpenTelemetry collector",
    "otel-instrumentation": "OpenTelemetry auto-instrumentation",
    "opentelemetry-operator": "OpenTelemetry operator",
}


SECRET_STORE_DEPENDENT = {
    "holmesgpt": "its pods mount Secrets that holmesgpt-creds' ExternalSecrets fill from the platform secret store",
    "holmesgpt-creds": "its ExternalSecrets read the platform secret store",
    "argocd-apps-repo-creds": "its repo-creds ExternalSecret reads the platform secret store",
    "argocd-platform-repo-creds": "its repo-creds ExternalSecret reads the platform secret store",
    "minio-secrets": "its ExternalSecret reads the platform secret store",
    "clearance-config": "its ExternalSecret reads the platform secret store",
    "glidepath-control-plane": "its Deployments wait on Secrets the platform secret store fills",
    "autopilot-gateway": "its model-key and postgres ExternalSecrets read the platform secret store",
    "crossplane-packages": "its provider credentials come from the platform secret store",
    "tekton-operator": "its credentials come from the platform secret store",
    "infisical": "it is the store's own provider: its project and machine identity are made by hand",
}


def declared(render):
    """{name: {"wave": int, "manual": bool, "path": rel, "kind": kind}} for every Application or ApplicationSet the root
    app-of-apps picks up, plus the root itself. Chart templates (a directory under a chart/) are not root-included."""
    out = {}
    for dirpath, dirs, files in os.walk(render):
        dirs[:] = sorted(d for d in dirs if d != ".git" and d != "chart")
        for f in sorted(files):
            rel = os.path.relpath(os.path.join(dirpath, f), render)
            if f not in INCLUDED and rel != "root-app-of-apps.yaml":
                continue
            with open(os.path.join(dirpath, f)) as fh:
                for doc in yaml.safe_load_all(fh):
                    if not isinstance(doc, dict) or doc.get("kind") not in ("Application", "ApplicationSet"):
                        continue
                    md = doc.get("metadata") or {}
                    sp = (doc.get("spec") or {}).get("syncPolicy") or {}
                    wave = int((md.get("annotations") or {}).get("argocd.argoproj.io/sync-wave", "0"))
                    out[md["name"]] = {"wave": wave, "manual": doc["kind"] == "Application" and "automated" not in sp,
                                       "path": rel, "kind": doc["kind"]}
    return out


def after_up_rank(name, info):
    """docs/after-up.md's manual-sync order: Crossplane, then external-secrets, then the rest of 10-crds-operators, then
    40-observability, then the cluster registry, then everything else."""
    path = info["path"]
    if name == "crossplane":
        return 0
    if name == "external-secrets":
        return 1
    if path.startswith("10-crds-operators/"):
        return 2
    if path.startswith("40-observability/"):
        return 3
    if name == "cluster-registry":
        return 4
    return 5


def order(decl):
    return sorted(decl, key=lambda n: (decl[n]["wave"], after_up_rank(n, decl[n]), n))


def manual(decl):
    return [n for n in order(decl) if decl[n]["manual"]]


def last_message(app):
    """The most useful line Argo CD has for why an app is not Synced and Healthy."""
    st = app.get("status") or {}
    op = st.get("operationState") or {}
    parts = []
    if op.get("phase") in ("Failed", "Error") or (op.get("message") and st.get("sync", {}).get("status") != "Synced"):
        parts.append(f"last sync {op.get('phase', '?')}: {op.get('message', '').strip()}")
    for r in (op.get("syncResult") or {}).get("resources") or []:
        if r.get("status") in ("SyncFailed",) or r.get("hookPhase") in ("Failed", "Error"):
            parts.append(f"{r.get('kind')}/{r.get('namespace', '')}/{r.get('name')}: {r.get('message', '').strip()}")
    for c in st.get("conditions") or []:
        parts.append(f"{c.get('type')}: {c.get('message', '').strip()}")
    if st.get("health", {}).get("status") not in (None, "Healthy"):
        for r in st.get("resources") or []:
            h = r.get("health") or {}
            if h.get("status") not in (None, "Healthy"):
                parts.append(f"{r.get('kind')}/{r.get('namespace', '')}/{r.get('name')} {h.get('status')}: "
                             f"{h.get('message', '').strip()}")
    if st.get("health", {}).get("message"):
        parts.append(st["health"]["message"].strip())
    return " | ".join(p for p in parts if p.strip()) or "no message"


def verdict(app):
    """None when the app passes, else a short reason."""
    if app is None:
        return "not created"
    st = app.get("status") or {}
    sync, health = (st.get("sync") or {}).get("status", "Unknown"), (st.get("health") or {}).get("status", "Unknown")
    phase = (st.get("operationState") or {}).get("phase")
    if app.get("kind") == "ApplicationSet":
        bad = [c for c in st.get("conditions") or [] if c.get("type") == "ErrorOccurred" and c.get("status") == "True"]
        return f"ApplicationSet error: {bad[0].get('message', '')}" if bad else None
    if sync == "Synced" and health == "Healthy" and phase not in ("Failed", "Error", "Running"):
        return None
    return f"sync={sync} health={health}" + (f" operation={phase}" if phase else "")


EXCUSED_SEEN = set()  # each excused app is printed once per run, not on every poll


def store_wait(message):
    """True when an ExternalSecret's message says it is waiting on the secret store (not an apply or validation error)."""
    m = (message or "").lower()
    return any(t in m for t in ("could not get secret data", "secretsyncederror", "secret store", "secretstore", "not ready"))


def excusable(app):
    """A secret-store-dependent app is excused only for health that is a wait on the store. Never excused: an app that does
    not exist, one with a ComparisonError (or other *Error) condition, one whose operation phase is Error, any resource whose
    sync failed (SyncFailed, or a hook that Failed/Errored) whatever its kind, except an ExternalSecret whose message is a store wait, and one whose operation Failed without an
    applied ExternalSecret whose health message is a store wait to account for it. A missing namespace, a bad manifest or an
    apply error is a render bug, so it stays a failure. Its sync status may be OutOfSync while hooks retry."""
    if app is None:
        return False
    st = app.get("status") or {}
    if any(str(c.get("type", "")).endswith("Error") for c in st.get("conditions") or []):
        return False
    op = st.get("operationState") or {}
    if not op.get("phase") or op.get("phase") == "Error":  # no operation: its sync never started, so nothing is installed
        return False
    results = (op.get("syncResult") or {}).get("resources") or []
    for r in results:
        # Argo CD 3.5 also writes hookPhase=Failed on an ordinary resource whose health is Degraded, so a failed hook phase
        # counts only for a resource that is a hook (hookType set); SyncFailed counts for every resource.
        if r.get("kind") == "ExternalSecret" and r.get("status") == "SyncFailed" and not r.get("hookType") and store_wait(r.get("message")):
            continue  # Argo CD marks an ExternalSecret that is Degraded waiting on the store as SyncFailed with that health message
        if r.get("status") == "SyncFailed" or (r.get("hookType") and r.get("hookPhase") in ("Failed", "Error")):
            return False
    if op.get("phase") == "Failed":
        # Resource health is not in the Application object here (the controller does not persist it), so the evidence is the
        # sync result's own message for an ExternalSecret that applied (not SyncFailed): a store wait, not an apply error.
        return any(r.get("kind") == "ExternalSecret" and store_wait(r.get("message")) for r in results)
    return True


def judge(decl, live, secret_store_down=False):
    """(failures, passed): failures is [(name, reason, message)] in sync order, then apps the render does not declare."""
    by = {}
    for item in live.get("items") or []:
        by[item["metadata"]["name"]] = item
    failures, passed = [], 0
    for n in order(decl):
        app = by.get(n)
        if app is not None and decl[n]["kind"] == "ApplicationSet":
            app = {**app, "kind": "ApplicationSet"}
        why = verdict(app)
        if why is not None and app is not None and n in CI_UNSYNCABLE:
            print(f"  skip {n}: {why} ({CI_UNSYNCABLE[n]})")
            why = None
        if why is not None and secret_store_down and n in SECRET_STORE_DEPENDENT and excusable(app):
            if n not in EXCUSED_SEEN:
                EXCUSED_SEEN.add(n)
                print(f"  excused {n}: {why} ({SECRET_STORE_DEPENDENT[n]}; platform-secret-store is not Ready in this test)", flush=True)
            why = None
        if why is None:
            passed += 1
        else:
            failures.append((n, why, "" if app is None else last_message(app)))
    for n in sorted(set(by) - set(decl)):  # generated by an ApplicationSet, or the render's own children
        why = verdict(by[n])
        if why is None:
            passed += 1
        else:
            failures.append((n, why, last_message(by[n])))
    return failures, passed


def report(failures, passed, out=sys.stdout):
    if not failures:
        print(f"every Argo CD app is Synced and Healthy ({passed} apps)", file=out)
        return
    n, why, msg = failures[0]
    print(f"FIRST FAILING APP: {n}: {why}: {msg}", file=out)
    print(f"{len(failures)} failing, {passed} passing:", file=out)
    for n, why, msg in failures:
        print(f"  {n}: {why}: {msg[:600]}", file=out)


def leftout(full, slim, out=None):
    """0 when the apps `full` declares and `slim` does not are exactly LEFT_OUT, and the slim render adds none; else 1."""
    out = out or sys.stdout
    gone, added = set(full) - set(slim), set(slim) - set(full)
    for n in sorted(gone):
        print(f"  left out: {n}: {LEFT_OUT.get(n, 'NOT in LEFT_OUT')}", file=out)
    bad = False
    if gone != set(LEFT_OUT):
        print(f"FAIL the switch dropped {sorted(gone - set(LEFT_OUT))} not in LEFT_OUT, and did not drop {sorted(set(LEFT_OUT) - gone)}", file=out)
        bad = True
    if added:
        print(f"FAIL the slim render declares apps the full one does not: {sorted(added)}", file=out)
        bad = True
    return 1 if bad else 0


def kubectl_apps(context, deadline=None, tries=3):
    """One `kubectl get` of every Application, retried: on 12-09 a loaded API server timed out at 60s. Every attempt and pause
    is bounded by the time left before `deadline` (epoch seconds), so retries never push a wait past its timeout."""
    for attempt in range(tries):
        left = 120 if deadline is None else min(120, deadline - time.time())
        if left < 5 and attempt > 0:
            raise RuntimeError("no time left to retry kubectl")
        try:
            out = subprocess.run(["kubectl", "--context", context, "get", "applications.argoproj.io,applicationsets.argoproj.io",
                                  "-A", "-o", "json", f"--request-timeout={int(max(left, 5)) - 2}s"],
                                 capture_output=True, text=True, timeout=max(left, 5))
        except subprocess.TimeoutExpired:
            if attempt == tries - 1:
                raise
            continue
        if out.returncode == 0:
            break
        if attempt == tries - 1:
            raise RuntimeError(out.stderr.strip())
        time.sleep(min(5, max(0, (deadline or time.time() + 5) - time.time())))
    data = json.loads(out.stdout)
    for item in data.get("items") or []:
        item.setdefault("kind", "Application")
    return data


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    for c in ("expected", "manual"):
        sub.add_parser(c).add_argument("render")
    lo = sub.add_parser("leftout")
    lo.add_argument("full")
    lo.add_argument("slim")
    j = sub.add_parser("judge")
    j.add_argument("--render", required=True)
    j.add_argument("apps")
    w = sub.add_parser("wait")
    w.add_argument("--render", required=True)
    w.add_argument("--context", required=True)
    w.add_argument("--timeout", type=int, default=2700)
    w.add_argument("--interval", type=int, default=30)
    w.add_argument("--no-secret-store", action="store_true",
                   help="platform-secret-store is not Ready: excuse the health of SECRET_STORE_DEPENDENT apps, and print each")
    w.add_argument("--failed-out", help="on a timeout, write the failing apps' names here, one per line")
    a = ap.parse_args()
    if a.cmd == "leftout":
        return leftout(declared(a.full), declared(a.slim))
    decl = declared(a.render)
    if a.cmd == "expected":
        print("\n".join(order(decl)))
        return 0
    if a.cmd == "manual":
        print("\n".join(manual(decl)))
        return 0
    if a.cmd == "judge":
        with open(a.apps) as f:
            failures, passed = judge(decl, json.load(f))
        report(failures, passed)
        return 1 if failures else 0
    deadline, last = time.time() + a.timeout, None
    while True:
        try:
            failures, passed = judge(decl, kubectl_apps(a.context, deadline), a.no_secret_store)
        except (RuntimeError, subprocess.TimeoutExpired, json.JSONDecodeError) as e:
            print(f"kubectl: {e}", file=sys.stderr)
            failures, passed = [("(kubectl)", "unreachable", str(e))], 0
        if not failures:
            report(failures, passed)
            return 0
        summary = f"{len(failures)} failing, {passed} passing; first: {failures[0][0]} ({failures[0][1]})"
        if summary != last:
            print(f"{int(deadline - time.time())}s left: {summary}", flush=True)
            last = summary
        if time.time() >= deadline:
            print(f"timed out after {a.timeout}s", flush=True)
            report(failures, passed)
            if a.failed_out:
                with open(a.failed_out, "w") as f:
                    f.write("".join(f"{n}\n" for n, _, _ in failures))
            return 1
        time.sleep(a.interval)


if __name__ == "__main__":
    sys.exit(main())

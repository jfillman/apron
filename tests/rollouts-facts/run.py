#!/usr/bin/env python3
"""The release facts Argo Rollouts sends, on 1.9.1 and then 1.9.3, on one kind cluster.

Hangar's notifications ConfigMap (rendered by Apron for a cluster that is not the control plane) tells the controller to
POST a fact to glidepath-relay at each phase of a release. This test installs the rendered controller and ConfigMap with a
recorder in the relay's place, runs four releases, upgrades the controller in place, runs them again, and compares:

  success   setWeight 50, a 5 s pause, setWeight 100
  pause     a pause with no end, promoted by hand
  abort     aborted by hand at its pause
  failure   an AnalysisRun that fails, so the controller aborts by itself

Then two more releases, with the controller's pod deleted while both are under way:

  restart-paused       at its 60 s pause
  restart-progressing  while its first new pod waits out minReadySeconds

Each expected fact must arrive for its release and phase and no other, and both versions must send the same facts, with the
same bodies once the Rollout's uid, pod hashes and version prefix are masked. The controller now and then sends a fact twice
within milliseconds (2 of the first 11 runs on 1.9.1), and glidepath-relay ignores the second one
(TestTheSameFactTwiceChangesNothing), so up to MAX_REPEATS identical repeats per version are accepted.

What it does not show:
- The heartbeat. It goes out once per 15 minutes and the first deploy uses it up, so none is due in the measured releases;
  the test only refuses more than two. A live cluster has to show it (RO-4).
- The rendered ConfigMap untouched: the relay's address is replaced by the recorder's, and the trigger's name is added to
  the URL (for_recorder).
- The relay itself, its token, and the ExternalSecret that holds it.

GitHub Actions only (.github/workflows/rollouts-facts.yaml): it needs a cluster it may break. KUBECONFIG names it.
"""
import argparse
import collections
import itertools
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import urllib.request

import yaml

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent.parent
COMPONENT = "10-crds-operators/argo-rollouts"
MANIFEST = {"v1.9.1": "install.yaml", "v1.9.3": "v1.9.3/install.yaml"}
UPSTREAM = "https://github.com/argoproj/argo-rollouts/releases/download/{}/install.yaml"
CLUSTER = "facts-test"
NS = "facts"
CTRL = "argo-rollouts"
PYTHON = "python:3.13-alpine@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e"
PAUSE = "registry.k8s.io/pause:3.10@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a"

# What each release must send, whatever the version: (trigger, abort) -> times. The heartbeat is judged apart.
ONCE = {
    "success": {("fact-progressing", False): 1, ("fact-paused", False): 1, ("fact-healthy", False): 1},
    "pause": {("fact-progressing", False): 1, ("fact-paused", False): 1, ("fact-healthy", False): 1},
    "abort": {("fact-progressing", False): 1, ("fact-paused", False): 1, ("fact-degraded", True): 1},
    "failure": {("fact-progressing", False): 1, ("fact-degraded", True): 1},
    "restart-paused": {("fact-progressing", False): 1, ("fact-paused", False): 1, ("fact-healthy", False): 1},
    "restart-progressing": {("fact-progressing", False): 1, ("fact-healthy", False): 1},
}
RESTARTS = ("restart-paused", "restart-progressing")
CASES = tuple(c for c in ONCE if c not in RESTARTS)
MAX_REPEATS = 2  # of 11 facts per version, and of 5 with the restart; a systematic doubling is far above it
COMPLETION = {"success": "Promoted", "pause": "Promoted", "abort": "Aborted", "failure": "Aborted"}
problems = []


def bad(msg):
    problems.append(msg)
    print(f"  FAIL {msg}", flush=True)


def ok(msg):
    print(f"  ok   {msg}", flush=True)


def kubectl(*args, stdin=None, check=True):
    p = subprocess.run(["kubectl", "--request-timeout=60s", *args], input=stdin, capture_output=True, text=True)
    if check and p.returncode:
        raise SystemExit(f"kubectl {' '.join(args)}: {p.stderr.strip()}")
    return p.stdout


def apply(docs, *args):
    kubectl("apply", *args, "-f", "-", stdin=yaml.safe_dump_all(docs, sort_keys=False))


def render(version, out):
    """Apron's render. A version that is not vendored yet gets the default's ConfigMap and the upstream manifest, without
    its empty notification Secret: Apron leaves that out too, because it would overwrite the relay's token."""
    if version not in MANIFEST:
        component = render("v1.9.1", out)
        with urllib.request.urlopen(UPSTREAM.format(version), timeout=60) as r:
            docs = [d for d in yaml.safe_load_all(r.read()) if d and d["metadata"]["name"] != "argo-rollouts-notification-secret"]
        (component / "upstream.yaml").write_text(yaml.safe_dump_all(docs))
        return component
    out.mkdir(parents=True)
    cmd = [sys.executable, "hack/new_cluster.py", "--profile", "prod", "--name", CLUSTER, "--runtime", "kind",
           "--repo-url", f"https://github.com/acme/gitops-{CLUSTER}", "--scm-owner", "acme", "--tower-cluster", "tower",
           "--set", "clearance.productDomain=clearance.hangar.io", "--set", "fleet.hub=tower",
           "--set", "fleet.repoURL=https://github.com/acme/gitops-tower", "--set", f"components.argoRollouts.version={version}"]
    (out / "cluster.yaml").write_text(subprocess.run(cmd, cwd=ROOT, check=True, capture_output=True, text=True).stdout)
    p = subprocess.run([sys.executable, "hack/render.py", "--cluster", out / "cluster.yaml", "--out", out], cwd=ROOT,
                       capture_output=True, text=True)
    if p.returncode:
        raise SystemExit(f"render {version}: {p.stdout[-2000:]}{p.stderr[-2000:]}")
    return out / COMPONENT


def for_recorder(path, broken=None):
    """Hangar's ConfigMap with two changes: the relay's address, and the trigger's name in the URL's query.

    A heartbeat's body is the same as a phase fact's, so without the name the two cannot be told apart. Conditions, oncePer
    keys, bodies and subscriptions stay as rendered.
    """
    cm = yaml.safe_load(path.read_text())
    data = cm["data"]
    data["service.webhook.glidepath-relay"], n = re.subn(
        r"(?m)^url: .*$", f"url: http://recorder.{CTRL}.svc:8080", data["service.webhook.glidepath-relay"])
    fact = data["template.fact"]
    names = [k.removeprefix("trigger.") for k in data if k.startswith("trigger.")]
    if n != 1 or fact.count(f"path: /facts/{CLUSTER}") != 1 or len(names) != 5:
        raise SystemExit(f"the rendered ConfigMap is not the one this test knows: url {n}, triggers {names}")
    for name in names:
        send = data[f"trigger.{name}"]
        if send.count("send: [fact]") != 1:
            raise SystemExit(f"trigger {name} does not send the fact template once")
        data[f"trigger.{name}"] = send.replace("send: [fact]", f"send: [{name}]")
        data[f"template.{name}"] = fact.replace(f"path: /facts/{CLUSTER}", f"path: /facts/{CLUSTER}?trigger={name}")
    if broken:
        subs = yaml.safe_load(data["subscriptions"])
        for sub in subs:
            if broken == "missing":  # nobody gets fact-paused
                sub["triggers"].remove("fact-paused")
            else:  # every fact goes out twice, to two recipients of the one relay
                sub["recipients"].append(sub["recipients"][0] + "again")
        data["subscriptions"] = yaml.safe_dump(subs)
    return cm


def install(version, component, broken=None):
    print(f"== install {version}", flush=True)
    kubectl("apply", "--server-side", "--force-conflicts", "-n", CTRL, "-f", str(component / MANIFEST.get(version, "upstream.yaml")))
    apply([for_recorder(component / "notifications-configmap.yaml", broken)], "-n", CTRL)
    kubectl("-n", CTRL, "rollout", "restart", "deploy/argo-rollouts")
    kubectl("-n", CTRL, "rollout", "status", "deploy/argo-rollouts", "--timeout=50s", check=False)
    wait(f"{version} controller", 240, lambda: controller_ready(version))


def controller_pod():
    pods = json.loads(kubectl("-n", CTRL, "get", "pods", "-l", "app.kubernetes.io/name=argo-rollouts", "-o", "json"))["items"]
    return next((p["metadata"]["name"] for p in pods if not p["metadata"].get("deletionTimestamp")), None)


def controller_ready(version):
    pods = [p for p in json.loads(kubectl("-n", CTRL, "get", "pods", "-l", "app.kubernetes.io/name=argo-rollouts", "-o", "json"))["items"]
            if not p["metadata"].get("deletionTimestamp")]
    return (len(pods) == 1 and f"argo-rollouts:{version}" in pods[0]["spec"]["containers"][0]["image"]
            and all(c["ready"] for c in pods[0]["status"].get("containerStatuses", [{"ready": False}])))


def wait(what, seconds, fn):
    end = time.time() + seconds
    while time.time() < end:
        value = fn()
        if value:
            return value
        time.sleep(1)
    print(kubectl("-n", NS, "get", "rollouts,analysisruns,pods", "-o", "wide", check=False))
    print(kubectl("-n", CTRL, "logs", "deploy/argo-rollouts", "--tail=60", check=False))
    raise SystemExit(f"timed out after {seconds}s: {what}")


def support():
    kubectl("create", "namespace", CTRL, check=False)
    kubectl("create", "namespace", NS, check=False)
    labels = {"app": "recorder"}
    apply([
        {"apiVersion": "v1", "kind": "Secret", "metadata": {"name": "argo-rollouts-notification-secret", "namespace": CTRL},
         "stringData": {"relay-token": "facts-test"}},
        {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "recorder", "namespace": CTRL},
         "data": {"recorder.py": (HERE / "recorder.py").read_text()}},
        {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "recorder", "namespace": CTRL},
         "spec": {"selector": labels, "ports": [{"port": 8080}]}},
        {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "recorder", "namespace": CTRL, "labels": labels},
         "spec": {"containers": [{"name": "recorder", "image": PYTHON, "command": ["python3", "/app/recorder.py"],
                                  "readinessProbe": {"tcpSocket": {"port": 8080}},
                                  "volumeMounts": [{"name": "app", "mountPath": "/app"}]}],
                  "volumes": [{"name": "app", "configMap": {"name": "recorder"}}]}},
    ])
    kubectl("-n", CTRL, "wait", "--for=condition=Ready", "pod/recorder", "--timeout=50s", check=False)
    wait("the recorder", 120, lambda: "True" in kubectl(
        "-n", CTRL, "get", "pod", "recorder", "-o", 'jsonpath={.status.conditions[?(@.type=="Ready")].status}'))


STEPS = {
    "success": [{"setWeight": 50}, {"pause": {"duration": "5s"}}, {"setWeight": 100}],
    "pause": [{"setWeight": 50}, {"pause": {}}, {"setWeight": 100}],
    "abort": [{"setWeight": 50}, {"pause": {}}, {"setWeight": 100}],
    "failure": [{"setWeight": 50}, {"analysis": {"templates": [{"templateName": "always-fails"}]}}, {"setWeight": 100}],
    "restart-paused": [{"setWeight": 50}, {"pause": {"duration": "60s"}}, {"setWeight": 100}],
    "restart-progressing": [{"setWeight": 50}, {"setWeight": 100}],
}
FAILS = {
    "apiVersion": "argoproj.io/v1alpha1", "kind": "AnalysisTemplate", "metadata": {"name": "always-fails", "namespace": NS},
    "spec": {"metrics": [{"name": "exit-1", "provider": {"job": {"spec": {"backoffLimit": 0, "template": {"spec": {
        "restartPolicy": "Never", "containers": [{"name": "exit-1", "image": PYTHON, "command": ["false"]}]}}}}}}]},
}


def rollout(case, release):
    """The Rollout as Airframe labels a tracked one: the label the subscription selects, and the release-id."""
    return {
        "apiVersion": "argoproj.io/v1alpha1", "kind": "Rollout",
        "metadata": {"name": case, "namespace": NS, "labels": {"hangar.io/release-tracked": "true"},
                     "annotations": {"hangar.io/release-id": release, "hangar.io/app-namespace": NS}},
        "spec": {"replicas": 2, "minReadySeconds": 40 if case == "restart-progressing" else 0, "selector": {"matchLabels": {"app": case}},
                 "template": {"metadata": {"labels": {"app": case}, "annotations": {"release": release}},
                              "spec": {"terminationGracePeriodSeconds": 0, "containers": [{"name": "app", "image": PAUSE}]}},
                 "strategy": {"canary": {"steps": STEPS[case]}}},
    }


def status(case):
    d = json.loads(kubectl("-n", NS, "get", "rollout", case, "-o", "json"))
    st = d.get("status", {})
    return st if st.get("observedGeneration") == str(d["metadata"]["generation"]) else {}


def patch_status(case, patch):
    kubectl("-n", NS, "patch", "rollout", case, "--subresource=status", "--type=merge", "-p", json.dumps({"status": patch}))


def facts():
    out = []
    for line in kubectl("-n", CTRL, "logs", "pod/recorder", "--tail=-1").splitlines():
        if line.startswith("{"):
            out.append(json.loads(line))
    return out


def masked(body, version):
    """The body as text, without what differs between any two releases: uid, pod hash, the version in the release-id."""
    text = json.dumps(body, sort_keys=True).replace(version, "VERSION")
    for value, name in ((body["uid"], "UID"), (body["status"]["currentPodHash"], "HASH")):
        if value:
            text = text.replace(value, name)
    return text


def same_bodies(first, v, a, b):
    for case in a:
        pairs = list(itertools.zip_longest(a.get(case, []), b.get(case, [])))
        differ = [(x, y) for x, y in pairs if x != y]
        for x, y in differ:
            print(f"       {first}: {x}\n       {v}: {y}")
        (bad if differ or not pairs else ok)(f"{case}: {len(pairs) - len(differ)} of {len(pairs)} bodies are the same on {first} and {v}")


def explain(case):
    """What the controller logged about the case's notifications, to tell a second send from a second delivery."""
    for line in kubectl("-n", CTRL, "logs", "deploy/argo-rollouts", "--timestamps", "--tail=-1").splitlines():
        if f"{NS}/{case}" in line and re.search(r"Sending notification|Failed to|Patch|conflict", line):
            print("       " + line[:330], flush=True)


def wrong(counts, case):
    """True unless every expected fact of the case arrived and no other did. How often is repeats()' business."""
    return set(counts.get(case, {})) != set(ONCE[case])


def repeats(counts):
    return sum(n - 1 for got in counts.values() for n in got.values())


def selftest():
    """The judge must refuse the expected facts with any one of them missing, with an unknown one, or with all of them doubled."""
    for case, got in ONCE.items():
        for key in got:
            if not wrong({case: {k: n for k, n in got.items() if k != key}}, case):
                bad(f"the judge accepts {case} without {key[0]}")
        if not wrong({case: {**got, ("fact-unknown", False): 1}}, case):
            bad(f"the judge accepts {case} with a fact it does not expect")
    if repeats(ONCE) or min(repeats({c: {k: 2 for k in ONCE[c]} for c in g}) for g in (CASES, RESTARTS)) <= MAX_REPEATS:
        bad("the judge accepts every fact twice")


def restart_mid_release(version):
    """Deletes the controller's pod while one release is at its pause and one waits for a new pod, and lets both finish."""
    print(f"== the controller restarts in the middle of two releases on {version}", flush=True)
    apply([rollout(c, f"{version}-{c}-1") for c in RESTARTS])
    wait("restart-paused Paused", 60, lambda: status("restart-paused").get("phase") == "Paused")
    wait("restart-progressing has a new pod", 30, lambda: status("restart-progressing").get("updatedReplicas"))
    time.sleep(3)  # the facts for these phases go out before the controller goes
    old = controller_pod()
    start = time.time()
    kubectl("-n", CTRL, "delete", "pod", old, "--wait=true", "--timeout=50s")
    gone = time.time() - start
    # The restart proves nothing unless both releases were still under way when the old controller was gone.
    phases = [status(c).get("phase") for c in RESTARTS]
    (ok if phases == ["Paused", "Progressing"] else bad)(f"{version} releases under way after the old controller stopped: {phases}")
    wait(f"{version} new controller", 120, lambda: controller_ready(version) and controller_pod() != old)
    print(f"       old controller gone after {gone:.0f} s, new one ready after {time.time() - start:.0f} s", flush=True)
    for case in RESTARTS:
        wait(f"{case} Healthy after the restart", 240, lambda c=case: status(c).get("phase") == "Healthy")
        ok(f"{version} {case}: Healthy {time.time() - start:.0f} s after the restart")


def releases(version, broken):
    """Runs the releases. Returns {case: {(trigger, abort)}} and {case: [((trigger, abort), masked body)]}, each fact once."""
    cases = CASES if broken else (*CASES, *RESTARTS)
    print(f"== first deploys on {version}", flush=True)
    kubectl("-n", NS, "delete", "rollouts,analysisruns,jobs", "--all", "--wait=true", "--timeout=50s")
    apply([FAILS, *(rollout(c, f"{version}-{c}-0") for c in cases)])
    for case in cases:
        wait(f"{case} first deploy Healthy", 180, lambda c=case: status(c).get("phase") == "Healthy")
    print(f"== four releases on {version}", flush=True)
    apply([rollout(c, f"{version}-{c}-1") for c in CASES])
    for case in ("pause", "abort"):
        wait(f"{case} Paused", 180, lambda c=case: status(c).get("phase") == "Paused")
    time.sleep(5)  # the pause's fact goes out before the next change
    patch_status("pause", {"pauseConditions": None})
    patch_status("abort", {"abort": True})
    for case in CASES:
        want = "Healthy" if COMPLETION[case] == "Promoted" else "Degraded"
        wait(f"{case} {want}", 240, lambda c=case, w=want: status(c).get("phase") == w)
    if not broken:
        restart_mid_release(version)
    time.sleep(20)  # long enough for a repeat to show
    counts, bodies = {}, {}
    beats = collections.Counter()
    for f in facts():
        release = f["body"].get("annotations", {}).get("hangar.io/release-id", "?")
        for case in cases:
            if release != f"{version}-{case}-1":
                continue
            if f["path"] != f"/facts/{CLUSTER}" or not f["auth"]:
                bad(f"{release}: a fact went to {f['path']} with a wrong token or path")
            if f["trigger"] == "fact-heartbeat":
                beats[case] += 1
                continue
            key = (f["trigger"], bool(f["body"]["status"]["abort"]))
            counts.setdefault(case, collections.Counter())[key] += 1
            bodies.setdefault(case, []).append((key, masked(f["body"], version)))
    counts = {c: dict(v) for c, v in counts.items()}
    for case in cases:
        got = counts.get(case, {})
        text = ", ".join(f"{t}{' (abort)' if a else ''} x{n}" for (t, a), n in sorted(got.items())) or "none"
        (bad if wrong(counts, case) else ok)(f"{version} {case}: {text}")
        if wrong(counts, case) or any(n > 1 for n in got.values()):
            explain(case)
        for key in got:
            if len({text for k, text in bodies[case] if k == key}) > 1:
                bad(f"{version} {case}: {key[0]} arrived with different bodies")
        # One per 15 minutes; two when the window turned during the release.
        (ok if beats[case] <= 2 else bad)(f"{version} {case}: heartbeat x{beats[case]}")
    for what, group in (("", CASES), (" around the restart", RESTARTS))[:1 if broken else 2]:
        n = repeats({c: counts.get(c, {}) for c in group})
        (ok if n <= MAX_REPEATS else bad)(f"{version} facts sent more than once{what}: {n} (at most {MAX_REPEATS})")
    return {c: set(got) for c, got in counts.items()}, {c: sorted(set(b)) for c, b in bodies.items()}


def durations(version):
    for case, want in COMPLETION.items():
        d = status(case).get("duration") or {}
        if version.startswith("v1.9."):
            (ok if not d else bad)(f"{version} {case}: no status.duration")
            continue
        good = d.get("completionStatus") == want and d.get("rolloutStartedAt") and d.get("finishedAt")
        (ok if good else bad)(f"{version} {case}: status.duration {json.dumps(d)}")
    if not version.startswith("v1.9.") and "completionStatus" not in kubectl("explain", "rollout.status.duration", check=False):
        bad("kubectl explain does not show rollout.status.duration")


def counters(version):
    """Not judged: shows whether the controller's own counters could replace the recorder on a live cluster."""
    raw = kubectl("get", "--raw", f"/api/v1/namespaces/{CTRL}/services/argo-rollouts-metrics:8090/proxy/metrics", check=False)
    lines = [x for x in raw.splitlines() if re.match(r"notification_send_(success|error|count)", x)]
    print(f"== {version}: the controller's notification counters\n" + ("\n".join(lines) or "none"))
    notes = json.loads(kubectl("-n", NS, "get", "rollout", "pause", "-o", "json"))["metadata"]["annotations"]
    print("notified annotation on pause:", notes.get("notified.notifications.argoproj.io", "none"), flush=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("versions", nargs="*", default=["v1.9.1", "v1.9.3"])
    ap.add_argument("--break", dest="broken", choices=["missing", "doubled"],
                    help="break the ConfigMap on purpose; the test must then fail (the workflow's negative jobs)")
    args = ap.parse_args()
    selftest()
    results, bodies = {}, {}
    with tempfile.TemporaryDirectory() as tmp:
        rendered = {v: render(v, pathlib.Path(tmp) / v) for v in args.versions}
        support()
        for v in args.versions:
            install(v, rendered[v], args.broken)
            results[v], bodies[v] = releases(v, args.broken)
            durations(v)
            counters(v)
    first, *rest = args.versions
    for v in rest:
        (ok if results[v] == results[first] else bad)(f"{v} sends the same facts as {first}")
        same_bodies(first, v, bodies[first], bodies[v])
    print(f"== {len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())

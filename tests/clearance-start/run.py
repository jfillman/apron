#!/usr/bin/env python3
"""The pinned Clearance starts with Hangar's own policy bundle, and accepts the observer rules Apron renders.

A core that refuses a policy bundle does not start, and its chart stops the old pod before it starts the new one, so on a
cluster the refusal is an outage. An observer with a refused rule set does not start either. A release can start to refuse what
the one before accepted (0.78.0 estimates the cost of some CEL rules higher), so this runs before a pin is merged:

  1. render a dev cluster with both collectors on, from this checkout and its versions.yaml;
  2. render the three pinned charts (clearance, clearance-observe-k8s, clearance-observe-aws) with the values in the rendered
     Applications, which also holds those values against the charts' schemas;
  3. core: start the image by its pinned digest with `core --memory`, the bundle files the chart would mount and the policy
     settings it would pass, and wait for the log line `clearance core serving` that lists every bundle;
  4. rules: `clearance observe replay` with each rendered rule set and no events. It loads the rules as the collector does and
     exits 1 with the rule's name when it refuses them.

What it does not show:
- The rules with Glidepath's contract. Nothing answers the bundle's source here, so the core says `policy bundle degraded` and
  serves. By Clearance's upgrade notes the rules are checked all the same.
- Anything else a core reads at start: the database, the ledger and its witnesses, sign-in, the directory.
- A cluster's own values. The cluster rendered here has made-up names. Its rules are the live ones but for the names in them.

  python3 tests/clearance-start/run.py                 # all of it
  python3 tests/clearance-start/run.py --break bundle  # adds a rule over the cost limit: must fail and name it (or: rules)

GitHub Actions only (.github/workflows/clearance-start.yaml): it needs docker, helm and the network, and no credentials. The
offline tests of how it judges are tests/clearance-start/test_run.py.
"""
import argparse
import json
import os
import pathlib
import queue
import re
import subprocess
import sys
import tempfile
import threading
import time
import uuid

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
SERVING = "clearance core serving"
# The bundle every Hangar core loads (templates/55-clearance/clearance-config/bundle-hangar.yaml).
BUNDLE = "hangar"
# The core retries a bundle's source for 10 s before it goes on without it. The image is pulled before this starts.
START_TIMEOUT = 120
REPLAY_TIMEOUT = 60
# What the core reads its policy from (Clearance's internal/bundles), and the product domain it does not start without.
CORE_ENV = re.compile(r"CLEARANCE_(PRODUCT_DOMAIN|BUNDLES|BUNDLE_SOURCES|BUNDLE_SOURCE_WAIT|ENV_[A-Z_]+)")
# Six nested passes over ten items: at least a million steps, over the limit of a decision rule (100,000) and of an observer
# rule (10,000) however the library counts.
TOO_COSTLY = "true"
for _v in "fedcba":
    TOO_COSTLY = f"[0, 1, 2, 3, 4, 5, 6, 7, 8, 9].all({_v}, {TOO_COSTLY if TOO_COSTLY != 'true' else 'a + b + c + d + e + f >= 0'})"

CLUSTER = ["--profile", "dev", "--name", "start-check", "--runtime", "kiac", "--tower-cluster", "start-check-prod"]
SETTINGS = [
    "clearance.productDomain=clearance.hangar.io",  # another one needs a migration step for observe-k8s, which Apron does not pass
    "autopilot.gateway.implementation=python",  # the Go gateway needs settings of its own; the bundle is the same
    "clearance.observe.enabled=true",
    "clearance.observe.protectedNamespaces=[app-a-prod]",
    "clearance.observe.kubeletNodes=[node-a]",
    "clearance.observe.serviceIP=10.96.200.50",
    "clearance.observeAWS.enabled=true",
    "clearance.observeAWS.account=111122223333",
    "clearance.observeAWS.queueURL=https://sqs.us-east-1.amazonaws.com/111122223333/observe",
    "clearance.observeAWS.roleARN=arn:aws:iam::111122223333:role/observe",
    "clearance.observeAWS.applyRoles=[deployer]",
    "clearance.observeAWS.governedAccounts=[444455556666]",
    "clearance.extraAuditors=[clearance-system/clearance-observe-aws]",
]
CORE_APP = "55-clearance/clearance/application.yaml"
BUNDLES_DIR = "55-clearance/clearance-config"
OBSERVERS = ("57-clearance-observe/application.yaml", "58-clearance-observe-aws/application.yaml")
# No network, no rights and nothing to write to: the checks read files and answer.
CONFINED = ["--network", "none", "--read-only", "--cap-drop", "ALL", "--security-opt", "no-new-privileges"]


class Failed(Exception):
    """A check that did not pass; the message says what was seen."""


def run(cmd, **kw):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, **kw)
    if r.returncode != 0:
        raise Failed(f"{' '.join(str(c) for c in cmd[:3])} exits {r.returncode}:\n{r.stdout}{r.stderr}")
    return r.stdout


# ---- what a cluster would run ------------------------------------------------------------------------------------------

def render(out):
    """Render the cluster into out."""
    pins = yaml.safe_load((ROOT / "versions.yaml").read_text())["versions"]["clearance"]
    owner = pins["waitImage"].split("/")[1]  # the charts and images are read from the owner the pins name
    sets = [a for s in SETTINGS for a in ("--set", s)]
    cluster = run([sys.executable, ROOT / "hack/new_cluster.py", *CLUSTER, "--repo-url", f"https://github.com/{owner}/start-check",
                   "--scm-owner", owner, *sets])
    (out / "cluster.yaml").write_text(cluster)
    # The render compares Glidepath's task lists with the pinned Glidepath, over the network: not this check's subject.
    env = dict(os.environ, APRON_GLIDEPATH_CHECK="off")
    run([sys.executable, ROOT / "hack/render.py", "--cluster", out / "cluster.yaml"], env=env)
    return pins


def chart(app_file, tmp):
    """The objects of the chart a rendered Application names, with its values."""
    app = yaml.safe_load(app_file.read_text())
    src = app["spec"]["source"]
    values = tmp / f"{src['chart']}-values.yaml"
    values.write_text(yaml.safe_dump(src["helm"]["valuesObject"]))
    docs = run(["helm", "template", src["helm"]["releaseName"], f"oci://{src['repoURL']}/{src['chart']}", "--version",
                src["targetRevision"], "--namespace", app["spec"]["destination"]["namespace"], "--values", values])
    return [d for d in yaml.safe_load_all(docs) if d]


def core_run(docs, configmaps, want_digest):
    """(image, env, {path in the container: file text}) of the core container, from the rendered chart and ConfigMaps."""
    found = [(d["spec"]["template"]["spec"], c) for d in docs if d["kind"] in ("Deployment", "StatefulSet")
             for c in d["spec"]["template"]["spec"]["containers"] if c.get("args") == ["core"]]
    if len(found) != 1:
        raise Failed(f"the clearance chart renders {len(found)} containers with args [core], want 1")
    pod, core = found[0]
    if not core["image"].endswith(f"@{want_digest}"):
        raise Failed(f"the core's image is {core['image']}, not the pinned {want_digest}")
    env = {e["name"]: e["value"] for e in core["env"] if CORE_ENV.fullmatch(e["name"]) and "value" in e}
    volumes = {v["name"]: v for v in pod["volumes"]}
    files = {}
    for path in filter(None, env.get("CLEARANCE_BUNDLES", "").split(",")):
        folder, _, key = path.rpartition("/")
        mount = next((m for m in core["volumeMounts"] if m["mountPath"] == folder), None)
        name = volumes[mount["name"]].get("configMap", {}).get("name") if mount else None
        if name not in configmaps or key not in configmaps[name]:
            raise Failed(f"CLEARANCE_BUNDLES names {path}, which no rendered ConfigMap holds")
        files[path] = configmaps[name][key]
    return core["image"], env, files


def rule_sets(docs):
    """{ConfigMap name: rule set text} of an observer chart."""
    out = {d["metadata"]["name"]: text for d in docs if d["kind"] == "ConfigMap" for text in (d.get("data") or {}).values()
           if "schema: clearance.observe-rules/" in text}
    if len(out) != 1:
        raise Failed(f"an observer chart renders {len(out)} rule sets, want 1")
    return out


# ---- the deliberate faults ---------------------------------------------------------------------------------------------

def break_bundle(text):
    b = json.loads(text)
    b["rules"].append({"id": "EX001", "name": "over-the-cost-limit", "expr": TOO_COSTLY, "message": "a deliberate fault",
                       "hint": "tests/clearance-start/run.py --break bundle", "order": 9999})
    return json.dumps(b)


def break_rules(text):
    r = yaml.safe_load(text)
    noise = next((n for n in r.get("noise") or [] if n["shape"].get("when")), None)
    if noise is None:
        return text  # the AWS rule set has no such rule; the other one is broken
    noise["name"], noise["shape"]["when"] = "ex001-over-the-cost-limit", TOO_COSTLY
    return yaml.safe_dump(r)


# ---- the checks --------------------------------------------------------------------------------------------------------

def mount_args(files, tmp):
    """docker arguments that mount each file read-only, readable by the image's own user."""
    args = []
    for i, (path, text) in enumerate(files.items()):
        f = tmp / f"mount-{uuid.uuid4().hex[:8]}-{i}"
        f.write_text(text)
        f.chmod(0o644)
        args += ["--volume", f"{f}:{path}:ro"]
    return args


def serving_bundles(line):
    """The bundles a `clearance core serving` line lists, or None for any other line."""
    try:
        d = json.loads(line)
    except ValueError:
        return None
    if not isinstance(d, dict) or d.get("msg") != SERVING:
        return None
    return d.get("bundles") or []


def check_core(image, env, files, tmp, timeout=START_TIMEOUT):
    """Start the core and return its serving line. Failed, with the core's output, if it ends, lacks a bundle or is late."""
    want = [json.loads(t)["name"] for t in files.values()]
    if BUNDLE not in want:
        raise Failed(f"the core is not given the bundle {BUNDLE}, only {want}")
    name = f"clearance-start-{uuid.uuid4().hex[:8]}"
    cmd = ["docker", "run", "--name", name, *CONFINED, *mount_args(files, tmp)]
    for k, v in sorted(env.items()):
        cmd += ["--env", f"{k}={v}"]
    p = subprocess.Popen([*cmd, image, "core", "--memory"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    lines, seen = queue.Queue(), []

    def read():
        for line in p.stdout:
            lines.put(line.rstrip("\n"))
        lines.put(None)

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    deadline = time.monotonic() + timeout
    try:
        while True:
            try:
                line = lines.get(timeout=max(0.0, deadline - time.monotonic()))
            except queue.Empty:
                raise Failed(f"no `{SERVING}` within {timeout} s; its output:\n" + "\n".join(seen)) from None
            if line is None:
                raise Failed(f"the core ended with exit code {p.wait()} before `{SERVING}`; its output:\n" + "\n".join(seen))
            seen.append(line)
            got = serving_bundles(line)
            if got is None:
                continue
            missing = [w for w in want if w not in got]
            if missing:
                raise Failed(f"the core serves without {missing} (it lists {got}); its output:\n" + "\n".join(seen))
            return line
    finally:
        subprocess.run(["docker", "rm", "--force", name], capture_output=True)
        try:
            p.wait(timeout=30)
        except subprocess.TimeoutExpired:
            p.kill()
        reader.join(timeout=5)
        p.stdout.close()


def check_rules(image, text, tmp, timeout=REPLAY_TIMEOUT):
    """Load a rule set with `clearance observe replay` and return its summary line."""
    r = yaml.safe_load(text)
    files = mount_args({"/in/rules.yaml": text, "/in/events.jsonl": ""}, tmp)
    name = f"clearance-replay-{uuid.uuid4().hex[:8]}"
    cmd = ["docker", "run", "--rm", "--name", name, *CONFINED, *files, image, "observe", "replay", "--rules", "/in/rules.yaml",
           "--summary", "/in/events.jsonl"]
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        subprocess.run(["docker", "rm", "--force", name], capture_output=True)
        raise Failed(f"`observe replay` did not end within {timeout} s") from None
    out = p.stdout + p.stderr
    if p.returncode != 0:
        raise Failed(f"`observe replay` refuses the rule set (exit code {p.returncode}); its output:\n{out}")
    # The name and version show that these rules were loaded and not the program's default set.
    if not p.stdout.startswith(f"rule set {r['name']}@{r['version']} "):
        raise Failed(f"`observe replay` did not load {r['name']}@{r['version']}; its output:\n{out}")
    return p.stdout.splitlines()[0]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--break", dest="fault", choices=["bundle", "rules"], help="put a rule over the cost limit in: must fail")
    a = ap.parse_args(argv)
    failed = 0
    with tempfile.TemporaryDirectory() as d:
        tmp = pathlib.Path(d)
        tmp.chmod(0o755)
        cluster = tmp / "cluster"
        cluster.mkdir()
        try:
            pins = render(cluster)
            configmaps = {c["metadata"]["name"]: c["data"] for f in sorted((cluster / BUNDLES_DIR).glob("bundle-*.yaml"))
                          for c in yaml.safe_load_all(f.read_text()) if c}
            image, env, files = core_run(chart(cluster / CORE_APP, tmp), configmaps, pins["imageDigest"])
            rules = {}
            for app in OBSERVERS:
                rules.update(rule_sets(chart(cluster / app, tmp)))
            run(["docker", "pull", "--quiet", image])
        except Failed as e:
            print(f"FAIL setup: {e}")
            return 1
        if a.fault == "bundle":
            files = {p: break_bundle(t) for p, t in files.items()}
        if a.fault == "rules":
            rules = {n: break_rules(t) for n, t in rules.items()}
        print(f"clearance {pins['chart']}: {image}")
        checks = [("core", lambda: check_core(image, env, files, tmp))]
        checks += [(f"rules {n}", lambda t=t: check_rules(image, t, tmp)) for n, t in rules.items()]
        for label, check in checks:
            try:
                print(f"ok   {label}: {check()}")
            except Failed as e:
                failed += 1
                print(f"FAIL {label}: {e}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

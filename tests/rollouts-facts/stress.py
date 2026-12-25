#!/usr/bin/env python3
"""TEMPORARY: how often does a Rollout get stuck on "stale cache" (argo-rollouts#5316), and does the cause fit?

  stress.py VERSION off|normal|doubled ROUNDS [churn|heal]

`heal` is churn until the first stuck Rollout, which is then left alone for up to 40 minutes: does the heartbeat free it?

Each round releases 20 Rollouts at once. With `churn` nothing is released after the first round: a round scales every
Rollout (2 to 3 replicas and back) or deletes one of its pods, the ordinary status changes outside a release. A watch records every version of every Rollout, so a stuck one shows the order in
which the controller's status patch and the notification's annotation patch reached the API server.
"""
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

import run
from run import CTRL, NS, kubectl

N = 20
NOTIFIED = "notified.notifications.argoproj.io"
UPSTREAM = "https://github.com/argoproj/argo-rollouts/releases/download/{}/install.yaml"
history = {}


def ro(i, rnd, tracked):
    d = run.rollout("success", f"s-{i}-{rnd}")
    name = f"s{i}"
    d["metadata"]["name"] = name
    if not tracked:
        del d["metadata"]["labels"]
    d["spec"]["selector"] = {"matchLabels": {"app": name}}
    d["spec"]["template"]["metadata"]["labels"] = {"app": name}
    d["spec"]["strategy"] = {"canary": {"steps": [{"setWeight": 50}, {"pause": {"duration": "1s"}}, {"setWeight": 100}]}}
    return d


def watch():
    """Every version the API server serves: its resourceVersion and what changed since the one before."""
    last = {}
    while True:
        p = subprocess.Popen(["kubectl", "-n", NS, "get", "rollouts", "-w", "-o", "json"], stdout=subprocess.PIPE, text=True)
        dec, buf = json.JSONDecoder(), ""
        for line in p.stdout:
            buf += line
            if line != "}\n":
                continue
            d, _ = dec.raw_decode(buf)
            buf = ""
            name, notes = d["metadata"]["name"], dict(d["metadata"].get("annotations", {}))
            now = {"notified": notes.pop(NOTIFIED, None), "annotations": notes, "spec": d["spec"], "status": d.get("status")}
            old = last.get(name, {})
            what = [k for k in now if now[k] != old.get(k)]
            last[name] = now
            history.setdefault(name, []).append((d["metadata"]["resourceVersion"], "+".join(what) or "nothing", (now["status"] or {}).get("phase")))
        time.sleep(1)


def unfinished():
    out = {}
    for d in json.loads(kubectl("-n", NS, "get", "rollouts", "-o", "json"))["items"]:
        st = d.get("status", {})
        if st.get("phase") != "Healthy" or st.get("observedGeneration") != str(d["metadata"]["generation"]):
            out[d["metadata"]["name"]] = d
    return out


def looping():
    """Rollouts the controller only requeues, whatever their status says."""
    log = kubectl("-n", CTRL, "logs", "deploy/argo-rollouts", "--since=5s")
    seen = re.findall(rf'stale cache.*?{NS}/(s\d+)\\"', log)
    return {n for n in set(seen) if seen.count(n) >= 40}


def stale_lines(name, since):
    log = kubectl("-n", CTRL, "logs", "deploy/argo-rollouts", f"--since={since}s")
    return sum(1 for x in log.splitlines() if "stale cache" in x and f'{NS}/{name}\\"' in x)


def show(rnd, name, d, lines):
    print(f"round {rnd}: {name} STUCK, {lines} stale-cache lines in 20 s, resourceVersion in the API {d['metadata']['resourceVersion']}")
    print("    last versions in the API:", history.get(name, [])[-6:])
    log = kubectl("-n", CTRL, "logs", "deploy/argo-rollouts", "--since=100s", "--timestamps")
    mine = [x for x in log.splitlines() if re.search(rf"(rollout={name}$|rollout={name} |{NS}/{name}\b)", x)]
    worked = [i for i, x in enumerate(mine) if re.search("Started syncing|Patched|Sending notification|Reconciliation completed", x)]
    onset = worked[-1] if worked else 0
    print("\n".join("    " + x[:420] for x in mine[max(0, onset - 25):onset + 3]))
    # Any write to the Rollout should bring the event the controller waits for.
    kubectl("-n", NS, "annotate", "rollout", name, f"facts-test/nudge={rnd}", "--overwrite")
    t = time.time()
    while name in unfinished() and time.time() - t < 40:
        time.sleep(1)
    print(f"    after an annotation: {'still stuck' if name in unfinished() else f'Healthy in {time.time() - t:.0f} s'}", flush=True)


def churn(rnd, tracked):
    names = [f"s{i}" for i in range(N)]
    if rnd % 2:
        pods = json.loads(kubectl("-n", NS, "get", "pods", "-o", "json"))["items"]
        first = {}
        for p in pods:
            if not p["metadata"].get("deletionTimestamp"):
                first.setdefault(p["metadata"]["labels"]["app"], p["metadata"]["name"])
        kubectl("-n", NS, "delete", "pod", "--wait=false", *(first[n] for n in names if n in first))
        return
    replicas = 3 if rnd % 4 else 2
    apply = [ro(i, 0, tracked) for i in range(N)]
    for d in apply:
        d["spec"]["replicas"] = replicas
    run.apply(apply)


def main():
    version, notify, rounds = sys.argv[1], sys.argv[2], int(sys.argv[3])
    churning, heal = sys.argv[4:] in (["churn"], ["heal"]), sys.argv[4:] == ["heal"]
    broken = "doubled" if notify == "doubled" else None
    with tempfile.TemporaryDirectory() as tmp:
        comp = run.render("v1.11.0" if version not in run.MANIFEST else version, pathlib.Path(tmp) / version)
        run.support()
        if version not in run.MANIFEST:
            run.MANIFEST[version] = "upstream.yaml"
            with urllib.request.urlopen(UPSTREAM.format(version), timeout=60) as r:
                (comp / "upstream.yaml").write_bytes(r.read())
        run.install(version, comp, broken)
    threading.Thread(target=watch, daemon=True).start()
    stuck = slow = 0
    began = time.time()
    for rnd in range(rounds):
        if churning and rnd:
            churn(rnd, notify != "off")
        else:
            run.apply([ro(i, rnd, notify != "off") for i in range(N)])
        time.sleep(2)
        start = time.time()
        left = unfinished()
        while left and time.time() - start < 60:
            time.sleep(1)
            left = unfinished()
        if churning and not left and looping():
            time.sleep(20)
            left = {n: json.loads(kubectl("-n", NS, "get", "rollout", n, "-o", "json")) for n in looping()}
        for name, d in left.items():
            lines = stale_lines(name, 20)
            if lines >= 50 and heal:
                print(f"round {rnd}: {name} STUCK, left alone. Last versions: {history.get(name, [])[-4:]}", flush=True)
                t = time.time()
                while name in looping() and time.time() - t < 2400:
                    time.sleep(5)
                state = "STILL STUCK" if name in looping() else "free again"
                print(f"== HEAL {name}: {state} after {time.time() - t:.0f} s. Versions since: {history.get(name, [])[-8:]}")
                return
            if lines >= 50:
                stuck += 1
                show(rnd, name, d, lines)
            else:
                slow += 1
                print(f"round {rnd}: {name} unfinished after 60 s, only {lines} stale-cache lines in 20 s: {d.get('status', {}).get('message')}")
    sent = len(run.facts())
    print(f"== RESULT {version} {notify}: {rounds * N} {"status changes" if churning else "releases"}, {stuck} stuck, {slow} otherwise slow, {sent} notifications logged, {time.time() - began:.0f} s")


if __name__ == "__main__":
    main()

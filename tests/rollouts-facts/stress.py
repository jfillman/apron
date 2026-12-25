#!/usr/bin/env python3
"""TEMPORARY: how often does a Rollout get stuck on "stale cache" (argo-rollouts#5316), with and without notifications?

  stress.py VERSION on|off MINUTES
"""
import json
import pathlib
import re
import sys
import tempfile
import time

import run
from run import CTRL, NS, kubectl

N = 12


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


def unfinished():
    out = {}
    for d in json.loads(kubectl("-n", NS, "get", "rollouts", "-o", "json"))["items"]:
        st = d.get("status", {})
        if st.get("phase") != "Healthy" or st.get("observedGeneration") != str(d["metadata"]["generation"]):
            out[d["metadata"]["name"]] = d
    return out


def stale_lines(name, since):
    log = kubectl("-n", CTRL, "logs", "deploy/argo-rollouts", f"--since={since}s")
    return sum(1 for x in log.splitlines() if "stale cache" in x and f'{NS}/{name}\\"' in x)


def main():
    version, notify, minutes = sys.argv[1], sys.argv[2] == "on", float(sys.argv[3])
    with tempfile.TemporaryDirectory() as tmp:
        comp = run.render(version, pathlib.Path(tmp) / version)
        run.support()
        run.install(version, comp)
    end, rnd, releases, stuck, slow = time.time() + minutes * 60, 0, 0, 0, 0
    while time.time() < end:
        run.apply([ro(i, rnd, notify) for i in range(N)])
        time.sleep(2)
        start = time.time()
        left = unfinished()
        while left and time.time() - start < 60:
            time.sleep(1)
            left = unfinished()
        releases += N
        for name, d in left.items():
            lines = stale_lines(name, 20)
            if lines < 50:
                slow += 1
                print(f"round {rnd}: {name} unfinished after 60 s, only {lines} stale-cache lines in 20 s: {d['status'].get('message')}")
                continue
            stuck += 1
            print(f"round {rnd}: {name} STUCK, {lines} stale-cache lines in 20 s, resourceVersion {d['metadata']['resourceVersion']}", flush=True)
            log = kubectl("-n", CTRL, "logs", "deploy/argo-rollouts", "--since=100s", "--timestamps")
            mine = [x for x in log.splitlines() if re.search(rf"(rollout={name}$|rollout={name} |{NS}/{name}\b)", x)]
            first = next(i for i, x in enumerate(mine) if "stale cache" in x and all("stale cache" in y for y in mine[i:i + 40]))
            print("\n".join("    " + x[:420] for x in mine[max(0, first - 14):first + 2]))
            # Any write to the Rollout should bring the event the controller waits for.
            kubectl("-n", NS, "annotate", "rollout", name, f"facts-test/nudge={rnd}", "--overwrite")
            t = time.time()
            while name in unfinished() and time.time() - t < 40:
                time.sleep(1)
            print(f"    after an annotation: {'still stuck' if name in unfinished() else f'Healthy in {time.time() - t:.0f} s'}", flush=True)
        rnd += 1
    print(f"== RESULT {version} notifications={sys.argv[2]}: {releases} releases, {stuck} stuck, {slow} otherwise slow")


if __name__ == "__main__":
    main()

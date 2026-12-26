#!/usr/bin/env python3
"""Counts how often an Argo Rollouts version leaves a Rollout stuck on "stale cache" (argo-rollouts#5316).

  stress.py VERSION ROUNDS OUT.json     one part of the count; writes its numbers to OUT.json
  stress.py judge DIR NEW CONTROL MIN   adds up the parts and says whether the version may be used

20 Rollouts with Hangar's notifications run on a kind cluster. Each round scales all of them (2 to 3 replicas and back) or
deletes one pod of each, and waits until they are Healthy. A Rollout counts as stuck when the controller only requeues it
because of a stale cache, whatever its status says: a stuck one can look Healthy. It counts as slow when it isn't Healthy
after about 80 seconds and the log has no such line: another kind of hang, or the same one with a differently worded line.
Either one on the version to judge refuses it. What stays invisible: a Rollout that looks Healthy while the controller
loops on it with a differently worded line. So read the new version's stale cache message before trusting a clean count.
Also a loop that starts more than about 4 seconds into a round, when all 20 are Healthy by then: the next change frees it.

Releases are not counted: in an earlier, less sensitive count v1.11.0 got stuck 8 times in 12,000 of these changes, but only
once in 12,000 releases. The runner changes 20 Rollouts at once, so the rate on a real cluster may differ.

By hand on GitHub Actions only (.github/workflows/rollouts-stress.yaml). It uses run.py's cluster, ConfigMap and recorder.
"""
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import threading
import time

import run
from run import CTRL, NS, kubectl

N = 20
NOTIFIED = "notified.notifications.argoproj.io"
NAMES = [f"s{i}" for i in range(N)]
ENOUGH = 12000  # changes per version: even 8 stuck in 12,000, v1.11.0's lowest count, would show as none only 1 time in 3,000
history = {}


def rollout(name, replicas):
    d = run.rollout("success", name)
    d["metadata"]["name"] = name
    d["spec"].update(replicas=replicas, selector={"matchLabels": {"app": name}})
    d["spec"]["template"]["metadata"]["labels"] = {"app": name}
    return d


def watch():
    """Records every version of every Rollout the API server serves, and what changed since the one before."""
    last, dec = {}, json.JSONDecoder()
    while True:
        p = subprocess.Popen(["kubectl", "-n", NS, "get", "rollouts", "-w", "-o", "json"], stdout=subprocess.PIPE, text=True)
        buf = ""
        for line in p.stdout:
            buf += line
            if line != "}\n":
                continue
            d, _ = dec.raw_decode(buf)
            buf = ""
            meta, notes = d["metadata"], dict(d["metadata"].get("annotations", {}))
            now = {"notified": notes.pop(NOTIFIED, None), "annotations": notes, "spec": d["spec"], "status": d.get("status")}
            old = last.get(meta["name"], {})
            last[meta["name"]] = now
            history.setdefault(meta["name"], []).append((meta["resourceVersion"], "+".join(k for k in now if now[k] != old.get(k))))
        time.sleep(1)


def unfinished():
    out = set()
    for d in json.loads(kubectl("-n", NS, "get", "rollouts", "-o", "json"))["items"]:
        st = d.get("status", {})
        if st.get("phase") != "Healthy" or st.get("observedGeneration") != str(d["metadata"]["generation"]):
            out.add(d["metadata"]["name"])
    return out


def looping(seconds, at_least):
    """The Rollouts the controller requeued for a stale cache at least so many times: about 10 a second when stuck."""
    log = kubectl("-n", CTRL, "logs", "deploy/argo-rollouts", f"--since={seconds}s")
    seen = re.findall(rf'stale cache.*?{NS}/(s\d+)\\"', log)
    return {n for n in set(seen) if seen.count(n) >= at_least}


def change(rnd):
    if rnd % 2 == 0:
        run.apply([rollout(n, 3 if rnd % 4 else 2) for n in NAMES])
        return
    first = {}
    for p in json.loads(kubectl("-n", NS, "get", "pods", "-o", "json"))["items"]:
        if not p["metadata"].get("deletionTimestamp"):
            first.setdefault(p["metadata"]["labels"]["app"], p["metadata"]["name"])
    kubectl("-n", NS, "delete", "pod", "--wait=false", *first.values())


def settle(rnd):
    """Waits for the round to finish. Returns the stuck Rollouts, and those that are only slow."""
    time.sleep(2)
    end = time.time() + 60
    while (left := unfinished()) and time.time() < end:
        time.sleep(1)
    time.sleep(3)
    if not left and not looping(3, 10):  # low on purpose: a loop that has just begun is a suspect, and the 20 s below decide
        return set(), set()
    time.sleep(20)
    stuck, left = looping(20, 50), unfinished()  # before the annotations below free anything
    for name in sorted(stuck):
        print(f"round {rnd}: {name} STUCK; its last versions in the API: {history.get(name, [])[-5:]}")
        kubectl("-n", NS, "annotate", "rollout", name, f"facts-test/nudge={rnd}", "--overwrite")  # any write frees it
    time.sleep(5)
    if still := looping(3, 20):
        raise SystemExit(f"round {rnd}: an annotation did not free {sorted(still)}: this is not the hang this test knows")
    return stuck, left - stuck


def count(version, rounds, out):
    with tempfile.TemporaryDirectory() as tmp:
        component = run.render(version, pathlib.Path(tmp) / version)
        run.support()
        run.install(version, component)
    run.apply([rollout(n, 2) for n in NAMES])
    run.wait("the first deploys", 180, lambda: not unfinished())
    threading.Thread(target=watch, daemon=True).start()
    before, stuck, slow = len(run.facts()), 0, 0
    for rnd in range(1, rounds + 1):
        change(rnd)
        s, w = settle(rnd)
        stuck, slow = stuck + len(s), slow + len(w)
    result = {"version": version, "changes": rounds * N, "stuck": stuck, "slow": slow, "notifications": len(run.facts()) - before}
    print("== RESULT", json.dumps(result))
    pathlib.Path(out).write_text(json.dumps(result))


def verdict(parts, new, control, enough=ENOUGH):
    """The reasons not to use the version, given the parts of both. None: it may be used."""
    why = []
    total = {}
    for version in (new, control):
        mine = [p for p in parts if p["version"] == version]
        total[version] = {k: sum(p[k] for p in mine) for k in ("changes", "stuck", "slow", "notifications")}
        print(f"{version}: {json.dumps(total[version])}")
        if total[version]["changes"] < enough:
            why.append(f"{version}: only {total[version]['changes']} changes counted, {enough} needed")
        if total[version]["notifications"] < 0.9 * total[version]["changes"]:
            why.append(f"{version}: too few notifications went out, and without them nothing gets stuck")
    if total[new]["stuck"]:
        why.append(f"{new} left {total[new]['stuck']} Rollouts stuck")
    if total[new]["slow"]:
        why.append(f"{new} left {total[new]['slow']} Rollouts not Healthy after about 80 seconds, without the stale cache line"
                   " in the log: maybe another hang, or the line's wording changed")
    if not total[control]["stuck"]:
        why.append(f"the control {control} never got stuck, so a clean count proves nothing")
    return why


def simulated(loop_from=None, healthy_at=0.0):
    """settle() against a made-up controller and clock: s1 is Healthy from healthy_at on, and from loop_from on the
    controller logs it 10 times a second until something writes to it."""
    now, freed = [0.0], []

    def fake_kubectl(*args):
        if "logs" in args:
            since = now[0] - int(args[-1].removeprefix("--since=").removesuffix("s"))
            end = freed[0] if freed else now[0]
            lines = int(10 * max(0.0, end - max(since, loop_from))) if loop_from is not None else 0
            return f'msg="requeuing rollout due to stale cache" key=\\"{NS}/s1\\"\n' * lines
        if "annotate" in args:
            freed.append(now[0])
            return ""
        phase = "Healthy" if now[0] >= healthy_at else "Progressing"
        return json.dumps({"items": [{"metadata": {"name": "s1", "generation": 1}, "status": {"phase": phase, "observedGeneration": "1"}}]})

    class FakeTime:
        time = staticmethod(lambda: now[0])
        sleep = staticmethod(lambda s: now.__setitem__(0, now[0] + s))

    real = globals()["kubectl"], globals()["time"]
    globals().update(kubectl=fake_kubectl, time=FakeTime)
    try:
        return settle(0)
    finally:
        globals().update(kubectl=real[0], time=real[1])


def selftest():
    assert simulated() == (set(), set())
    for start in (0.0, 1.0, 2.0):  # it looks Healthy all along; the loop starts with the change or up to 2 seconds later
        assert simulated(loop_from=start) == ({"s1"}, set()), start
    assert simulated(healthy_at=70.0) == (set(), set())
    assert simulated(healthy_at=1e9) == (set(), {"s1"})
    good = {"version": "new", "changes": ENOUGH, "stuck": 0, "slow": 0, "notifications": ENOUGH}
    ctrl = {**good, "version": "old", "stuck": 8}
    assert not verdict([good, ctrl], "new", "old")
    assert not verdict([good, {**ctrl, "slow": 1}], "new", "old")  # only the version to judge has to be free of slow ones
    slow = verdict([{**good, "slow": 1}, ctrl], "new", "old")
    assert len(slow) == 1 and "not Healthy" in slow[0], slow
    for bad in ([{**good, "stuck": 1}, ctrl], [good, {**ctrl, "stuck": 0}], [{**good, "changes": 100}, ctrl],
                [{**good, "notifications": 0}, ctrl], [good], [ctrl]):
        assert verdict(bad, "new", "old"), bad


if __name__ == "__main__":
    if sys.argv[1] == "judge":
        selftest()
        print("== the count")
        directory, new, control, enough = sys.argv[2:]
        reasons = verdict([json.loads(p.read_text()) for p in pathlib.Path(directory).rglob("*.json")], new, control, int(enough))
        print("\n".join(f"FAIL {r}" for r in reasons) or f"ok   {new} may be used, as far as this count goes")
        sys.exit(1 if reasons else 0)
    count(sys.argv[1], int(sys.argv[2]), sys.argv[3])

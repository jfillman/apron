#!/usr/bin/env python3
"""The break-glass debug-container policy (templates/30-policy/breakglass/policies.yaml, tower-breakglass-debug-container)
against a real kube-apiserver (envtest): an ephemeral-containers update is judged on the containers it ADDS only.

    KUBEBUILDER_ASSETS=$(setup-envtest use 1.36.2 -p path) python3 tests/policy/test_breakglass_debug_container.py [POLICY_FILE]

POLICY_FILE defaults to the template. Pass another copy (for example the pre-SEC-1 file from git) to run the same cases
against it. The @@ tokens are replaced with placeholders.

It creates a pod, gives it a debug container with an image digest the allow-list no longer holds, before the policy is
installed, as an older policy would have admitted it, then installs the policy and updates the pod's ephemeral containers:

  admitted  a new, compliant debug container, although the pod already carries the retired-image one
  refused   a new container with an image outside the allow-list; one with no securityContext; one that is not hardened
            (writable root); each on a pod that already carries the retired-image container
  control   the same refusals on a pod with no earlier debug container

Without KUBEBUILDER_ASSETS it prints "skipped" and exits 0.
"""
import json
import os
import re
import sys
import time
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from test_agentrun_grants import Apiserver  # noqa: E402

POLICY = HERE.parents[1] / "templates" / "30-policy" / "breakglass" / "policies.yaml"
REPO = "registry.test/owner/tower-debug@sha256:"
CURRENT = REPO + "86a9de818af7be5a4d2c5e38c333fb5ad52aa77639ecbc9e4a9e9201af497cf9"
# A digest an older policy admitted and the current allow-list no longer holds (the clean-up SEC-1 makes possible).
RETIRED = REPO + "0000000000000000000000000000000000000000000000000000000000000000"
NAME = "tower-breakglass-debug-container"


def debug(name, image, hardened=True, security=True):
    c = {"name": name, "image": image, "command": ["sleep", "1"]}
    if security:
        c["securityContext"] = {"runAsNonRoot": True, "runAsUser": 10001, "runAsGroup": 10001,
                                "allowPrivilegeEscalation": False, "readOnlyRootFilesystem": hardened,
                                "capabilities": {"drop": ["ALL"]}}
    return c


def pod(name):
    return {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": "app"},
            "spec": {"containers": [{"name": "app", "image": "registry.test/owner/app:1"}]}}


def main():
    assets = os.environ.get("KUBEBUILDER_ASSETS")
    if not assets or not (Path(assets) / "kube-apiserver").exists():
        if os.environ.get("APRON_REQUIRE_ENVTEST") == "1":  # CI: a skip is not a pass
            print("FAIL: APRON_REQUIRE_ENVTEST=1 but KUBEBUILDER_ASSETS has no kube-apiserver")
            return 1
        print("skipped: set KUBEBUILDER_ASSETS to envtest binaries (setup-envtest use 1.36.2 -p path)")
        return 0
    src = Path(sys.argv[1]) if len(sys.argv) > 1 else POLICY
    text = (src.read_text().replace("@@REGISTRY_HOST@@", "registry.test").replace("@@REGISTRY_OWNER@@", "owner")
            .replace("@@TOWER_NAMESPACE@@", "tower"))
    assert not re.search(r"@@[A-Z_]+@@", text), "an unreplaced token in the policy"
    docs = [d for d in yaml.safe_load_all(text) if d and d["metadata"]["name"] == NAME]
    assert len(docs) == 2, f"want the policy and its binding named {NAME}, got {len(docs)}"
    results = []
    with Apiserver(assets) as k:
        def check(name, want_ok, got, needle=None):
            ok, out = got
            passed = ok == want_ok and (needle is None or needle in out)
            results.append(passed)
            print(("ok  " if passed else "FAIL") + f"  {name}" + ("" if passed else f"\n        {out[-400:]}"))

        def setup(args, doc=None):
            ok, out = k.kubectl(args, doc)
            if not ok:
                raise RuntimeError(f"setup {' '.join(args)}: {out}")

        def add(p, c):
            return k.kubectl(["patch", "pod", p, "-n", "app", "--subresource=ephemeralcontainers", "--type=strategic",
                              "-p", json.dumps({"spec": {"ephemeralContainers": [c]}})])

        setup(["create", "ns", "app"])
        setup(["create", "sa", "default", "-n", "app"])  # no controller-manager here to make it
        for p in ("older", "fresh", "probe"):
            setup(["create", "-f", "-"], pod(p))
        # The debug container an older policy admitted: a digest since retired from the list, hardened. The policy is not installed yet.
        ok, out = add("older", debug("debug-old", RETIRED))
        if not ok:
            raise RuntimeError(f"setup (the earlier debug container): {out}")
        setup(["apply", "-f", "-"], docs)
        # Wait until the policy refuses (a bad container on a spare pod).
        # A new container name each time: a probe admitted before the policy is live must not be re-sent as "no change".
        deadline, out, i = time.monotonic() + 60, "", 0
        while time.monotonic() < deadline:
            i += 1
            ok, out = add("probe", debug(f"debug-probe-{i}", "registry.test/other/image:1"))
            if not ok and "ephemeral debug container" in out:
                break
            time.sleep(1)
        else:
            raise RuntimeError(f"the policy did not take effect in 60s: {out}")

        print("-- a pod that already carries a debug container with a retired image")
        check("a new compliant debug container is admitted", True, add("older", debug("debug-new", CURRENT)))
        check("a new container with an image outside the allow-list is refused", False,
              add("older", debug("debug-img", "registry.test/other/image:1")), "ephemeral debug container")
        check("a new container with no securityContext is refused", False,
              add("older", debug("debug-nosc", CURRENT, security=False)), "ephemeral debug container")
        check("a new container with a writable root is refused", False,
              add("older", debug("debug-rw", CURRENT, hardened=False)), "ephemeral debug container")
        print("-- control: a pod with no earlier debug container")
        check("a compliant debug container is admitted", True, add("fresh", debug("debug-ok", CURRENT)))
        check("a container with an image outside the allow-list is refused", False,
              add("fresh", debug("debug-img", "registry.test/other/image:1")), "ephemeral debug container")
    passed = sum(results)
    print(f"{passed}/{len(results)} passed")
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())

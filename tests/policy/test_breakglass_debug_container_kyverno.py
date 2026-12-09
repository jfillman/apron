#!/usr/bin/env python3
"""The Kyverno copy of the break-glass debug-container policy (templates/30-policy/kyverno-policies/tower-breakglass.yaml,
ValidatingPolicy tower-breakglass-debug-container) judges an ephemeral-containers update on the containers it ADDS only,
the same as the built-in copy (tests/policy/test_breakglass_debug_container.py).

    KUBEBUILDER_ASSETS=$(setup-envtest use 1.36.2 -p path) python3 tests/policy/test_breakglass_debug_container_kyverno.py [POLICY_FILE]

Kyverno is not in envtest. A Kyverno ValidatingPolicy and the ValidatingAdmissionPolicy it generates share the CEL fields
(matchConstraints, matchConditions, variables, validations), so the test builds the VAP from the ValidatingPolicy's spec
and runs it on a real kube-apiserver. The cases are those of the built-in copy, run as a non-admin user in an app
namespace (the Kyverno copy exempts system:masters and namespaces without the hangar.io/app label). A parity check also
requires the CEL of the two copies to be the same once the names differ only by the variable names and the image list.

POLICY_FILE defaults to the template. Without KUBEBUILDER_ASSETS it prints "skipped" and exits 0.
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

ROOT = HERE.parents[1]
POLICY = ROOT / "templates" / "30-policy" / "kyverno-policies" / "tower-breakglass.yaml"
BUILTIN = ROOT / "templates" / "30-policy" / "breakglass" / "policies.yaml"
REPO = "registry.test/owner/tower-debug@sha256:"
CURRENT = REPO + "86a9de818af7be5a4d2c5e38c333fb5ad52aa77639ecbc9e4a9e9201af497cf9"
RETIRED = REPO + "0000000000000000000000000000000000000000000000000000000000000000"
NAME = "tower-breakglass-debug-container"
USER = "debugger"


def render(path):
    text = (path.read_text().replace("@@REGISTRY_HOST@@", "registry.test").replace("@@REGISTRY_OWNER@@", "owner")
            .replace("@@TOWER_NAMESPACE@@", "tower").replace("@@TOWER_USER_ACTOR@@", "tower-user"))
    assert not re.search(r"@@[A-Z_]+@@", text), "an unreplaced token in the policy"
    return [d for d in yaml.safe_load_all(text) if d and d["metadata"]["name"] == NAME]


def norm(expr):
    """The CEL with the names the two copies spell differently made equal (ephemeral flag, image check)."""
    e = " ".join(expr.split()).replace(" )", ")")
    e = e.replace("variables.isEphemeral", "variables.ephemeral")
    e = e.replace("c.image == variables.debugImage", "IMAGE_OK").replace("c.image in variables.images", "IMAGE_OK")
    return e


def check_parity(vp, vap):
    """Every validation of the built-in copy that concerns ephemeral containers has the same CEL in the Kyverno copy."""
    kv = [norm(v["expression"]) for v in vp["spec"]["validations"]]
    bi = [norm(v["expression"]) for v in vap["spec"]["validations"]]
    # The Kyverno copy also exempts admins and non-app namespaces; strip that prefix to compare the rest.
    strip = "!variables.ephemeral || variables.isAdmin || !variables.inAppNamespace ||"
    kv = [e.replace(strip, "!variables.ephemeral ||") for e in kv]
    ok = all(e in kv for e in bi[:2])
    adds = norm(vp["spec"]["variables"][-1]["expression"]) == norm(next(
        v["expression"] for v in vap["spec"]["variables"] if v["name"] == "addedEphemeral"))
    return ok and adds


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
    src = Path(sys.argv[1]) if len(sys.argv) > 1 else POLICY
    vps = [d for d in render(src) if d.get("kind") == "ValidatingPolicy"]
    assert len(vps) == 1, f"want one ValidatingPolicy named {NAME}, got {len(vps)}"
    vp = vps[0]
    vap = next(d for d in render(BUILTIN) if d.get("kind") == "ValidatingAdmissionPolicy")
    results = []
    parity = check_parity(vp, vap)
    results.append(parity)
    print(("ok  " if parity else "FAIL") + "  the two copies carry the same ephemeral-container CEL")

    assets = os.environ.get("KUBEBUILDER_ASSETS")
    if not assets or not (Path(assets) / "kube-apiserver").exists():
        if os.environ.get("APRON_REQUIRE_ENVTEST") == "1":  # CI: a skip is not a pass
            print("FAIL: APRON_REQUIRE_ENVTEST=1 but KUBEBUILDER_ASSETS has no kube-apiserver")
            return 1
        print("skipped (the admission cases): set KUBEBUILDER_ASSETS to envtest binaries (setup-envtest use 1.36.2 -p path)")
        return 0 if parity else 1

    spec = {k: vp["spec"][k] for k in ("failurePolicy", "matchConstraints", "matchConditions", "variables", "validations")}
    vap_doc = {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicy",
               "metadata": {"name": NAME}, "spec": spec}
    binding = {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicyBinding",
               "metadata": {"name": NAME}, "spec": {"policyName": NAME, "validationActions": ["Deny"]}}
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

        def add(p, c, admin=False):
            args = ["patch", "pod", p, "-n", "app", "--subresource=ephemeralcontainers", "--type=strategic",
                    "-p", json.dumps({"spec": {"ephemeralContainers": [c]}})]
            if not admin:
                args = ["--as", USER, "--as-group", "system:authenticated"] + args
            return k.kubectl(args)

        setup(["create", "ns", "app"])
        setup(["label", "ns", "app", "hangar.io/app=app"])
        setup(["create", "sa", "default", "-n", "app"])
        setup(["create", "clusterrolebinding", "debugger", "--clusterrole=cluster-admin", f"--user={USER}"])
        for p in ("older", "fresh", "probe"):
            setup(["create", "-f", "-"], pod(p))
        ok, out = add("older", debug("debug-old", RETIRED), admin=True)  # admitted before the policy exists
        if not ok:
            raise RuntimeError(f"setup (the earlier debug container): {out}")
        setup(["apply", "-f", "-"], [vap_doc, binding])
        deadline, out, i = time.monotonic() + 60, "", 0
        while time.monotonic() < deadline:
            i += 1
            ok, out = add("probe", debug(f"debug-probe-{i}", "registry.test/other/image:1"))
            if not ok and "debug container" in out:
                break
            time.sleep(1)
        else:
            raise RuntimeError(f"the policy did not take effect in 60s: {out}")

        print("-- a pod that already carries a debug container with a retired image")
        check("a new compliant debug container is admitted", True, add("older", debug("debug-new", CURRENT)))
        check("a new container with an image outside the allow-list is refused", False,
              add("older", debug("debug-img", "registry.test/other/image:1")), "debug container")
        check("a new container with no securityContext is refused", False,
              add("older", debug("debug-nosc", CURRENT, security=False)), "debug container")
        check("a new container with a writable root is refused", False,
              add("older", debug("debug-rw", CURRENT, hardened=False)), "debug container")
        print("-- control: a pod with no earlier debug container")
        check("a compliant debug container is admitted", True, add("fresh", debug("debug-ok", CURRENT)))
        check("a container with an image outside the allow-list is refused", False,
              add("fresh", debug("debug-img", "registry.test/other/image:1")), "debug container")
    passed = sum(results)
    print(f"{passed}/{len(results)} passed")
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())

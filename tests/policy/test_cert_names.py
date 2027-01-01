#!/usr/bin/env python3
"""What a tenant namespace may ask cert-manager for (admission.certificateNames; templates/30-policy/cert-names/policies.yaml)
against a real kube-apiserver (envtest).

    KUBEBUILDER_ASSETS=$(setup-envtest use 1.36.2 -p path) python3 tests/policy/test_cert_names.py [POLICY_FILE]

POLICY_FILE (a template or a render) defaults to the template; its own validationActions are not used. The test installs stand-ins for cert-manager's CRDs and the policies, first with
validationActions [Deny], then with [Warn, Audit]. No cert-manager runs: that it builds a CertificateRequest from its
Certificate, and a Certificate from an annotated Ingress in the same namespace, is its documented behaviour, not tested here.

Without KUBEBUILDER_ASSETS it prints "skipped" and exits 0.
"""
import base64
import copy
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from test_agentrun_grants import Apiserver, ns  # noqa: E402

POLICY = HERE.parents[1] / "templates" / "30-policy" / "cert-names" / "policies.yaml"
CM = "system:serviceaccount:cert-manager:cert-manager"
ARGO = "system:serviceaccount:argocd-apps:argocd-application-controller"
TENANT = "system:serviceaccount:app-shop-dev:default"
PLATFORM = "system:serviceaccount:platform-system:default"
SERVER = ["digital signature", "key encipherment", "server auth"]
N = "app-shop-dev"


def crd(group, kind, plural):
    return {"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition", "metadata": {"name": f"{plural}.{group}"},
            "spec": {"group": group, "scope": "Namespaced", "names": {"kind": kind, "plural": plural, "singular": kind.lower()},
                     "versions": [{"name": "v1", "served": True, "storage": True, "schema": {
                         "openAPIV3Schema": {"type": "object", "x-kubernetes-preserve-unknown-fields": True}}}]}}


CRDS = [crd("cert-manager.io", "Certificate", "certificates"), crd("cert-manager.io", "CertificateRequest", "certificaterequests"),
        crd("cert-manager.io", "Issuer", "issuers"), crd("acme.cert-manager.io", "Order", "orders"),
        crd("acme.cert-manager.io", "Challenge", "challenges")]
RBAC = [
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": "certs"},
     "rules": [{"apiGroups": ["cert-manager.io", "acme.cert-manager.io", "certificates.k8s.io"], "resources": ["*"], "verbs": ["*"]}]},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRoleBinding", "metadata": {"name": "certs"},
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "certs"},
     "subjects": [{"kind": "ServiceAccount", "namespace": u.split(":")[2], "name": u.split(":")[3]} for u in (CM, ARGO, TENANT, PLATFORM)]}]


def obj(kind, namespace, spec, name="t", group="cert-manager.io"):
    return {"apiVersion": f"{group}/v1", "kind": kind, "metadata": {"name": name, "namespace": namespace}, "spec": spec}


def cert(namespace, names=None, **more):
    spec = {"secretName": "t", "usages": SERVER, "issuerRef": {"kind": "ClusterIssuer", "name": "hangar-cluster-ca"}}
    if names is not None:
        spec["dnsNames"] = names
    spec.update(more)
    return obj("Certificate", namespace, {k: v for k, v in spec.items() if v is not None})


def signing_request(signer):
    with tempfile.TemporaryDirectory() as d:
        subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=x", "-keyout", f"{d}/k", "-out", f"{d}/r"],
                       check=True, capture_output=True)
        pem = Path(f"{d}/r").read_bytes()
    return {"apiVersion": "certificates.k8s.io/v1", "kind": "CertificateSigningRequest", "metadata": {"name": "t"},
            "spec": {"signerName": signer, "usages": ["digital signature", "server auth"], "request": base64.b64encode(pem).decode()}}


def main():
    assets = os.environ.get("KUBEBUILDER_ASSETS")
    if not assets or not (Path(assets) / "kube-apiserver").exists():
        if os.environ.get("APRON_REQUIRE_ENVTEST") == "1":  # CI: a skip is not a pass
            print("FAIL: APRON_REQUIRE_ENVTEST=1 but KUBEBUILDER_ASSETS has no kube-apiserver")
            return 1
        print("skipped: set KUBEBUILDER_ASSETS to envtest binaries (setup-envtest use 1.36.2 -p path)")
        return 0
    text = (Path(sys.argv[1]) if len(sys.argv) > 1 else POLICY).read_text()
    deny = [d for d in yaml.safe_load_all(text.replace("@@CERT_NAMES_ACTIONS@@", "[Deny]")) if d]
    warn = copy.deepcopy([d for d in deny if d["kind"] == "ValidatingAdmissionPolicyBinding"])
    for docs, actions in ((deny, ["Deny"]), (warn, ["Warn", "Audit"])):
        for d in docs:
            if d["kind"] == "ValidatingAdmissionPolicyBinding":
                d["spec"]["validationActions"] = actions
    results = []
    with Apiserver(assets) as k:
        def check(name, want_ok, got, needle=None):
            ok, out = got
            passed = ok == want_ok and (needle in out if needle else "Warning" not in out)
            results.append(passed)
            print(("ok  " if passed else "FAIL") + f"  {name}" + ("" if passed else f"\n        {out[-500:]}"))

        def setup(args, doc=None):
            ok, out = k.kubectl(args, doc)
            if not ok:
                raise RuntimeError(f"setup {' '.join(args)}: {out}")

        def create(doc, user=ARGO):  # a server-side dry run passes admission and stores nothing
            return k.kubectl(["create", "--dry-run=server", "-f", "-"], doc, as_user=user)

        def wait(want, what):
            deadline, out = time.monotonic() + 60, ""
            while time.monotonic() < deadline:
                # one probe per policy, so that all four are live
                outs = [create(cert(N, ["x.other"])), create(obj("CertificateRequest", N, {})), create(obj("Issuer", N, {"ca": {"secretName": "x"}})),
                        create(signing_request("issuers.cert-manager.io/x.y"), TENANT)]
                if all(want(o) for o in outs):
                    return
                time.sleep(1)
            raise RuntimeError(f"{what} did not take effect in 60s: {outs}")

        for d in (ns(N, {"hangar.io/app": "shop"}), ns("app-shop-cicd"), ns("infra-auth-hub-dev", {"hangar.io/app": "auth-hub"}),
                  ns("app-forged-dev", {"hangar.io/app": "grafana"}), ns("platform-system", {"hangar.io/app": "grafana"})):
            setup(["create", "-f", "-"], d)
        setup(["apply", "-f", "-"], CRDS)
        setup(["wait", "--for=condition=Established", "crd", "--all", "--timeout=60s"])
        setup(["apply", "-f", "-"], RBAC)
        old = cert(N, ["api.other.svc"])
        old["metadata"].update(name="old", finalizers=["example.test/hold"])
        setup(["create", "-f", "-"], old)  # from before the policy
        setup(["apply", "-f", "-"], deny)
        wait(lambda o: not o[0] and "denied request" in o[1], "Deny")

        print("-- Deny: names")
        own = "not its own"
        for label, n in (("the three forms of an own Service", [f"api.{N}", f"api.{N}.svc", f"api.{N}.svc.cluster.local"]),
                         ("a pod of an own Service", [f"db-0.db.{N}.svc.cluster.local"]), ("an own wildcard", [f"*.{N}.svc"]),
                         ("the own app's bare name", ["shop", f"shop.{N}.svc"])):
            check(f"{label}: admitted", True, create(cert(N, n)))
        d = "infra-auth-hub-dev"
        check("Airframe's Dex server certificate (infra-*): admitted", True,
              create(cert(d, ["auth-hub", f"auth-hub.{d}", f"auth-hub.{d}.svc", f"auth-hub.{d}.svc.cluster.local"])))
        for label, space, n in (
                ("another namespace's Service", N, ["core.platform-system.svc"]), ("one foreign name among own ones", N, [f"api.{N}", "core.platform-system"]),
                ("another tenant's Service", N, ["api.app-shop-prod.svc"]), ("another bare name", N, ["grafana"]),
                ("a bare name from a label the namespace is not named after", "app-forged-dev", ["grafana"]),
                ("a bare name where there is no app label", "app-shop-cicd", ["shop"]), ("a public host", N, ["shop.example.com"]),
                ("a wildcard over every namespace", N, ["*.svc.cluster.local"]), ("a bare wildcard", N, ["*"]),
                ("the namespace alone", N, [f"{N}.svc"]), ("an own name used as a prefix", N, [f"api.{N}.svc.example.com"]),
                ("a namespace whose name ends the same", N, [f"api.x{N}.svc"]), ("a wildcard inside", N, [f"api.*.{N}.svc"]), ("an empty name", N, [""])):
            check(f"{label}: refused", False, create(cert(space, n)), own)
        check("a foreign commonName: refused", False, create(cert(N, [f"api.{N}"], commonName="function-dex")), own)
        check("an own commonName: admitted", True, create(cert(N, None, commonName=f"api.{N}.svc")))
        for who, user in (("cert-manager's ingress-shim", CM), ("an admin", None)):
            check(f"a foreign name written by {who}: refused", False, create(cert(N, ["core.platform-system.svc"]), user), own)

        print("-- Deny: the rest of a Certificate")
        good = [f"api.{N}.svc"]
        check("isCA: refused", False, create(cert(N, good, isCA=True)), "CA certificate")
        check("isCA false and empty lists: admitted", True, create(cert(N, good, isCA=False, ipAddresses=[], uris=[])))
        for field, value in (("ipAddresses", ["10.0.0.1"]), ("uris", ["spiffe://x/ns/y"]), ("emailAddresses", ["a@example.com"]),
                             ("otherNames", [{"oid": "1.2.3", "utf8Value": "x"}]), ("literalSubject", "CN=core")):
            check(f"{field}: refused", False, create(cert(N, good, **{field: value})), "DNS names only")
        for label, u in (("client auth", SERVER + ["client auth"]), ("no usages", None), ("no server auth", ["digital signature"]),
                         ("any", ["server auth", "any"]), ("cert sign", ["server auth", "cert sign"])):
            check(f"usages, {label}: refused", False, create(cert(N, good, usages=u)), "server certificate")

        print("-- Deny: updates of a Certificate from before the policy")
        check("a label: admitted", True, k.kubectl(["label", "certificate.cert-manager.io", "old", "-n", N, "a=b"]))
        check("its names: refused", False, k.kubectl(["patch", "certificate.cert-manager.io", "old", "-n", N, "--type=merge", "-p",
                                                      '{"spec":{"dnsNames":["api.third.svc"]}}']), own)
        check("dropping its finalizer: admitted", True, k.kubectl(["patch", "certificate.cert-manager.io", "old", "-n", N, "--type=merge", "-p",
                                                                   '{"metadata":{"finalizers":null}}']))

        print("-- Deny: the other paths")
        for kind, group in (("CertificateRequest", "cert-manager.io"), ("Order", "acme.cert-manager.io"), ("Challenge", "acme.cert-manager.io")):
            o = obj(kind, N, {"request": "b3BhcXVl"}, group=group)
            check(f"{kind} by cert-manager: admitted", True, create(o, CM))
            for who, user in (("Argo CD", ARGO), ("a tenant ServiceAccount", TENANT)):
                check(f"{kind} by {who}: refused", False, create(o, user), "only cert-manager creates")
            o = copy.deepcopy(o)
            o["metadata"]["namespace"] = "platform-system"
            check(f"{kind} in a platform namespace: admitted", True, create(o))
        check("a CA Issuer: refused", False, create(obj("Issuer", N, {"ca": {"secretName": "copy"}})), "CA Issuer")
        check("a self-signed Issuer: admitted", True, create(obj("Issuer", N, {"selfSigned": {}})))
        for signer in ("clusterissuers.cert-manager.io/hangar-cluster-ca", f"issuers.cert-manager.io/{N}.x"):
            check(f"CertificateSigningRequest to {signer.split('/')[0]} by a tenant: refused", False, create(signing_request(signer), TENANT), "cert-manager issuer")
        check("the same by a platform ServiceAccount: admitted", True, create(signing_request("clusterissuers.cert-manager.io/x"), PLATFORM))
        check("CertificateSigningRequest to another signer by a tenant: admitted", True, create(signing_request("example.com/x"), TENANT))
        check("a platform namespace, everything at once: admitted", True,
              create(cert("platform-system", ["grafana", "x.example.com"], isCA=True, ipAddresses=["10.0.0.1"], usages=["client auth"])))
        check("a platform namespace's CA Issuer: admitted", True, create(obj("Issuer", "platform-system", {"ca": {"secretName": "x"}})))

        print("-- Warn, Audit")
        setup(["apply", "-f", "-"], warn)
        wait(lambda o: o[0] and "Warning" in o[1], "Warn")
        check("a foreign name: admitted with a warning", True, create(cert(N, ["core.platform-system.svc"])), own)
        check("a CertificateRequest by Argo CD: admitted with a warning", True, create(obj("CertificateRequest", N, {})), "only cert-manager creates")
        check("an own name: admitted, no warning", True, create(cert(N, good)))
    passed = sum(results)
    print(f"{passed}/{len(results)} passed")
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())

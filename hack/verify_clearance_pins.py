#!/usr/bin/env python3
"""Verify the cosign signature of every Clearance image and chart that versions.yaml pins.

Clearance signs each release's images and charts keyless (clearance docs/verify-images.md): the signing identity is the
release workflow at the release's tag, the issuer is GitHub Actions' OIDC issuer. This checks every pin under
`versions.clearance` against that identity, so a digest that the release workflow did not sign never reaches a render.

The identity is built from configuration, never from a hardcoded owner: the registry and owner come from the pinned
references themselves (or --registry/--owner), and the signing repository from --repo (default <owner>/clearance).
Pins of the current release (versions.clearance.chart) must carry that exact tag; `previousWaitImage`, kept for one
release from an older one, may carry any release tag.

    python3 hack/verify_clearance_pins.py            # verify (needs cosign 3 and the network; cosign 2 finds no signatures)
    python3 hack/verify_clearance_pins.py --list     # print what would be verified, offline
"""
import argparse
import os
import re
import subprocess
import sys


ISSUER = "https://token.actions.githubusercontent.com"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Fields that hold a full image reference (<registry>/<owner>/<name>@sha256:...).
IMAGE_REFS = ("cmpImage", "waitImage", "argocdAgentImage", "observeK8sImage", "observeAWSImage", "witnessImage")
# Fields that hold only a digest, with the repository name the release publishes it under.
DIGEST_REFS = {"imageDigest": "clearance", "slackImageDigest": "clearance-slack", "grcImageDigest": "clearance-grc",
               "vantaMockImageDigest": "clearance-vanta-mock"}
# Fields that hold a chart version, with the chart's name (published at <registry>/<owner>/charts/<name>).
CHART_REFS = {"chart": "clearance", "argocdAgentChart": "clearance-argocd-agent", "observeK8sChart": "clearance-observe-k8s",
              "observeAWSChart": "clearance-observe-aws"}
REF_RE = re.compile(r"^(?P<registry>[^/]+)/(?P<owner>[^/]+)/(?P<name>[^@:]+)@sha256:[0-9a-f]{64}$")


def load_clearance(path):
    import yaml
    with open(path) as f:
        return ((yaml.safe_load(f) or {}).get("versions") or {}).get("clearance") or {}


def targets(c, registry=None, owner=None, repo=None):
    """[(field, reference, identity, is_regexp)] for every pin present. Raises ValueError on a malformed pin."""
    for field in IMAGE_REFS + ("previousWaitImage",):
        ref = c.get(field)
        if ref and not registry:
            m = REF_RE.match(str(ref))
            if not m:
                raise ValueError(f"versions.clearance.{field}: not <registry>/<owner>/<name>@sha256:<digest>: {ref}")
            registry, owner = registry or m["registry"], owner or m["owner"]
    if not (registry and owner):
        raise ValueError("cannot tell the registry and owner from versions.clearance; pass --registry and --owner")
    repo = repo or f"{owner}/clearance"
    if not c.get("chart"):
        raise ValueError("versions.clearance.chart is not set: it names the release every pin must come from")
    tag = f"v{c['chart']}"
    exact = f"https://github.com/{repo}/.github/workflows/release.yaml@refs/tags/{tag}"
    any_release = rf"^https://github\.com/{re.escape(repo)}/\.github/workflows/release\.yaml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$"
    out = []
    for field in IMAGE_REFS:
        if c.get(field):
            if not REF_RE.match(str(c[field])):
                raise ValueError(f"versions.clearance.{field}: not <registry>/<owner>/<name>@sha256:<digest>: {c[field]}")
            out.append((field, str(c[field]), exact, False))
    if c.get("previousWaitImage"):
        if not REF_RE.match(str(c["previousWaitImage"])):
            raise ValueError(f"versions.clearance.previousWaitImage: not a digest reference: {c['previousWaitImage']}")
        out.append(("previousWaitImage", str(c["previousWaitImage"]), any_release, True))
    for field, name in DIGEST_REFS.items():
        d = c.get(field)
        if d:
            if not re.fullmatch(r"sha256:[0-9a-f]{64}", str(d)):
                raise ValueError(f"versions.clearance.{field}: not sha256:<64 hex>: {d}")
            out.append((field, f"{registry}/{owner}/{name}@{d}", exact, False))
    for field, name in CHART_REFS.items():
        v = c.get(field)
        if v:
            out.append((field, f"{registry}/{owner}/charts/{name}:{v}", exact, False))
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--versions", default=os.path.join(ROOT, "versions.yaml"))
    ap.add_argument("--registry", help="default: the registry of the pinned image references")
    ap.add_argument("--owner", help="default: the owner of the pinned image references")
    ap.add_argument("--repo", help="the repository whose release workflow signs (default <owner>/clearance)")
    ap.add_argument("--list", action="store_true", help="print the references and identities, verify nothing")
    a = ap.parse_args(argv)
    try:
        todo = targets(load_clearance(a.versions), a.registry, a.owner, a.repo)
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    if a.list:
        for field, ref, ident, rx in todo:
            print(f"{field}\t{ref}\t{'regexp ' if rx else ''}{ident}")
        return 0
    failed = 0
    for field, ref, ident, rx in todo:
        cmd = ["cosign", "verify", ref, "--certificate-oidc-issuer", ISSUER,
               "--certificate-identity-regexp" if rx else "--certificate-identity", ident]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode == 0:
            print(f"ok    {field}: {ref}")
        else:
            failed += 1
            last = (r.stderr.strip().splitlines() or ["(no output)"])[-1]
            print(f"FAIL  {field}: {ref}\n      {last}")
    print(f"{len(todo) - failed} of {len(todo)} Clearance pins verified")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

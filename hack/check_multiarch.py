#!/usr/bin/env python3
"""Every image Apron pins by digest must list linux/amd64 and linux/arm64 (AW-4).

Bug 3 of the AWS install: two Glidepath images were amd64-only, and the arm64 nodes found out when a pod would not start. A pin
that works on the cluster you tried it on is no proof for the next one, so CI reads each pinned digest's manifest and fails
unless it is an index naming both platforms. It runs on every change to a pin and on a schedule (a tag that was re-pushed since
the pin was written is a different image, and the digest pin hides that only until somebody bumps it).

What it reads (collect()):
  - every `<registry>/<repo>[:tag]@sha256:<digest>` in versions.yaml, profiles/, runtimes/ and templates/ (the @@REGISTRY_HOST@@
    and @@REGISTRY_OWNER@@ tokens are replaced by --registry-host / --registry-owner),
  - every bare digest in versions.yaml (`...Digest: sha256:...`), whose repository DIGEST_KEYS names. A new bare digest with no
    entry there is an error, so a pin cannot slip past the check by being written in the one form this table does not know.
Tag-only pins carry no digest and are not checked here.

  python3 hack/check_multiarch.py                 read the registries (docker buildx imagetools; needs `docker login` for private ones)
  python3 hack/check_multiarch.py --fixtures DIR  read DIR/<64 hex>.json instead (the tests; no network)
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from apronlib import ApronError, load_yaml  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WANT = ("linux/amd64", "linux/arm64")
SCAN_DIRS = ("profiles", "runtimes", "templates")
# A bare digest in versions.yaml: its dotted path -> the repository it is a digest of ({host} and {owner} are the registry's).
DIGEST_KEYS = {
    "versions.clearance.imageDigest": "{host}/{owner}/clearance",
    "versions.clearance.slackImageDigest": "{host}/{owner}/clearance-slack",
    "versions.clearance.grcImageDigest": "{host}/{owner}/clearance-grc",
    "versions.clearance.vantaMockImageDigest": "{host}/{owner}/clearance-vanta-mock",
    "versions.autopilot.gatewayGo.digest": "{host}/{owner}/autopilot-gateway-go",
    "versions.trustManager.imageDigest": "quay.io/jetstack/trust-manager",
    "versions.trustManager.packageImageDigest": "quay.io/jetstack/trust-pkg-debian-trixie",
}
# Digests of images that no longer exist, kept in an admission allow-list only so objects that already carry them stay updatable (an
# ephemeral container cannot be removed from a pod). Keyed by the exact digest, with the one template file where it may appear: there
# it is not pulled or checked. Anywhere else (a workload pinning it) it is collected and fails like any unreadable image.
# Remove the entry when the digest leaves that file.
RETIRED_DIGESTS = {
    "sha256:5554edfd06b79c0bb295d4df063107016abc48334614c9e34440bc099b497b8c": (
        "templates/30-policy/breakglass/policies.yaml",
        "tower-debug, deleted with its package; kept admitted for pods that already run it"),
}
REF = re.compile(r"(?<![A-Za-z0-9_./@-])((?:[a-z0-9-]+(?:\.[a-z0-9-]+)+(?::[0-9]+)?|[a-z0-9-]+:[0-9]+|localhost|@@REGISTRY_HOST@@(?::[0-9]+)?)/[A-Za-z0-9_@./-]+?(?::[A-Za-z0-9_.-]+)?)@(sha256:[0-9a-f]{64})")
SKIP_FILES = (".md",)
# Images whose registry package this job's token cannot read: ghcr.io answers "not found" for a private package that was not shared
# with the repo. Each is listed (repository name, last path part) with what to do; the check says SKIP for it, never ok, and
# --strict (or MULTIARCH_STRICT=1) turns the skip back into a failure. Remove an entry once the package is readable.
UNREADABLE_OK = {  # keyed by the full repository ({host} and {owner} are the registry's): another owner's image of that name is not exempt
}


def _code(line):
    """The line without its comment: from a # that starts the line or follows a space, outside a quoted string."""
    quote = None
    for i, ch in enumerate(line):
        if quote:
            if ch == quote:
                quote = None
        elif ch in "\"'" and (i == 0 or not line[i - 1].isalnum()):
            quote = ch
        elif ch == "#" and (i == 0 or line[i - 1] in " \t"):
            return line[:i]
    return line


def default_owner(root, host="ghcr.io"):
    """The registry owner Apron's own products are pinned under: the owner of the first `<host>/<owner>/...@sha256:` in versions.yaml."""
    try:
        with open(os.path.join(root, "versions.yaml")) as f:
            m = re.search(re.escape(host) + r"/([A-Za-z0-9-]+)/[A-Za-z0-9_./-]+(?::[A-Za-z0-9_.-]+)?@sha256:",
                          "\n".join(_code(l) for l in f.read().split("\n")))
    except OSError:
        return None
    return m.group(1) if m else None


def collect(root, host="ghcr.io", owner=None):
    """{"repo@sha256:...": [where, ...]} for every digest pin under root. Raises ApronError for a bare digest with no known repo."""
    pins = {}
    owner = owner or default_owner(root, host) or "OWNER-UNKNOWN"

    def add(repo, digest, where):
        repo = repo.replace("@@REGISTRY_HOST@@", host).replace("@@REGISTRY_OWNER@@", owner)
        repo = re.sub(r":[A-Za-z0-9_.-]+$", "", repo) if ":" in repo.rsplit("/", 1)[-1] else repo
        pins.setdefault(f"{repo}@{digest}", []).append(where)

    files = [os.path.join(root, "versions.yaml")]
    for d in SCAN_DIRS:
        for dirpath, _, names in os.walk(os.path.join(root, d)):
            files += [os.path.join(dirpath, n) for n in sorted(names) if not n.endswith(SKIP_FILES)]
    for path in files:
        if not os.path.isfile(path):
            continue
        rel = os.path.relpath(path, root)
        try:
            with open(path, encoding="utf-8") as f:
                lines = f.read().split("\n")
        except UnicodeDecodeError:
            continue
        for n, line in enumerate(lines, 1):
            for m in REF.finditer(_code(line)):
                if m.group(2) in RETIRED_DIGESTS and RETIRED_DIGESTS[m.group(2)][0] == rel.replace(os.sep, "/"):
                    continue
                add(m.group(1), m.group(2), f"{rel}:{n}")
    vpath = os.path.join(root, "versions.yaml")
    if os.path.isfile(vpath):
        for dotted, digest in _bare_digests(load_yaml(vpath), ""):
            if dotted not in DIGEST_KEYS:
                raise ApronError(f"versions.yaml: {dotted} is a bare image digest this check does not know the repository of: add it to "
                                 "DIGEST_KEYS in hack/check_multiarch.py, so the image is checked for linux/amd64 and linux/arm64")
            add(DIGEST_KEYS[dotted].format(host=host, owner=owner), digest, f"versions.yaml {dotted}")
    return pins


def _bare_digests(node, path):
    if isinstance(node, dict):
        for k, v in node.items():
            yield from _bare_digests(v, f"{path}.{k}" if path else k)
    elif isinstance(node, str) and re.fullmatch(r"sha256:[0-9a-f]{64}", node):
        yield path, node


def platforms(manifest):
    """The set of os/arch an image index lists (attestation entries, platform unknown/unknown, are not platforms), or None when
    the document is a single image manifest and not an index."""
    if "manifests" not in manifest:
        return None
    out = set()
    for m in manifest["manifests"]:
        p = m.get("platform") or {}
        if p.get("os") and p.get("architecture") and p["os"] != "unknown":
            out.add(f"{p['os']}/{p['architecture']}")
    return out


def verdict(ref, manifest):
    """None when ref's manifest lists every platform in WANT, else why not."""
    have = platforms(manifest)
    if have is None:
        return f"{ref} is one single-platform image manifest, not an index: it runs on one architecture only"
    missing = [p for p in WANT if p not in have]
    if missing:
        return f"{ref} lacks {', '.join(missing)} (its index lists: {', '.join(sorted(have)) or 'nothing'})"
    return None


def fetch(ref, fixtures=None, tries=3):
    if fixtures:
        with open(os.path.join(fixtures, ref.rsplit("sha256:", 1)[1] + ".json")) as f:
            return json.load(f)
    err = ""
    for i in range(tries):
        r = subprocess.run(["docker", "buildx", "imagetools", "inspect", "--raw", ref], capture_output=True, text=True)
        if r.returncode == 0:
            return json.loads(r.stdout)
        err = (r.stderr or r.stdout).strip().splitlines()[-1:] or ["no output"]
        err = err[0]
        time.sleep(2 * (i + 1))
    raise ApronError(f"{ref}: cannot read its manifest ({err})")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=ROOT)
    ap.add_argument("--registry-host", default="ghcr.io")
    ap.add_argument("--registry-owner", help="what @@REGISTRY_OWNER@@ and the bare digests resolve to (default: the owner of the first ghcr.io pin in versions.yaml)")
    ap.add_argument("--strict", action="store_true", default=bool(os.environ.get("MULTIARCH_STRICT")),
                    help="an image in UNREADABLE_OK that cannot be read fails like any other")
    ap.add_argument("--fixtures", help="read DIR/<digest hex>.json instead of the registries (tests)")
    a = ap.parse_args(argv)
    try:
        pins = collect(a.root, a.registry_host, a.registry_owner)
        owner = a.registry_owner or default_owner(a.root, a.registry_host) or "OWNER-UNKNOWN"
    except ApronError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    if not pins:
        print("error: found no digest-pinned image: the scan is looking at nothing", file=sys.stderr)
        return 1
    bad, skipped = [], []
    for ref in sorted(pins):
        try:
            why = verdict(ref, fetch(ref, a.fixtures))
        except (ApronError, OSError, ValueError) as e:
            why = f"{ref}: cannot read its manifest ({e})"
            allowed = {k.format(host=a.registry_host, owner=owner): v for k, v in UNREADABLE_OK.items()}
            name = ref.split("@")[0]
            if name in allowed and not a.strict and re.search(r"not found|denied|unauthorized", str(e), re.I):
                print(f"SKIP {ref}\n       not checked: {allowed[name]}")
                skipped.append(ref)
                continue
        print(("FAIL " if why else "ok   ") + ref + ("" if not why else "\n       " + why + "\n       pinned at " + ", ".join(pins[ref][:3])))
        if why:
            bad.append(why)
    print(f"{len(pins)} pinned images, {len(bad)} failing, {len(skipped)} skipped (unreadable, listed in UNREADABLE_OK)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

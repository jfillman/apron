#!/usr/bin/env python3
"""apron install check: no two Argo CD repo-creds Secrets in one namespace share a URL (OPS-1, issue 339).

Argo CD picks a repo-creds by the longest URL prefix; two with the same URL leave the winner undefined, so a stale bootstrap
token can shadow the GitHub App credential once it expires. This reads only metadata and `url` (never a token or a key).

    python3 hack/check_repo_creds.py --context CTX [--max-per-namespace N]
    python3 hack/check_repo_creds.py --from-file SECRETS.json     # the output of `kubectl get secrets -A -l ... -o json`

Exit 0 when clean; otherwise one line per violation on stderr and exit 1.
"""
import argparse
import base64
import json
import subprocess
import sys

LABEL = "argocd.argoproj.io/secret-type=repo-creds"


def normalize(url):
    """The URL as Argo CD compares prefixes: no trailing slash, no .git, case-insensitive host and path."""
    u = (url or "").strip().rstrip("/").lower()
    if u.endswith(".git"):
        u = u[:-4]
    return u.rstrip("/")


def secret_url(item):
    """The url of one Secret item (data is base64, stringData is plain; both are read for the url key only)."""
    raw = (item.get("data") or {}).get("url")
    if raw is not None:
        try:
            return base64.b64decode(raw).decode()
        except Exception:
            return ""
    return (item.get("stringData") or {}).get("url") or ""


def problems(doc, max_per_namespace=None):
    """One line per violation in a Secret list (kind List / SecretList, or one Secret)."""
    items = doc.get("items") if isinstance(doc, dict) and "items" in doc else [doc]
    by_ns = {}
    for it in items:
        meta = it.get("metadata") or {}
        if (meta.get("labels") or {}).get("argocd.argoproj.io/secret-type") != "repo-creds":
            continue
        by_ns.setdefault(meta.get("namespace", ""), []).append((meta.get("name", ""), normalize(secret_url(it))))
    out = []
    for ns in sorted(by_ns):
        seen = {}
        for name, url in sorted(by_ns[ns]):
            seen.setdefault(url, []).append(name)
        for url, names in sorted(seen.items()):
            if len(names) > 1:
                out.append(f"namespace {ns}: repo-creds Secrets {', '.join(names)} share the URL {url or '(empty)'}; "
                           "Argo CD has no defined winner. Delete the bootstrap one only once github-app-repo-creds is Ready AND hack/check_app_creds.py "
                           "passes for every repository it serves; if that check fails, fix the App credential and re-run apron up")
        if max_per_namespace is not None and len(by_ns[ns]) > max_per_namespace:
            out.append(f"namespace {ns}: {len(by_ns[ns])} repo-creds Secrets ({', '.join(n for n, _ in sorted(by_ns[ns]))}), "
                       f"at most {max_per_namespace} allowed")
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--context")
    ap.add_argument("--from-file")
    ap.add_argument("--max-per-namespace", type=int)
    a = ap.parse_args()
    if a.from_file:
        doc = json.load(open(a.from_file))
    elif a.context:
        r = subprocess.run(["kubectl", "--context", a.context, "get", "secrets", "-A", "-l", LABEL, "-o", "json"],
                           capture_output=True, text=True)
        if r.returncode != 0:
            print(f"cannot list repo-creds Secrets: {r.stderr.strip()}", file=sys.stderr)
            return 2
        doc = json.loads(r.stdout) if r.stdout.strip() else {"items": []}
    else:
        ap.error("--context or --from-file is required")
    bad = problems(doc, a.max_per_namespace)
    for line in bad:
        print(line, file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

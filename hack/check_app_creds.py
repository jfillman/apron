#!/usr/bin/env python3
"""apron: can the GitHub App credential ALONE read a private repository? (OPS-1, issue 339)

Argo CD picks between two repo-creds with the same URL prefix without a defined rule, so "Argo CD can read the repo" proves nothing
about the App credential while the bootstrap token exists. This reads the App credential Secret (github-app-repo-creds), mints a
short-lived installation token from its App id, installation id and private key, and runs `git ls-remote` on each repository given with
that token only (from an empty directory outside any checkout, so no local git config applies). The bootstrap token is never used. Nothing is printed or left behind: the key goes through a 0700 temp directory
removed on exit, the token travels in git's environment (not argv), and only a pass or fail line is written.

    python3 hack/check_app_creds.py --context CTX --namespace NS --repo URL [--repo URL ...] [--secret github-app-repo-creds]

Exit 0 when the App credential reads the repository; 1 when it does not or cannot be checked (the caller keeps the bootstrap
Secret). Test hooks: APRON_GITHUB_API (API base URL) and APRON_GIT (git binary).
"""
import argparse
import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from urllib.parse import urlparse


def b64url(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def make_jwt(app_id, private_key_pem, now=None):
    """RS256 JWT for the App (iat backdated 60s, 9 minutes valid), signed by `openssl dgst -sha256 -sign`."""
    now = int(now if now is not None else time.time())
    head = b64url(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
    body = b64url(json.dumps({"iat": now - 60, "exp": now + 540, "iss": str(app_id)}).encode())
    signing_input = f"{head}.{body}".encode()
    tmp = tempfile.mkdtemp(prefix="apron-app-")
    try:
        os.chmod(tmp, 0o700)
        keyfile = os.path.join(tmp, "k")
        fd = os.open(keyfile, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(private_key_pem)
        r = subprocess.run(["openssl", "dgst", "-sha256", "-sign", keyfile], input=signing_input, capture_output=True)
        if r.returncode != 0:
            raise RuntimeError("openssl could not sign with the App private key")
        return f"{head}.{body}.{b64url(r.stdout)}"
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def api_base(url, enterprise_base):
    override = os.environ.get("APRON_GITHUB_API")
    if override:
        return override.rstrip("/")
    if enterprise_base:
        return enterprise_base.rstrip("/")
    host = urlparse(url).hostname or ""
    return "https://api.github.com" if host == "github.com" else f"https://{host}/api/v3"


def covers(cred_url, repo):
    """Argo CD (v3.5, util/db/repository.go) matches a repo-creds by plain STRING prefix of the normalized URL (lowercase, .git and
    trailing slash stripped), with no path-segment boundary: https://h/acme also serves https://h/acme-tools/x. Same rule as apron."""
    norm = lambda u: (u or "").strip().lower().rstrip("/").removesuffix(".git").rstrip("/")
    c, r = norm(cred_url), norm(repo)
    return bool(c) and r.startswith(c)


def mint_token(base, jwt, installation_id):
    req = urllib.request.Request(f"{base}/app/installations/{installation_id}/access_tokens", data=b"", method="POST",
                                 headers={"Authorization": f"Bearer {jwt}", "Accept": "application/vnd.github+json",
                                          "User-Agent": "apron-check-app-creds"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)["token"]


def ls_remote(repo, token):
    """git ls-remote with ONLY the installation token: no helpers, no global config, token in the environment."""
    basic = base64.b64encode(f"x-access-token:{token}".encode()).decode()
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update({"GIT_TERMINAL_PROMPT": "0", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_COUNT": "2",
                "GIT_CONFIG_KEY_0": "credential.helper", "GIT_CONFIG_VALUE_0": "",
                "GIT_CONFIG_KEY_1": "http.extraHeader", "GIT_CONFIG_VALUE_1": f"Authorization: Basic {basic}"})
    # No local git config may apply: a checkout's .git/config could hold url.<base>.insteadOf redirecting the read to a local path or
    # SSH, passing without the token. Discovery from the working directory is not reliable to fence off (TMPDIR may sit inside a
    # checkout, and a ceiling directory only stops the walk ABOVE it), so discovery is switched off: GIT_DIR points at a fresh empty
    # bare repository made inside the temp directory, and git then reads only that repository's (empty) config, whatever TMPDIR is.
    git = os.environ.get("APRON_GIT", "git")
    with tempfile.TemporaryDirectory(prefix="apron-lsr-") as cwd:
        gitdir = os.path.join(cwd, "empty.git")
        init_env = dict(env, GIT_CEILING_DIRECTORIES=cwd)
        if subprocess.run([git, "init", "--bare", "-q", gitdir], env=init_env, cwd=cwd, capture_output=True).returncode != 0:
            return False
        env["GIT_DIR"] = gitdir
        env["GIT_CEILING_DIRECTORIES"] = cwd
        r = subprocess.run([git, "ls-remote", "--exit-code", repo, "HEAD"], env=env, cwd=cwd, capture_output=True, timeout=120)
    return r.returncode == 0


def field(data, key):
    raw = data.get(key)
    return base64.b64decode(raw).decode() if raw else ""


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--context", required=True)
    ap.add_argument("--namespace", required=True)
    ap.add_argument("--repo", action="append", required=True,
                    help="a private repository the retiring credential serves; repeat for each (every one must be readable)")
    ap.add_argument("--secret", default="github-app-repo-creds")
    a = ap.parse_args()

    def fail(msg):
        print(f"App credential {a.namespace}/{a.secret} not shown to read {', '.join(a.repo)}: {msg}", file=sys.stderr)
        return 1

    r = subprocess.run(["kubectl", "--context", a.context, "-n", a.namespace, "get", "secret", a.secret, "-o", "json"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return fail("the Secret cannot be read")
    data = json.loads(r.stdout).get("data") or {}
    app_id, inst, key = field(data, "githubAppID"), field(data, "githubAppInstallationID"), field(data, "githubAppPrivateKey")
    if not (app_id and inst and key):
        return fail("githubAppID, githubAppInstallationID or githubAppPrivateKey is missing or empty")
    url = field(data, "url")
    for repo in a.repo:
        if not covers(url, repo):
            return fail(f"its url {url or '(empty)'} does not cover {repo}")
    try:
        token = mint_token(api_base(url, field(data, "githubAppEnterpriseBaseUrl")), make_jwt(app_id, key), inst)
    except Exception as e:  # never echo the exception text: it may carry request detail
        return fail(f"no installation token ({type(e).__name__})")
    for repo in a.repo:
        if not ls_remote(repo, token):
            return fail(f"git ls-remote with the installation token failed for {repo} (is it in the App installation's repositories?)")
    print(f"App credential {a.namespace}/{a.secret} reads {', '.join(a.repo)} (checked without the bootstrap token)")
    return 0


if __name__ == "__main__":
    sys.exit(main())

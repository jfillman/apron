#!/usr/bin/env python3
"""Tests for hack/check_repo_creds.py (OPS-1): two repo-creds Secrets in one namespace with the same URL fail."""
import base64
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
CHECK = os.path.join(HERE, "..", "..", "hack", "check_repo_creds.py")
sys.path.insert(0, os.path.join(HERE, "..", "..", "hack"))
import check_repo_creds as c  # noqa: E402


def secret(ns, name, url, label="repo-creds", plain=False):
    item = {"metadata": {"namespace": ns, "name": name, "labels": {"argocd.argoproj.io/secret-type": label}}}
    if plain:
        item["stringData"] = {"url": url}
    else:
        item["data"] = {"url": base64.b64encode(url.encode()).decode(), "password": base64.b64encode(b"never-read").decode()}
    return item


def lst(*items):
    return {"kind": "List", "items": list(items)}


def run(doc, *args):
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(doc, f)
    try:
        return subprocess.run([sys.executable, CHECK, "--from-file", f.name, *args], capture_output=True, text=True)
    finally:
        os.unlink(f.name)


class RepoCreds(unittest.TestCase):
    def test_one_secret_passes(self):
        r = run(lst(secret("argocd", "argocd-repo-creds-acme", "https://scm.test/acme")))
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_bootstrap_and_app_secret_with_one_url_fail(self):
        r = run(lst(secret("argocd", "argocd-repo-creds-acme", "https://scm.test/acme"),
                    secret("argocd", "github-app-repo-creds", "https://scm.test/acme")))
        self.assertEqual(r.returncode, 1)
        self.assertIn("argocd-repo-creds-acme, github-app-repo-creds", r.stderr)
        self.assertIn("share the URL https://scm.test/acme", r.stderr)

    def test_same_url_in_different_spelling_fails(self):
        r = run(lst(secret("argocd", "a", "https://scm.test/acme/"), secret("argocd", "b", "HTTPS://scm.test/Acme.git", plain=True)))
        self.assertEqual(r.returncode, 1)

    def test_git_suffix_case_pair_fails(self):
        for a, b in (("https://scm.test/acme.git", "https://scm.test/acme.GIT"), ("https://scm.test/acme.GIT", "https://scm.test/acme")):
            r = run(lst(secret("argocd", "a", a), secret("argocd", "b", b)))
            self.assertEqual(r.returncode, 1, (a, b, r.stderr))
        self.assertEqual(c.normalize("https://scm.test/acme.git"), c.normalize("https://scm.test/acme.GIT"))

    def test_same_url_in_two_namespaces_passes(self):
        r = run(lst(secret("argocd", "a", "https://scm.test/acme"), secret("argocd-apps", "a", "https://scm.test/acme")))
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_other_secret_types_are_ignored(self):
        r = run(lst(secret("argocd", "a", "https://scm.test/acme"), secret("argocd", "b", "https://scm.test/acme", label="repository")))
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_different_urls_pass(self):
        r = run(lst(secret("argocd", "a", "https://scm.test/acme"), secret("argocd", "b", "https://scm.test/other")))
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_max_per_namespace(self):
        two = lst(secret("argocd", "a", "https://scm.test/acme"), secret("argocd", "b", "https://scm.test/other"))
        self.assertEqual(run(two).returncode, 0)
        r = run(two, "--max-per-namespace", "1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("at most 1 allowed", r.stderr)

    def test_a_token_is_never_printed(self):
        r = run(lst(secret("argocd", "a", "https://scm.test/acme"), secret("argocd", "b", "https://scm.test/acme")))
        self.assertNotIn("never-read", r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()

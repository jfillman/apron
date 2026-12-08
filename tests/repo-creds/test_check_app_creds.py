#!/usr/bin/env python3
"""Tests for hack/check_app_creds.py (OPS-1): the App credential ALONE must read the repository before the bootstrap Secret goes.

Offline: a fake kubectl serves the Secret, a local HTTP server stands in for the GitHub API, a fake git records how it was called.
"""
import base64
import http.server
import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
CHECK = os.path.join(HERE, "..", "..", "hack", "check_app_creds.py")
sys.path.insert(0, os.path.join(HERE, "..", "..", "hack"))
import check_app_creds as c  # noqa: E402

TOKEN = "ghs_installation_token_sentinel"
REPO = "https://scm.test/acme/gitops.git"


def b64(s):
    return base64.b64encode(s.encode()).decode()


class Api(http.server.BaseHTTPRequestHandler):
    status = 201

    def do_POST(self):
        Api.seen = (self.path, self.headers.get("Authorization", ""))
        self.send_response(Api.status)
        self.end_headers()
        self.wfile.write(json.dumps({"token": TOKEN}).encode() if Api.status == 201 else b"{}")

    def log_message(self, *a):
        pass


class AppCreds(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = http.server.HTTPServer(("127.0.0.1", 0), Api)
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.tmp = tempfile.mkdtemp()
        subprocess.run(["openssl", "genrsa", "-out", f"{cls.tmp}/key.pem", "2048"], check=True, capture_output=True)
        cls.key = open(f"{cls.tmp}/key.pem").read()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def setUp(self):
        Api.status = 201
        Api.seen = None
        self.bin = tempfile.mkdtemp()
        self.log = os.path.join(self.bin, "git.log")
        self.write_kubectl({"githubAppID": b64("123"), "githubAppInstallationID": b64("456"),
                            "githubAppPrivateKey": b64(self.key), "url": b64("https://scm.test/acme")})
        self.write_git(0)

    def write_exec(self, name, body):
        p = os.path.join(self.bin, name)
        open(p, "w").write(body)
        os.chmod(p, os.stat(p).st_mode | stat.S_IXUSR)
        return p

    def write_kubectl(self, data, rc=0):
        doc = os.path.join(self.bin, "secret.json")
        json.dump({"data": data}, open(doc, "w"))
        self.write_exec("kubectl", f"#!/bin/sh\n[ {rc} -eq 0 ] && cat '{doc}'\nexit {rc}\n")

    def write_git(self, rc):
        # Records argv and whether the token reached it through the environment only.
        self.write_exec("git", f"#!/bin/sh\necho \"argv: $*\" >>'{self.log}'\n"
                               f"echo \"cwd=$(pwd -P)\" >>'{self.log}'\n"
                               f"echo \"helper=[$GIT_CONFIG_VALUE_0] hdr=$GIT_CONFIG_VALUE_1\" >>'{self.log}'\nexit {rc}\n")

    def run_check(self, repo=REPO, *more, cwd=None):
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", APRON_GITHUB_API=f"http://127.0.0.1:{self.srv.server_port}",
                   APRON_GIT=os.path.join(self.bin, "git"))
        return subprocess.run([sys.executable, CHECK, "--context", "ctx", "--namespace", "argocd", "--repo", repo,
                               *[x for m in more for x in ("--repo", m)]],
                              capture_output=True, text=True, env=env, cwd=cwd)

    def test_app_credential_reads_the_repo(self):
        r = self.run_check()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(Api.seen[0], "/app/installations/456/access_tokens")
        self.assertTrue(Api.seen[1].startswith("Bearer ") and Api.seen[1].count(".") == 2)
        log = open(self.log).read()
        self.assertIn("ls-remote", log)
        basic = base64.b64encode(f"x-access-token:{TOKEN}".encode()).decode()
        self.assertIn(f"Authorization: Basic {basic}", log)
        self.assertIn("helper=[]", log)  # no credential helper that could fall back to a stored token
        self.assertNotIn(TOKEN, log.split("hdr=")[0])  # not in argv

    def test_app_credential_cannot_read_the_repo(self):
        self.write_git(2)
        r = self.run_check()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not shown to read", r.stderr)

    def test_every_repo_must_be_readable(self):
        # a git that fails for one repository only (the App installation does not include it)
        self.write_exec("git", f"#!/bin/sh\ncase \"$*\" in *private-fleet*) exit 2;; esac\necho \"argv: $*\" >>'{self.log}'\nexit 0\n")
        ok = self.run_check(REPO, "https://scm.test/acme/tenants.git")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        r = self.run_check(REPO, "https://scm.test/acme/private-fleet.git")
        self.assertEqual(r.returncode, 1)
        self.assertIn("private-fleet", r.stderr)

    def test_git_runs_outside_the_callers_checkout(self):
        checkout = os.path.realpath(tempfile.mkdtemp())
        subprocess.run(["git", "init", "-q", checkout], check=True)
        r = self.run_check(cwd=checkout)
        self.assertEqual(r.returncode, 0, r.stderr)
        cwds = [l[4:] for l in open(self.log).read().splitlines() if l.startswith("cwd=")]
        self.assertTrue(cwds and all(not d.startswith(checkout) for d in cwds), cwds)

    def test_token_mint_refused(self):
        Api.status = 401
        r = self.run_check()
        self.assertEqual(r.returncode, 1)
        self.assertFalse(os.path.exists(self.log), "git must not run without an installation token")

    def test_missing_secret_or_field_fails(self):
        self.write_kubectl({}, rc=1)
        self.assertEqual(self.run_check().returncode, 1)
        self.write_kubectl({"githubAppID": b64("123"), "url": b64("https://scm.test/acme")})
        self.assertEqual(self.run_check().returncode, 1)

    def test_credential_url_must_cover_the_repo(self):
        self.assertEqual(self.run_check("https://scm.test/other/gitops.git").returncode, 1)
        self.assertEqual(self.run_check("https://scm.test/acmeX/gitops.git").returncode, 1)
        self.assertTrue(c.covers("https://scm.test/acme/", "https://SCM.test/Acme/gitops.GIT"))

    def test_nothing_secret_is_printed(self):
        for rc in (0, 2):
            self.write_git(rc)
            r = self.run_check()
            out = r.stdout + r.stderr
            for secret in (TOKEN, self.key.splitlines()[1], "BEGIN"):
                self.assertNotIn(secret, out)


if __name__ == "__main__":
    unittest.main()

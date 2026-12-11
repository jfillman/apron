"""Unit tests for the clearance-targets publisher script (templates/59-clearance-targets/publisher.yaml): retry on a
dropped connection or 502/503/504, no retry on a refusal. No cluster, no network."""

import http.client
import http.server
import io
import json
import os
import pathlib
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
from unittest import mock

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
RAW = (ROOT / "templates/59-clearance-targets/publisher.yaml").read_text()
# the targets JSON token sits alone on a line; give it an indented body, and blank the other tokens
TEXT = re.sub(r"@@\w+@@", "x", re.sub(r"^@@\w+@@$", "    {}", RAW, flags=re.M))
SCRIPT = next(d for d in yaml.safe_load_all(TEXT) if d and d["kind"] == "ConfigMap")["data"]["publish.py"]
OK = {"changed": False, "digest": "d", "seq": None}


def load():
    os.environ["CLEARANCE_URL"] = "http://core.invalid"
    os.environ["TARGETS_SOURCE"] = "src"
    ns = {"__name__": "publish"}
    exec(compile(SCRIPT, "publish.py", "exec"), ns)
    return ns


def http_error(code):
    return urllib.error.HTTPError("http://core.invalid", code, "x", {}, io.BytesIO(b'{"error":"x"}'))


def files(path, *a, **k):
    data = json.dumps({"targets": [{"id": "t"}]}) if "targets.json" in str(path) else "tok\n"
    return io.StringIO(data)


class Publish(unittest.TestCase):
    def run_main(self, outcomes):
        """Run main() with put() yielding each outcome in turn (an exception is raised, a dict returned)."""
        m = load()
        calls = []

        def put(body, token):
            o = outcomes[len(calls)]
            calls.append(token)
            if isinstance(o, BaseException):
                raise o
            return o

        m["put"] = put
        sleeps = []
        with mock.patch("builtins.open", files), mock.patch.object(m["time"], "sleep", sleeps.append):
            rc = m["main"]()
        return rc, calls, sleeps

    def test_success_first_try(self):
        rc, calls, sleeps = self.run_main([OK])
        self.assertEqual((rc, len(calls), sleeps), (0, 1, []))

    def test_retries_remote_disconnected_then_succeeds(self):
        rc, calls, sleeps = self.run_main([http.client.RemoteDisconnected("Remote end closed connection without response"), OK])
        self.assertEqual((rc, len(calls), sleeps), (0, 2, [2]))

    def test_retries_urlerror_reset_and_timeout(self):
        rc, calls, sleeps = self.run_main([urllib.error.URLError(ConnectionResetError(104, "reset")), TimeoutError("t"), OK])
        self.assertEqual((rc, len(calls), sleeps), (0, 3, [2, 5]))

    def test_retries_503_then_succeeds(self):
        rc, calls, _ = self.run_main([http_error(503), http_error(502), http_error(504), OK])
        self.assertEqual((rc, len(calls)), (0, 4))

    def test_gives_up_after_four_attempts(self):
        rc, calls, sleeps = self.run_main([http.client.RemoteDisconnected("x")] * 4)
        self.assertEqual((rc, len(calls), sleeps), (1, 4, [2, 5, 10]))

    def test_refusal_is_not_retried(self):
        for code in (400, 401, 403, 409):
            rc, calls, sleeps = self.run_main([http_error(code), OK])
            self.assertEqual((rc, len(calls), sleeps), (1, 1, []), code)

    def test_retries_incomplete_read_then_succeeds(self):
        rc, calls, sleeps = self.run_main([http.client.IncompleteRead(b"ab", 98), OK])
        self.assertEqual((rc, len(calls), sleeps), (0, 2, [2]))

    def test_unreadable_error_body_does_not_end_the_retry_flow(self):
        class Broken(io.BytesIO):
            def read(self, *a):
                raise http.client.IncompleteRead(b"", 10)

        def broken(code):
            return urllib.error.HTTPError("http://core.invalid", code, "x", {}, Broken())

        rc, calls, sleeps = self.run_main([broken(503), OK])
        self.assertEqual((rc, len(calls), sleeps), (0, 2, [2]))
        rc, calls, sleeps = self.run_main([broken(403), OK])  # a refusal stays final
        self.assertEqual((rc, len(calls), sleeps), (1, 1, []))

    def test_put_sends_fresh_request_with_connection_close(self):
        m = load()
        seen = []

        def urlopen(req, timeout):
            seen.append(req)
            return io.StringIO(json.dumps(OK))

        with mock.patch.object(m["urllib"].request, "urlopen", urlopen):
            self.assertEqual(m["put"]("{}", "tok"), OK)
            m["put"]("{}", "tok")
        self.assertEqual(len({id(r) for r in seen}), 2)
        self.assertEqual(seen[0].get_header("Connection"), "close")
        self.assertEqual(seen[0].get_method(), "PUT")


@unittest.skipUnless(shutil.which("openssl"), "openssl not installed")
class CAFile(unittest.TestCase):
    """The CronJob sets SSL_CERT_FILE to the mounted ca.crt: urllib's default context then verifies an https URL against it."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        d = self.dir
        run = lambda *a: subprocess.run(a, cwd=d, check=True, capture_output=True)  # noqa: E731
        run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key", "-out", "ca.crt", "-days", "2",
            "-subj", "/CN=test-ca", "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign", "-addext", "subjectKeyIdentifier=hash")
        run("openssl", "req", "-newkey", "rsa:2048", "-nodes", "-keyout", "srv.key", "-out", "srv.csr", "-subj", "/CN=localhost")
        pathlib.Path(d, "ext").write_text("[ext]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nauthorityKeyIdentifier=keyid\n")
        run("openssl", "x509", "-req", "-in", "srv.csr", "-CA", "ca.crt", "-CAkey", "ca.key", "-CAcreateserial", "-out", "srv.crt",
            "-days", "2", "-extfile", "ext", "-extensions", "ext")
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(f"{d}/srv.crt", f"{d}/srv.key")

        class H(http.server.BaseHTTPRequestHandler):
            def do_PUT(self):
                self.rfile.read(int(self.headers.get("Content-Length", 0)))
                body = b'{"changed": false, "digest": "d", "seq": 1}'
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

        self.srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        self.srv.socket = ctx.wrap_socket(self.srv.socket, server_side=True)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.addCleanup(self.srv.server_close)
        self.addCleanup(self.srv.shutdown)
        self.url = f"https://localhost:{self.srv.server_address[1]}"

    def child(self, ca):
        env = {k: v for k, v in os.environ.items() if k != "SSL_CERT_FILE"}
        env.update(CLEARANCE_URL=self.url, TARGETS_SOURCE="src")
        for k in ("HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"):
            env.pop(k, None)  # the local server is reached directly, whatever proxy the runner inherited
        env["NO_PROXY"] = env["no_proxy"] = "localhost,127.0.0.1"
        if ca:
            env["SSL_CERT_FILE"] = f"{self.dir}/ca.crt"
        code = ("import urllib.request as u, sys; "
                "r = urllib.request.Request(sys.argv[1] + '/v1/targets/src', method='PUT', data=b'{}'); "
                "print(u.urlopen(r, timeout=10).status)").replace("urllib.request.Request", "u.Request")
        return subprocess.run([sys.executable, "-I", "-c", code, self.url], env=env, capture_output=True, text=True)

    def test_verifies_against_the_mounted_ca(self):
        r = self.child(ca=True)
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "200"), r.stderr)

    def test_private_ca_is_refused_without_it(self):
        r = self.child(ca=False)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("CERTIFICATE_VERIFY_FAILED", r.stderr)


if __name__ == "__main__":
    unittest.main()

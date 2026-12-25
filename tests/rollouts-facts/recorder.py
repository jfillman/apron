"""Stands in for glidepath-relay: accepts every POST and prints it as one JSON line."""
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


class Recorder(BaseHTTPRequestHandler):
    def do_POST(self):  # noqa: N802
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        try:
            body = json.loads(raw)
        except ValueError:
            body = {"invalid": raw}
        url = urlsplit(self.path)
        trigger = parse_qs(url.query).get("trigger", ["?"])[0]
        auth = self.headers.get("Authorization") == "Bearer facts-test"
        print(json.dumps({"at": time.time(), "path": url.path, "trigger": trigger, "auth": auth, "body": body}), flush=True)
        self.send_response(202)
        self.end_headers()

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("", 8080), Recorder).serve_forever()

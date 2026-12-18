#!/usr/bin/env python3
"""Two loopback HTTP servers for HTTPRedirectLoopbackTests.

The "origin" answers every request with a 307 to the same path on the "collector", which is another
origin because its port differs. The collector records what reaches it. Prints one line,
"<origin port> <collector port>", and serves until stdin closes.

GET /hits on the origin returns the collector's requests as JSON (method, path, header names), so the
test can check that nothing arrived without asking the collector itself.
"""
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

hits = []


class Collector(BaseHTTPRequestHandler):
    def _record(self):
        length = int(self.headers.get("Content-Length") or 0)
        self.rfile.read(length)
        hits.append({"method": self.command, "path": self.path, "headers": sorted(k.lower() for k in self.headers.keys())})
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    do_GET = do_POST = do_HEAD = _record

    def log_message(self, *args):
        pass


class Origin(BaseHTTPRequestHandler):
    def _redirect(self):
        length = int(self.headers.get("Content-Length") or 0)
        self.rfile.read(length)
        if self.command == "GET" and self.path == "/hits":
            body = json.dumps(hits).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(307)
        self.send_header("Location", "http://127.0.0.1:%d%s" % (collector.server_port, self.path))
        self.send_header("Content-Length", "0")
        self.end_headers()

    do_GET = do_POST = do_HEAD = _redirect

    def log_message(self, *args):
        pass


collector = ThreadingHTTPServer(("127.0.0.1", 0), Collector)
origin = ThreadingHTTPServer(("127.0.0.1", 0), Origin)
for server in (collector, origin):
    threading.Thread(target=server.serve_forever, daemon=True).start()
print(origin.server_port, collector.server_port, flush=True)
sys.stdin.read()

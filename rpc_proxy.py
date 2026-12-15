#!/usr/bin/env python3
"""Local JSON-RPC forwarder for gnokey on proxied networks.

gnokey's RPC client ignores HTTP(S)_PROXY. This listens on
127.0.0.1:<port> and forwards every request to the Onyx RPC over
HTTPS, honoring the proxy environment via urllib's default handlers.
Testnet only; forwards bytes unchanged.
"""
import os
import sys
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

UPSTREAM = os.environ.get("GNO_RPC_UPSTREAM", "https://rpc.onyx.testnets.gno.land")


class Handler(BaseHTTPRequestHandler):
    def _forward(self, method):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None
        req = urllib.request.Request(
            UPSTREAM + self.path,
            data=body,
            method=method,
            headers={"Content-Type": self.headers.get("Content-Type", "application/json")},
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                data, code = resp.read(), resp.status
        except urllib.error.HTTPError as e:
            data, code = e.read(), e.code
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self._forward("GET")

    def do_POST(self):
        self._forward("POST")

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 26657
    HTTPServer(("127.0.0.1", port), Handler).serve_forever()

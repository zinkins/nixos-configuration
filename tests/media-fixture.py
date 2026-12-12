"""Isolated test endpoints, never deployed to the home server."""
import argparse
import datetime
import io
import json
import ssl
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


class Handler(BaseHTTPRequestHandler):
    def send(self, value, content_type="application/json", status=200):
        if not isinstance(value, bytes):
            value = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(value)))
        self.end_headers()
        self.wfile.write(value)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/v1/ping":
            self.send(b"Pong", "text/plain")
        elif path == "/v1/time":
            self.send({"dateTimeUtc": datetime.datetime.now(datetime.timezone.utc).isoformat()})
        elif path == "/v1/update/master":
            # A deliberately newer release makes the manual check exercise
            # external update policy rather than the no-update branch.
            self.send({"available": True, "updatePackage": {
                "version": "999.0.0.0", "branch": "master",
                "releaseDate": "2026-01-01T00:00:00Z",
                "fileName": "must-not-install.tar.gz",
                "url": "https://prowlarr.servarr.com/must-not-install.tar.gz"
            }})
        elif path == "/master/12":
            self.send([])
        elif path == "/master/12/package.zip":
            buffer = io.BytesIO()
            with zipfile.ZipFile(buffer, "w"):
                pass
            self.send(buffer.getvalue(), "application/zip")
        elif path == "/v1/notification":
            self.send([])
        else:
            self.send({}, status=404)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--bind", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--cert")
    parser.add_argument("--key")
    args = parser.parse_args()
    server = ThreadingHTTPServer((args.bind, args.port), Handler)
    if args.cert:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(args.cert, args.key)
        server.socket = context.wrap_socket(server.socket, server_side=True)
    server.serve_forever()

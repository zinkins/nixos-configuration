"""Synthetic HTTP backends. Test Caddy routing, not application internals."""
import argparse
import json
import ssl
import threading
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORTS = {8080: "qbittorrent", 8096: "jellyfin", 9696: "prowlarr",
         2283: "immich", 3125: "share-proxy"}


class Handler(BaseHTTPRequestHandler):
    def respond(self):
        port = self.server.server_port
        if port == 9696 and self.path == "/fixture-login":
            self.send_response(302)
            self.send_header("Location", "https://127.0.0.1:9696/login?returnUrl=%2F")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if port == 443:
            if not self.path.startswith("/v1/forecast?"):
                self.send_error(404)
                return
            start = datetime(2026, 12, 12, 12)
            body = {"hourly": {
                "time": [(start + timedelta(hours=i)).isoformat(timespec="minutes") for i in range(25)],
                "temperature_2m": list(range(25)),
                "precipitation_probability": [30] * 25,
                "wind_speed_10m": [4] * 25,
            }}
            status = 200
            print("WEATHER_REQUEST source=" + self.client_address[0], flush=True)
        else:
            body = {"backend": PORTS[port], "path": self.path, "method": self.command,
                    "host": self.headers.get("Host"), "origin": self.headers.get("Origin"),
                    "referer": self.headers.get("Referer"), "realIp": self.headers.get("X-Real-IP"),
                    "forwardedHost": self.headers.get("X-Forwarded-Host"),
                    "hasAuthorization": "Authorization" in self.headers}
            status = 401 if port == 2283 and self.path.startswith("/api/auth/login") else 200
            if port == 3125 and self.path.startswith("/api/"):
                status = 404
            print(json.dumps(body), flush=True)
        if self.command == "POST":
            self.rfile.read(int(self.headers.get("Content-Length", "0")))
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = respond
    do_POST = respond


def serve(port, address, cert=None, key=None):
    httpd = ThreadingHTTPServer((address, port), Handler)
    if cert:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cert, key)
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
    httpd.serve_forever()


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--weather", action="store_true")
    p.add_argument("--cert")
    p.add_argument("--key")
    args = p.parse_args()
    if args.weather:
        serve(443, "157.90.83.168", args.cert, args.key)
    else:
        for port in PORTS:
            threading.Thread(target=serve, args=(port, "127.0.0.1"), daemon=True).start()
        threading.Event().wait()

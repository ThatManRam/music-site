#!/usr/bin/python3

import json
import os
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

WEBROOT = "/usr/local/share/kiosk"
REQUEST_DIR = Path("/run/kiosk-vpn-request")
SESSION_REQUEST_DIR = Path("/run/kiosk-session-request")

# Status files written to /run (RAM) by root helpers.
STATUS_FILES = {
    "/vpn_status.json": (
        Path("/run/kiosk-status/vpn_status.json"),
        {"connected": False, "state": "unknown"},
    ),
    "/session_status.json": (
        Path("/run/kiosk-status/session.json"),
        {"active": False},
    ),
}
HOST = "127.0.0.1"
PORT = 8765

ALLOWED_ORIGINS = {
    f"http://127.0.0.1:{PORT}",
    f"http://localhost:{PORT}",
}


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=WEBROOT, **kwargs)

    def _json_response(self, status, payload):
        data = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_OPTIONS(self):
        # Intentionally do not enable CORS. External sites should not be able
        # to use the localhost VPN-control endpoint.
        self.send_error(403)

    def do_GET(self):
        status = STATUS_FILES.get(urlsplit(self.path).path)
        if status is None:
            super().do_GET()
            return

        path, fallback = status
        try:
            data = path.read_bytes()
        except OSError:
            self._json_response(503, fallback)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        path = urlsplit(self.path).path

        if path not in {"/api/vpn/switch", "/api/session/logout"}:
            self.send_error(404)
            return

        # Require a non-simple custom header. Cross-origin pages cannot send
        # this without a successful CORS preflight, which we reject above.
        if self.headers.get("X-Kiosk-Request") != "1":
            self._json_response(403, {"ok": False, "error": "Forbidden"})
            return

        origin = self.headers.get("Origin")
        if origin and origin not in ALLOWED_ORIGINS:
            self._json_response(403, {"ok": False, "error": "Bad origin"})
            return

        content_type = self.headers.get("Content-Type", "").split(";", 1)[0].strip()
        if content_type != "application/json":
            self._json_response(
                415,
                {"ok": False, "error": "application/json required"},
            )
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0

        if length <= 0 or length > 1024:
            self._json_response(400, {"ok": False, "error": "Bad request"})
            return

        try:
            payload = json.loads(self.rfile.read(length))
        except (json.JSONDecodeError, UnicodeDecodeError):
            self._json_response(400, {"ok": False, "error": "Invalid JSON"})
            return

        if not isinstance(payload, dict):
            self._json_response(400, {"ok": False, "error": "Bad request"})
            return

        if path == "/api/session/logout":
            self._request_logout(payload)
            return

        protocol = payload.get("protocol")

        if protocol not in {"tcp", "udp"}:
            self._json_response(
                400,
                {"ok": False, "error": "Protocol must be tcp or udp"},
            )
            return

        REQUEST_DIR.mkdir(mode=0o750, parents=True, exist_ok=True)

        # Keep only one request marker.
        for marker in ("tcp", "udp"):
            try:
                (REQUEST_DIR / marker).unlink()
            except FileNotFoundError:
                pass

        tmp = REQUEST_DIR / f".{protocol}.{os.getpid()}.tmp"
        tmp.write_text("switch\n", encoding="ascii")
        os.replace(tmp, REQUEST_DIR / protocol)

        self._json_response(
            202,
            {"ok": True, "protocol": protocol, "message": "Switch queued"},
        )

    def _request_logout(self, payload):
        if payload.get("confirm") is not True:
            self._json_response(400, {"ok": False, "error": "Confirmation required"})
            return

        # Picked up by kiosk-logout.path, which ends the session as root.
        SESSION_REQUEST_DIR.mkdir(mode=0o750, parents=True, exist_ok=True)
        tmp = SESSION_REQUEST_DIR / f".logout.{os.getpid()}.tmp"
        tmp.write_text("logout\n", encoding="ascii")
        os.replace(tmp, SESSION_REQUEST_DIR / "logout")

        self._json_response(202, {"ok": True, "message": "Logging out"})

    def log_request(self, code="-", size="-"):
        # Skip routine successful requests (the page polls status) to avoid
        # constant journal writes to the SD card. Errors are still logged.
        try:
            if int(code) < 400:
                return
        except (TypeError, ValueError):
            pass
        super().log_request(code, size)


if __name__ == "__main__":
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    server.serve_forever()

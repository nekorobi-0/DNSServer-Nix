import hmac
import os
import re
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


class DeployHandler(BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(5)
        super().setup()

    def do_POST(self):
        if self.path != "/deploy":
            self.send_error(404)
            return

        authorization = self.headers.get("Authorization", "").encode("latin-1")
        if not hmac.compare_digest(authorization, self.server.authorization):
            self.send_error(403)
            return

        if self.headers.get_all("Content-Length") != ["40"] or "Transfer-Encoding" in self.headers:
            self.send_error(400, "Expected a 40-byte commit SHA")
            return

        commit = self.rfile.read(40)
        if re.fullmatch(rb"[0-9a-f]{40}", commit) is None:
            self.send_error(400, "Invalid commit SHA")
            return

        pending = self.server.queue / "pending"
        temporary = pending.with_suffix(".tmp")
        try:
            with temporary.open("wb") as request:
                request.write(commit + b"\n")
                request.flush()
                os.fsync(request.fileno())
            temporary.replace(pending)
        except OSError as error:
            self.log_error("Could not queue deployment: %s", error)
            self.send_error(503)
            return

        self.send_response(202)
        self.send_header("Content-Length", "0")
        self.end_headers()


if __name__ == "__main__":
    token = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "token").read_bytes().strip()
    if not token:
        raise SystemExit("The deployment token is empty")

    with HTTPServer(("127.0.0.1", 8787), DeployHandler) as server:
        server.authorization = b"Bearer " + token
        server.queue = Path(os.environ["STATE_DIRECTORY"])
        server.serve_forever()

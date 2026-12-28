"""Run with the Linux client binary; no external server or player data needed."""
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


class Server(BaseHTTPRequestHandler):
    def reply(self, body):
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply({
            "/header": b'{"name":"Table","data_url":"data"}',
            "/data": b'[{"md5":"abc","level":"1"}]',
            "/abc": archive.getvalue(),
        }[self.path])

    def do_POST(self):
        assert self.path in ("/login", "/register")
        assert json.loads(self.rfile.read(int(self.headers["Content-Length"]))) == {
            "name": "player", "password": "test password"
        }
        self.reply(b'{"token":"test-token"}')

    def do_PUT(self):
        assert self.path == "/rivals/A%2FB"
        assert self.headers["Authorization"] == "Bearer test-token"
        self.reply(b"{}")


with tempfile.TemporaryDirectory() as tmp, HTTPServer(("127.0.0.1", 0), Server) as server:
    url = f"http://127.0.0.1:{server.server_port}"
    archive = io.BytesIO()
    with zipfile.ZipFile(archive, "w") as z:
        z.writestr("test.bms", "#TITLE Test\n")
    threading.Thread(target=server.serve_forever, daemon=True).start()
    cfg = Path(tmp, "actuon", "actuon", "config.json")
    cfg.parent.mkdir(parents=True)
    cfg.write_text(json.dumps({"roots": [tmp], "download_url": url + "/{md5}"}))

    def run(*args, ok=True):
        result = subprocess.run([sys.argv[1], *args], env={**os.environ, "XDG_DATA_HOME": tmp},
                                input=b"test password\n", stdout=subprocess.PIPE, timeout=10)
        assert (result.returncode == 0) == ok, (args, result)
        return result.stdout

    assert run("--version").startswith(b"actuon ")
    run("--invalid", ok=False)
    run("fetch-chart", "../bad", ok=False)
    run("fetch-chart", "abc")
    assert Path(tmp, "downloads/abc/test.bms").is_file()
    assert run("fetch-table", url + "/header") == b"1 songs, 0 courses\n"
    run("ir-login", "http://example.org", "player", ok=False)
    for command in ("ir-register", "ir-login"):
        run(command, url + "/", "player")
        assert json.loads(cfg.read_text())["ir_token"] == "test-token"
    run("ir-rival", "A/B")
    server.shutdown()

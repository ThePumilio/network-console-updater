"""Stands in for the vendor's download host (port 443), the local console (port 11443)
and a proxy of the network (port 3128)."""

import http.server
import pathlib
import select
import socket
import ssl
import subprocess
import threading

STATE = pathlib.Path("/fake")


def ping_status():
    """A console that is still starting leaves a number of pings unanswered."""
    remaining = STATE / "unanswered_pings"
    if remaining.exists() and (count := int(remaining.read_text())) > 0:
        remaining.write_text(str(count - 1))
        return 503
    return int((STATE / "ping_status").read_text())


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/api/ping":
            self.answer(ping_status(), b"")
        elif self.path == "/api/system":
            self.answer(200, b'{"name":"UOSSERVER"}')
        else:
            with open(STATE / "requests", "a") as log:
                log.write(self.path + "\n")
            if (STATE / "during_download").exists():
                subprocess.run(["bash", STATE / "during_download"], check=True)
            download = STATE / "www" / pathlib.Path(self.path).name
            if download.is_file():
                self.answer(200, download.read_bytes())
            else:
                self.answer(200, b"not the expected file")

    def answer(self, status, body):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *arguments):
        pass


class Proxy(http.server.BaseHTTPRequestHandler):
    def do_CONNECT(self):
        with open(STATE / "proxy_log", "a") as log:
            log.write(self.path + "\n")
        host, port = self.path.split(":")
        with socket.create_connection((host, int(port))) as upstream:
            self.send_response(200)
            self.end_headers()
            peers = {self.connection: upstream, upstream: self.connection}
            while True:
                for source in select.select(list(peers), [], [])[0]:
                    block = source.recv(65536)
                    if not block:
                        return
                    peers[source].sendall(block)

    def log_message(self, *arguments):
        pass


def server(port):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("/etc/test-console.crt", "/etc/test-console.key")
    listener = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    listener.socket = context.wrap_socket(listener.socket, server_side=True)
    return listener


proxy = http.server.ThreadingHTTPServer(("127.0.0.1", 3128), Proxy)
threading.Thread(target=proxy.serve_forever, daemon=True).start()
threading.Thread(target=server(443).serve_forever, daemon=True).start()
server(11443).serve_forever()

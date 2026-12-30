#!/usr/bin/env python3
"""Minimal HTTP backend used by Lab03 to return a label, path, and Host header."""
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


def make_handler(label: str):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            body = f"backend={label}\npath={self.path}\nhost={self.headers.get('Host', '')}\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):
            sys.stdout.write(f"[{label}] " + (fmt % args) + "\n")
            sys.stdout.flush()

    return Handler


if __name__ == "__main__":
    port = int(sys.argv[1])
    label = sys.argv[2]
    HTTPServer(("127.0.0.1", port), make_handler(label)).serve_forever()

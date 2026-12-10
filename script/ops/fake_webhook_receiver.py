#!/usr/bin/env python3
"""Local fake messenger webhook for testing script/ops alerts. Never a real webhook.

Usage: fake_webhook_receiver.py <port-file> <received-file>

Listens on 127.0.0.1 on a free port and writes that port to <port-file>.
Each POST body is appended to <received-file> as one line, and its request
path to <received-file>.paths, then answered 200.
POSTs to a path starting with /fail are not recorded and are answered 500,
and to /redirect are not recorded and are answered 302, so a test can make a
send fail.
"""

import http.server
import os
import sys


def main():
    port_file, received_file = sys.argv[1], sys.argv[2]

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            if self.path.startswith("/fail"):
                self.send_response(500)
            elif self.path.startswith("/redirect"):
                self.send_response(302)
                self.send_header("Location", "/hook")
            else:
                with open(received_file, "ab") as f:
                    f.write(body.replace(b"\n", b" ") + b"\n")
                with open(received_file + ".paths", "a") as f:
                    f.write(self.path + "\n")
                self.send_response(200)
            self.end_headers()

        def log_message(self, format, *args):
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    with open(port_file + ".tmp", "w") as f:
        f.write(str(server.server_address[1]))
    # Rename so a reader never sees a half-written port.
    os.replace(port_file + ".tmp", port_file)
    server.serve_forever()


if __name__ == "__main__":
    main()

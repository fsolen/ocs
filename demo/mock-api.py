"""Mock OpenShift API endpoints for the ocs demo: answers /readyz for every api.<cluster>.demo host."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        body = b'ok'
        self.send_response(200)
        self.send_header('Content-Type', 'text/plain')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


if __name__ == '__main__':
    # Bound to 127.0.0.1 only: hosts mapped to 127.0.0.2 look "down".
    ThreadingHTTPServer(('127.0.0.1', 6443), Handler).serve_forever()

"""Mock endpoints for the ocs demo.

- /readyz (any path) for every api.<cluster>.demo host
- /.well-known/oauth-authorization-server: issuer of the cluster's OAuth (dev-02: custom route)
- mirror.demo: /pub/openshift-v4/clients/ocp/<ver>/openshift-{client,install}-linux-<ver>.tar.gz
"""

import io
import json
import re
import tarfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MIRROR = re.compile(r'^/pub/openshift-v4/clients/ocp/(?P<ver>\d+\.\d+\.\d+)/'
                    r'openshift-(?P<kind>client|install)-linux(?:-arm64)?-(?P=ver)\.tar\.gz$')


def _tarball(files):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w:gz') as tar:
        for name, body, mode in files:
            data = body.encode()
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = mode
            tar.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def _mirror(ver, kind):
    if kind == 'client':
        # wraps the demo's mock oc, reporting the downloaded client version
        oc = f'#!/bin/sh\nOCS_MOCK_CLIENT={ver} exec /usr/bin/oc "$@"\n'
        return _tarball([('oc', oc, 0o755), ('kubectl', oc, 0o755), ('README.md', 'mock\n', 0o644)])
    inst = (f'#!/bin/sh\necho "openshift-install {ver} (mock)"\n'
            'case "$1 $2" in "create cluster"|"create manifests"|"create ignition-configs"|"agent create")'
            ' echo "INFO mock: $* — nothing is installed in the demo";; esac\n')
    return _tarball([('openshift-install', inst, 0o755), ('README.md', 'mock\n', 0o644)])


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        m = MIRROR.match(self.path)
        if m:
            body, ctype = _mirror(m['ver'], m['kind']), 'application/gzip'
        elif self.path == '/.well-known/oauth-authorization-server':
            host = (self.headers.get('Host') or '').split(':')[0]
            cluster = host[4:-5] if host.startswith('api.') and host.endswith('.demo') else ''
            issuer = ('http://sso.dev-02.demo:443' if cluster == 'dev-02'
                      else f'http://oauth-openshift.apps.{cluster}.demo:443')
            body, ctype = json.dumps({'issuer': issuer}).encode(), 'application/json'
        elif self.path.startswith('/pub/'):
            self.send_error(404)
            return
        else:
            body, ctype = b'ok', 'text/plain'
        self.send_response(200)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


if __name__ == '__main__':
    import threading
    # Bound to 127.0.0.1 only: hosts mapped to 127.0.0.2 look "down".
    # 6443 = API, 443 = OAuth (oauth-openshift.apps.<cluster>.demo/healthz)
    oauth = ThreadingHTTPServer(('127.0.0.1', 443), Handler)
    threading.Thread(target=oauth.serve_forever, daemon=True).start()
    ThreadingHTTPServer(('127.0.0.1', 6443), Handler).serve_forever()

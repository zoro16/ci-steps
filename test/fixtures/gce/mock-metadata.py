"""Minimal GCE metadata server for one VM, for testing deploy/gce and its agent.
VM side (the agent): GET instance/attributes/?recursive=true&wait_for_change=true&last_etag=..., PUT
instance/guest-attributes/<ns>/<key>, GET instance/service-accounts/default/token.
API side (the gcloud stub): POST /admin/attributes/<key> sets an attribute, GET /admin/guest/<ns>/<key> answers like
`gcloud compute instances get-guest-attributes --format json`. Usage: mock-metadata.py PORT"""
import http.server
import json
import sys
import threading
import urllib.parse

attributes, guest, etag = {}, {}, 1
changed = threading.Condition()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, obj, headers=()):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        return self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(url.query))
        p = url.path
        if p.startswith("/computeMetadata/") and self.headers.get("Metadata-Flavor") != "Google":
            return self.reply(403, {"error": "Missing Metadata-Flavor:Google header"})
        if p == "/computeMetadata/v1/instance/attributes/":
            with changed:
                if q.get("wait_for_change") == "true" and q.get("last_etag") == str(etag):
                    changed.wait(timeout=min(float(q.get("timeout_sec", 30)), 30))
                return self.reply(200, attributes, [("ETag", str(etag))])
        if p == "/computeMetadata/v1/instance/service-accounts/default/token":
            return self.reply(200, {"access_token": "mock-token", "expires_in": 3600, "token_type": "Bearer"})
        if p.startswith("/admin/guest/"):
            ns, key = p[len("/admin/guest/"):].split("/", 1)
            v = guest.get((ns, key))
            return self.reply(200, [] if v is None else [{"namespace": ns, "key": key, "value": v}])
        self.reply(404 if p.startswith("/computeMetadata/") else 200, {})

    def do_PUT(self):
        p = urllib.parse.urlparse(self.path).path
        prefix = "/computeMetadata/v1/instance/guest-attributes/"
        if not p.startswith(prefix) or self.headers.get("Metadata-Flavor") != "Google":
            return self.reply(404, {})
        ns, key = p[len(prefix):].split("/", 1)
        guest[(ns, key)] = self.body()
        self.reply(200, {})

    def do_POST(self):
        global etag
        p = urllib.parse.urlparse(self.path).path
        if not p.startswith("/admin/attributes/"):
            return self.reply(404, {})
        with changed:
            attributes[p[len("/admin/attributes/"):]] = self.body()
            etag += 1
            changed.notify_all()
        self.reply(200, {})


http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()

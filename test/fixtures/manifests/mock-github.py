"""Minimal GitHub pulls API for testing deploy/manifests mode pr: the first POST opens a pull request, later ones
answer 422 (already exists) like GitHub, and GET lists it. It also stands in for chat webhooks: POST /hooks/<name>
answers 200 (500 for /hooks/fail). Each request body is appended to the file in argv[2]."""
import http.server
import json
import sys
from urllib.parse import parse_qs, urlparse

URL = "https://github.example/o/manifests/pull/1"
posts = 0


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        global posts
        body = self.rfile.read(int(self.headers["Content-Length"]))
        with open(sys.argv[2], "a") as f:
            f.write(json.dumps({"path": self.path, "auth": self.headers.get("Authorization"), "body": json.loads(body)}) + "\n")
        if self.path.startswith("/hooks/"):
            return self.reply(500 if self.path == "/hooks/fail" else 200, {})
        posts += 1
        if posts == 1:
            self.reply(201, {"html_url": URL})
        else:
            self.reply(422, {"message": "A pull request already exists"})

    def do_GET(self):
        # GitHub filters on ?head=<owner>:<branch> and names each pull request's branch in head.ref.
        head = parse_qs(urlparse(self.path).query).get("head", [""])[0]
        self.reply(200, [{"html_url": URL, "head": {"ref": head.partition(":")[2]}}])


http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()

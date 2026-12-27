#!/usr/bin/env python3
"""Stub of the Forgejo / Gitea API (/api/v1) for test/forgejo.sh: releases (by tag, create, assets) and pulls
(create, list); plus GitHub's code scanning analyses list under /gh, as a public repository (org/public), one with
nothing uploaded yet (org/fresh) and a private one without GitHub Code Security (org/private) answer it.
Token "forgejo-token". Usage: stub.py PORT."""
import json, re, sys
from urllib.parse import parse_qs
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
S = {"releases": {}, "pulls": []}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, obj=None):
        data = json.dumps(obj).encode() if obj is not None else b""
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self, m):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        path, _, query = self.path.partition("?")
        if path == "/_state":
            return self.send(200, S)
        if self.headers.get("Authorization") not in ("token forgejo-token", "Bearer forgejo-token"):
            return self.send(401, {"message": "user does not exist"})
        mc = re.match(r"^/gh/repos/([^/]+/[^/]+)/code-scanning/analyses$", path)
        if mc:
            return {"org/public": lambda: self.send(200, []),
                    "org/fresh": lambda: self.send(404, {"message": "no analysis found"}),
                    }.get(mc.group(1), lambda: self.send(403, {
                        "message": "Advanced Security must be enabled for this repository to use code scanning."}))()
        mr = re.match(r"^/api/v1/repos/([^/]+/[^/]+)/(.*)$", path)
        if not mr:
            return self.send(404, {"message": "not found"})
        repo, rest = mr.groups()
        if m == "GET" and rest.startswith("releases/tags/"):
            r = S["releases"].get(rest[len("releases/tags/"):])
            return self.send(200, r) if r else self.send(404, {"message": "release not found"})
        if m == "POST" and rest == "releases":
            b = json.loads(raw)
            if b["tag_name"] in S["releases"]:
                return self.send(409, {"message": "release already exists"})
            r = {"id": len(S["releases"]) + 1, "tag_name": b["tag_name"], "target_commitish": b["target_commitish"],
                 "draft": b["draft"], "prerelease": b["prerelease"], "assets": [],
                 "html_url": f"http://127.0.0.1:{PORT}/{repo}/releases/tag/{b['tag_name']}"}
            S["releases"][b["tag_name"]] = r
            return self.send(201, r)
        ma = re.match(r"^releases/(\d+)/assets$", rest)
        if m == "POST" and ma:
            name = parse_qs(query).get("name", [None])[0]
            if b'name="attachment"' not in raw:
                return self.send(422, {"message": "no attachment field"})
            for r in S["releases"].values():
                if r["id"] == int(ma.group(1)):
                    r["assets"].append(name)
                    return self.send(201, {"name": name})
            return self.send(404, {"message": "release not found"})
        if m == "POST" and rest == "pulls":
            b = json.loads(raw)
            if any(p["head"]["ref"] == b["head"] and p["state"] == "open" for p in S["pulls"]):
                return self.send(409, {"message": "pull request already exists for these targets"})
            p = {"number": len(S["pulls"]) + 1, "state": "open", "head": {"ref": b["head"]}, "base": {"ref": b["base"]},
                 "html_url": f"http://127.0.0.1:{PORT}/{repo}/pulls/{len(S['pulls']) + 1}"}
            S["pulls"].append(p)
            return self.send(201, p)
        if m == "GET" and rest == "pulls":
            return self.send(200, [p for p in S["pulls"] if p["state"] == "open"])
        return self.send(404, {"message": f"stub: no route {m} {path}"})

    do_GET = lambda self: self.handle_any("GET")
    do_POST = lambda self: self.handle_any("POST")


ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()

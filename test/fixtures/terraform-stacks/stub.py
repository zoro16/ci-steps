#!/usr/bin/env python3
"""Stub for test/terraform-stacks.sh: the GitHub API that deploy/terraform uses (pull requests of a commit, their
commits and reviews, pushes to a branch, what a user may do, issue comments: list, create, update; 100 a page), the Actions OIDC token request (/oidc) and STS
AssumeRoleWithWebIdentity (/sts/): roles listed in "open_roles" hand out credentials, "...:role/broken" is a 500,
any other is AccessDenied. POST /_state replaces pulls, commits, activity, permissions, reviews, comments and
open_roles; GET /_state shows them.
Token "test-token". Usage: stub.py PORT."""
import json, re, sys
from urllib.parse import parse_qs, unquote
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
S = {"pulls": {}, "commits": {}, "activity": {}, "permissions": {}, "reviews": {}, "comments": {}, "open_roles": [], "next_id": 1, "sts_calls": []}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, obj=None, raw=None, ctype="application/json"):
        data = raw if raw is not None else (json.dumps(obj).encode() if obj is not None else b"")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def page(self, items, query):
        q = parse_qs(query)
        per, n = int(q.get("per_page", ["30"])[0]), int(q.get("page", ["1"])[0])
        return self.send(200, items[(n - 1) * per: n * per])

    def handle_any(self, m):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        path, _, query = self.path.partition("?")
        if path == "/_state":
            if m == "POST":
                S.update(json.loads(raw))
            return self.send(200, S)
        if path == "/sts/" and m == "POST":
            f = {k: v[0] for k, v in parse_qs(raw.decode()).items()}
            S["sts_calls"].append({k: f.get(k) for k in ("Action", "RoleArn", "WebIdentityToken")})
            if f.get("Action") != "AssumeRoleWithWebIdentity" or not f.get("WebIdentityToken"):
                return self.send(400, raw=b"<ErrorResponse><Error><Code>InvalidAction</Code></Error></ErrorResponse>", ctype="text/xml")
            if f.get("RoleArn", "").endswith(":role/broken"):
                return self.send(500, raw=b"<ErrorResponse><Error><Code>InternalFailure</Code></Error></ErrorResponse>", ctype="text/xml")
            if f.get("RoleArn") in S["open_roles"]:
                return self.send(200, raw=b"<AssumeRoleWithWebIdentityResponse><AssumeRoleWithWebIdentityResult><Credentials>"
                                 b"<AccessKeyId>ASIASECRETKEY</AccessKeyId><SecretAccessKey>do-not-print</SecretAccessKey>"
                                 b"</Credentials></AssumeRoleWithWebIdentityResult></AssumeRoleWithWebIdentityResponse>", ctype="text/xml")
            return self.send(403, raw=b"<ErrorResponse><Error><Type>Sender</Type><Code>AccessDenied</Code><Message>Not authorized to "
                             b"perform sts:AssumeRoleWithWebIdentity</Message></Error></ErrorResponse>", ctype="text/xml")
        if path == "/oidc":
            if self.headers.get("Authorization") != "bearer req-token":
                return self.send(401, {"message": "bad request token"})
            return self.send(200, {"value": "header.payload-for-" + parse_qs(query).get("audience", ["?"])[0] + ".sig"})
        if self.headers.get("Authorization") != "Bearer test-token":
            return self.send(401, {"message": "Bad credentials"})
        r = re.match(r"^/repos/o/r/(.*)$", path)
        if not r:
            return self.send(404, {"message": "Not Found"})
        rest = r.group(1)
        mc = re.match(r"^commits/([0-9a-f]{40})/pulls$", rest)
        if mc and m == "GET":
            return self.send(200, [p for p in S["pulls"].values() if mc.group(1) in (p.get("merge_commit_sha"), p["head"]["sha"])])
        mr = re.match(r"^pulls/(\d+)/reviews$", rest)
        if mr and m == "GET":
            return self.page(S["reviews"].get(mr.group(1), []), query)
        mk = re.match(r"^pulls/(\d+)/commits$", rest)
        if mk and m == "GET":
            return self.page(S["commits"].get(mk.group(1), []), query)
        if rest == "activity" and m == "GET":
            return self.send(200, S["activity"].get(parse_qs(query).get("ref", [""])[0], []))
        mp = re.match(r"^collaborators/([^/]+)/permission$", rest)
        if mp and m == "GET":
            p = S["permissions"].get(unquote(mp.group(1)))
            return self.send(200, {"permission": p}) if p else self.send(404, {"message": "Not Found"})
        mi = re.match(r"^issues/(\d+)/comments$", rest)
        if mi and m == "GET":
            return self.page(S["comments"].get(mi.group(1), []), query)
        if mi and m == "POST":
            c = {"id": S["next_id"], "user": {"login": "github-actions[bot]"}, "body": json.loads(raw)["body"],
                 "updated_at": "2026-12-27T00:00:%02dZ" % (S["next_id"] % 60)}
            S["next_id"] += 1
            S["comments"].setdefault(mi.group(1), []).append(c)
            return self.send(201, c)
        mu = re.match(r"^issues/comments/(\d+)$", rest)
        if mu and m == "PATCH":
            for cs in S["comments"].values():
                for c in cs:
                    if c["id"] == int(mu.group(1)):
                        c["body"] = json.loads(raw)["body"]
                        return self.send(200, c)
            return self.send(404, {"message": "Not Found"})
        return self.send(404, {"message": "Not Found"})

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_PATCH(self):
        self.handle_any("PATCH")


ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()

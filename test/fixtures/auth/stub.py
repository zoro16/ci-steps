"""Stand-in for the services lib/auth.sh talks to, for test/logins.sh. Usage: stub.py PORT.

/oidc            the Actions OIDC endpoint: bearer "req-token" gets {"value": JWT}, the JWT's aud is ?audience=
/aws/            STS AssumeRoleWithWebIdentity (form): role/ok and role/throttle (Throttling twice, then ok) get
                 credentials, role/broken is a 500, any other role AccessDenied
/google/sts      Google STS token exchange (form), for provider .../providers/gh only
/google/iamc/... generateAccessToken for a service account; denied@... is refused
/gke/...         a GKE cluster, for the impersonated or federated token
/nuget/token     nuget.org trusted publishing; username "wrong" is refused
/rubygems/...    RubyGems exchange_token and api_key_roles/<role>/assume_role
/crates/...      crates.io trusted publishing: POST a token, DELETE revokes it
GET /_calls      every request so far: method, path, headers that matter, the parsed body.
Error bodies carry "do-not-print", which the tests require never to appear in a log."""
import base64, json, re, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PORT = int(sys.argv[1])
CALLS, THROTTLED = [], {}
PROVIDER = "projects/123/locations/global/workloadIdentityPools/pool/providers/gh"


def b64(obj):
    return base64.urlsafe_b64encode(json.dumps(obj).encode()).decode().rstrip("=")


def jwt(aud):
    return b64({"alg": "RS256"}) + "." + b64({"sub": "repo:o/r:ref:refs/heads/main", "aud": aud, "repository": "o/r", "environment": "prod",
                                             **({"job_workflow_ref": "zoro16/ci-steps/.github/workflows/dotnet.yml@refs/tags/v1"} if "nuget" in aud else {})}) + ".sig"


def aud_of(token):
    try:
        p = token.split(".")[1]
        return json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))["aud"]
    except Exception:
        return None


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

    def bearer(self):
        a = self.headers.get("Authorization") or ""
        return a[7:] if a.lower().startswith("bearer ") else None

    def handle_any(self, method):
        u = urlparse(self.path)
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n).decode() if n else ""
        ctype = self.headers.get("Content-Type") or ""
        body = {k: v[0] for k, v in parse_qs(raw).items()} if "form" in ctype else (json.loads(raw) if raw else None)
        if u.path != "/_calls":
            CALLS.append({"method": method, "path": u.path, "query": u.query, "bearer": self.bearer(), "body": body,
                          "ua": self.headers.get("User-Agent"), "ctype": ctype})
        p = u.path
        if p == "/_calls":
            return self.send(200, CALLS)
        if p == "/oidc":
            scheme, _, cred = (self.headers.get("Authorization") or "").partition(" ")
            if scheme.lower() != "bearer" or cred != "req-token":
                return self.send(401, {"message": "bad request token"})
            return self.send(200, {"value": jwt(parse_qs(u.query).get("audience", [""])[0])})
        if p == "/aws/" and method == "POST":
            f = body or {}
            if f.get("Action") != "AssumeRoleWithWebIdentity" or f.get("Version") != "2011-06-15" or not f.get("RoleSessionName") \
                    or not f.get("DurationSeconds") or aud_of(f.get("WebIdentityToken", "")) != "sts.amazonaws.com":
                return self.send(400, raw=b"<ErrorResponse><Error><Code>InvalidParameterValue</Code><Message>bad request do-not-print</Message></Error></ErrorResponse>", ctype="text/xml")
            role = f.get("RoleArn", "")
            if role.endswith(":role/broken"):
                return self.send(500, raw=b"<ErrorResponse><Error><Code>InternalFailure</Code></Error></ErrorResponse>", ctype="text/xml")
            if role.endswith(":role/throttle") and THROTTLED.get(role, 0) < 2:
                THROTTLED[role] = THROTTLED.get(role, 0) + 1
                return self.send(400, raw=b"<ErrorResponse><Error><Type>Sender</Type><Code>Throttling</Code><Message>Rate exceeded</Message></Error></ErrorResponse>", ctype="text/xml")
            if role.endswith(":role/ok") or role.endswith(":role/throttle"):
                acct = role.split(":")[4]
                xml = ("<AssumeRoleWithWebIdentityResponse xmlns=\"https://sts.amazonaws.com/doc/2011-06-15/\">\n"
                       "  <AssumeRoleWithWebIdentityResult>\n    <AssumedRoleUser>\n"
                       f"      <Arn>arn:aws:sts::{acct}:assumed-role/{role.split('/')[-1]}/{f['RoleSessionName']}</Arn>\n"
                       "      <AssumedRoleId>AROAEXAMPLE:x</AssumedRoleId>\n    </AssumedRoleUser>\n    <Credentials>\n"
                       "      <AccessKeyId>ASIATESTKEY</AccessKeyId>\n      <SecretAccessKey>secret+/key=</SecretAccessKey>\n"
                       "      <SessionToken>session+/token==</SessionToken>\n      <Expiration>2026-12-27T12:00:00Z</Expiration>\n"
                       "    </Credentials>\n  </AssumeRoleWithWebIdentityResult>\n</AssumeRoleWithWebIdentityResponse>\n")
                return self.send(200, raw=xml.encode(), ctype="text/xml")
            return self.send(403, raw=b"<ErrorResponse><Error><Type>Sender</Type><Code>AccessDenied</Code><Message>Not authorized to perform sts:AssumeRoleWithWebIdentity</Message></Error></ErrorResponse>", ctype="text/xml")
        if p == "/google/sts" and method == "POST":
            f = body or {}
            ok = (f.get("grant_type") == "urn:ietf:params:oauth:grant-type:token-exchange"
                  and f.get("requested_token_type") == "urn:ietf:params:oauth:token-type:access_token"
                  and f.get("subject_token_type") == "urn:ietf:params:oauth:token-type:jwt"
                  and f.get("scope") == "https://www.googleapis.com/auth/cloud-platform")
            if not ok:
                return self.send(400, {"error": "invalid_request", "error_description": "bad exchange", "x": "do-not-print"})
            if f.get("audience") != "//iam.googleapis.com/" + PROVIDER or aud_of(f.get("subject_token", "")) != "https://iam.googleapis.com/" + PROVIDER:
                return self.send(400, {"error": "invalid_target", "error_description": "The target service indicated by the \"audience\" parameters is invalid.", "x": "do-not-print"})
            return self.send(200, {"access_token": "federated-token", "issued_token_type": "urn:ietf:params:oauth:token-type:access_token", "token_type": "Bearer", "expires_in": 3600})
        m = re.match(r"^/google/iamc/projects/-/serviceAccounts/([^/:]+):generateAccessToken$", p)
        if m and method == "POST":
            if self.bearer() != "federated-token" or body != {"scope": ["https://www.googleapis.com/auth/cloud-platform"], "lifetime": "3600s"}:
                return self.send(401, {"error": {"code": 401, "message": "bad request", "status": "UNAUTHENTICATED"}})
            if m.group(1).startswith("denied@"):
                return self.send(403, {"error": {"code": 403, "message": "Permission 'iam.serviceAccounts.getAccessToken' denied on resource (or it may not exist).", "status": "PERMISSION_DENIED", "x": "do-not-print"}})
            return self.send(200, {"accessToken": "sa-token", "expireTime": "2026-12-27T12:00:00Z"})
        m = re.match(r"^/gke/projects/([^/]+)/locations/([^/]+)/clusters/([^/]+)$", p)
        if m and method == "GET":
            if self.bearer() not in ("sa-token", "federated-token"):
                return self.send(401, {"error": {"code": 401, "message": "Request had invalid authentication credentials."}})
            if m.group(3) != "web":
                return self.send(404, {"error": {"code": 404, "message": f"Not found: projects/{m.group(1)}/locations/{m.group(2)}/clusters/{m.group(3)}."}})
            return self.send(200, {"name": "web", "endpoint": "203.0.113.10",
                                   "masterAuth": {"clusterCaCertificate": base64.b64encode(b"-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----\n").decode()}})
        if p == "/nuget/token" and method == "POST":
            if aud_of(self.bearer() or "") != "https://www.nuget.org" or not body or body.get("tokenType") != "ApiKey":
                return self.send(400, {"error": "bad request", "x": "do-not-print"})
            if body.get("username") == "wrong":
                return self.send(401, {"error": "No matching trust policy owned by user 'wrong' was found.", "x": "do-not-print"})
            return self.send(200, {"apiKey": "nuget-key", "expires": "2026-12-27T12:00:00Z"})
        m = re.match(r"^/rubygems/api/v1/oidc/(trusted_publisher/exchange_token|api_key_roles/([^/]+)/assume_role)$", p)
        if m and method == "POST":
            if not body or aud_of(body.get("jwt", "")) != "rubygems.org":
                return self.send(422, {"error": "bad jwt", "x": "do-not-print"})
            if m.group(2) and m.group(2) != "rg_oidc_akr_good":
                return self.send(404, {"error": "No valid role found", "x": "do-not-print"})
            return self.send(201, {"rubygems_api_key": "rg-key", "name": "ci", "scopes": ["push_rubygem"]})
        if p == "/crates/api/v1/trusted_publishing/tokens":
            if method == "POST":
                if not body or aud_of(body.get("jwt", "")) != f"127.0.0.1:{PORT}":
                    return self.send(400, {"errors": [{"detail": "No Trusted Publishing config found for repository `o/r`."}], "x": "do-not-print"})
                return self.send(200, {"token": "cio-token"})
            if method == "DELETE":
                return self.send(204) if self.bearer() == "cio-token" else self.send(401, {"errors": [{"detail": "bad token"}]})
        return self.send(404, {"message": "Not Found"})

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_DELETE(self):
        self.handle_any("DELETE")


ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()

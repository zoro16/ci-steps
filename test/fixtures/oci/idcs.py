"""Stub of an OCI IAM identity domain's token exchange, and of GitHub's OIDC token endpoint, for test/oci.sh.

  python3 -I idcs.py PORT CERT KEY LOG

HTTPS on 127.0.0.1:PORT.
  GET  /oidc?audience=A          -> {"value": "<a JWT for audience A>"}  (ACTIONS_ID_TOKEN_REQUEST_URL)
  POST /oauth2/v1/token          RFC 8693 exchange for a UPST. Basic auth must be ci-client:ci-secret, the form
                                 must ask for urn:oci:token-type:oci-upst with a jwt subject_token this stub issued,
                                 and public_key must be base64 DER. Answers {"token": "<UPST>"}.
Each request is appended to LOG as one JSON line: path, form, auth, and whether public_key decoded.
"""
import base64
import json
import ssl
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

port, cert, key, log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
CLIENT = "Basic " + base64.b64encode(b"ci-client:ci-secret").decode()


def b64url(data):
    return base64.urlsafe_b64encode(json.dumps(data).encode()).decode().rstrip("=")


def jwt(claims):
    return b64url({"alg": "RS256", "typ": "JWT"}) + "." + b64url(claims) + ".c2ln"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def record(self, entry):
        with open(log, "a") as f:
            f.write(json.dumps(entry) + "\n")

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        if url.path != "/oidc":
            return self.reply(404, {"error": "not_found"})
        q = urllib.parse.parse_qs(url.query)
        aud = q.get("audience", ["https://github.com/acme"])[0]
        self.record({"path": "/oidc", "audience": aud, "auth": self.headers.get("Authorization", "")})
        self.reply(200, {"value": jwt({"iss": "https://token.actions.githubusercontent.com", "aud": aud,
                                       "sub": "repo:acme/app:ref:refs/heads/main"})})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        form = {k: v[0] for k, v in urllib.parse.parse_qs(self.rfile.read(length).decode()).items()}
        entry = {"path": self.path, "form": form, "auth": self.headers.get("Authorization", "")}
        try:
            der = base64.b64decode(form.get("public_key", ""), validate=True)
            entry["public_key_der"] = len(der) > 200 and der[0] == 0x30
        except ValueError:
            entry["public_key_der"] = False
        self.record(entry)
        if self.path != "/oauth2/v1/token":
            return self.reply(404, {"error": "not_found"})
        if entry["auth"] != CLIENT:
            return self.reply(401, {"error": "invalid_client", "error_description": "Client authentication failed."})
        if (form.get("grant_type") != "urn:ietf:params:oauth:grant-type:token-exchange"
                or form.get("requested_token_type") != "urn:oci:token-type:oci-upst"
                or form.get("subject_token_type") != "jwt" or not entry["public_key_der"]):
            return self.reply(400, {"error": "invalid_request", "error_description": "bad token exchange request"})
        try:
            claims = json.loads(base64.urlsafe_b64decode(form["subject_token"].split(".")[1] + "=="))
        except (KeyError, IndexError, ValueError):
            claims = {}
        if claims.get("iss") != "https://token.actions.githubusercontent.com" or claims.get("aud") == "untrusted":
            return self.reply(400, {"error": "invalid_grant", "error_description": "No matching identity propagation trust."})
        self.reply(200, {"token": jwt({"sub": "ci-service-user", "exp": int(time.time()) + 3600,
                                       "jwk": form["public_key"][:16]})})


server = HTTPServer(("127.0.0.1", port), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
server.socket = ctx.wrap_socket(server.socket, server_side=True)
server.serve_forever()

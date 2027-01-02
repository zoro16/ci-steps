#!/usr/bin/env python3
"""Stub of the Google Play Developer, App Store Connect and AppGallery Connect APIs for test/stores.sh.

Only what release/google-play, release/app-store and release/appgallery call, with the state they rely on: tokens
whose JWT signatures are checked (openssl, against STUB_SA_PUBKEY / STUB_ASC_PUBKEY), uploads kept across runs (so
a re-run finds them), processing that takes a few polls, and the AppGallery retry codes. Every call is appended to
STUB_LOG as a JSON line. Usage: stub.py PORT.
"""
import base64, hashlib, json, os, re, subprocess, sys, tempfile, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

LOG = os.environ.get("STUB_LOG", "/dev/null")
PORT = int(sys.argv[1])
BASE = f"http://127.0.0.1:{PORT}"
lock = threading.Lock()
S = {  # state
    "play_edits": {}, "play_bundles": {}, "play_tracks": {}, "play_next_code": int(os.environ.get("STUB_PLAY_CODE", "103")),
    "asc_uploads": {}, "asc_files": {},
    "asc_builds": {"b66": {"version": "1.4.0", "build": "66", "state": "INVALID", "polls": 0}, "mac": {"version": "1.4.0", "build": "103", "state": "VALID", "polls": 9, "platform": "MAC_OS"}}, "asc_versions": {}, "asc_submissions": {}, "asc_groups": {"g1": "Internal QA", "g2": "Partners"},
    "agc_objects": {}, "agc_pkgs": {}, "agc_submit_tries": 0, "agc_submitted": [],
}


def b64d(x):
    return base64.urlsafe_b64decode(x + "=" * (-len(x) % 4))


def verify_jwt(tok, pubkey, alg):
    h, p, s = tok.split(".")
    sig = b64d(s)
    if alg == "ES256":
        if len(sig) != 64:
            return None
        def der_int(v):
            b = v.to_bytes((v.bit_length() + 8) // 8 or 1, "big")
            return b"\x02" + bytes([len(b)]) + b
        body = der_int(int.from_bytes(sig[:32], "big")) + der_int(int.from_bytes(sig[32:], "big"))
        sig = b"\x30" + bytes([len(body)]) + body
    with tempfile.TemporaryDirectory() as d:
        open(d + "/data", "wb").write(f"{h}.{p}".encode())
        open(d + "/sig", "wb").write(sig)
        r = subprocess.run(["openssl", "dgst", "-sha256", "-verify", pubkey, "-signature", d + "/sig", d + "/data"], capture_output=True)
    if r.returncode != 0:
        return None
    return json.loads(b64d(h)), json.loads(b64d(p))


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, obj=None, raw=None):
        data = raw if raw is not None else (json.dumps(obj).encode() if obj is not None else b"")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def handle_any(self, method):
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        raw = self.body()
        with open(LOG, "a") as f:
            f.write(json.dumps({"method": method, "path": u.path, "query": q, "size": len(raw),
                                "auth": bool(self.headers.get("Authorization"))}) + "\n")
        with lock:
            try:
                return self.route(method, u.path, q, raw)
            except Exception as e:  # a bug in the stub, or a request it doesn't know
                return self.send(500, {"error": {"message": f"stub: {type(e).__name__}: {e}"}})

    do_GET = lambda self: self.handle_any("GET")
    do_POST = lambda self: self.handle_any("POST")
    do_PUT = lambda self: self.handle_any("PUT")
    do_PATCH = lambda self: self.handle_any("PATCH")
    do_DELETE = lambda self: self.handle_any("DELETE")

    def bearer(self):
        a = self.headers.get("Authorization", "")
        return a[7:] if a.startswith("Bearer ") else None

    # ---------------------------------------------------------------- routes
    def route(self, m, path, q, raw):
        if path == "/_state" and m == "POST":  # the test sets the stage
            S.update(json.loads(raw))
            return self.send(204)
        if path == "/_state":  # for the test's assertions
            keep = lambda v: {k: x for k, x in v.items() if k != "data"} if isinstance(v, dict) else v
            st = {k: ({i: keep(x) for i, x in v.items()} if isinstance(v, dict) else v) for k, v in S.items() if k not in ("asc_files",)}
            return self.send(200, st)
        if path == "/token":
            return self.play_token(raw)
        if path.startswith("/androidpublisher/") or path.startswith("/upload/androidpublisher/"):
            if self.bearer() != "play-token":
                return self.send(401, {"error": {"message": "Request had invalid authentication credentials."}})
            return self.play(m, path, q, raw)
        if path.startswith("/v1/") or path.startswith("/asc-upload/"):
            if path.startswith("/v1/"):
                tok = self.bearer()
                ok = tok and verify_jwt(tok, os.environ["STUB_ASC_PUBKEY"], "ES256")
                if not ok or ok[1].get("aud") != "appstoreconnect-v1" or ok[0].get("kid") != os.environ.get("STUB_ASC_KID"):
                    return self.send(401, {"errors": [{"status": "401", "title": "NOT_AUTHORIZED", "detail": "bad token"}]})
                if ok[1]["exp"] - ok[1]["iat"] > 1200:
                    return self.send(401, {"errors": [{"status": "401", "detail": "token lifetime over 20 minutes"}]})
            return self.asc(m, path, q, raw)
        if path.startswith("/api/") or path.startswith("/obs/"):
            return self.agc(m, path, q, raw)
        return self.send(404, {"error": {"message": f"stub: no route {m} {path}"}})

    # ---------------------------------------------------------------- Google Play
    def play_token(self, raw):
        form = {k: v[0] for k, v in parse_qs(raw.decode()).items()}
        if form.get("grant_type") != "urn:ietf:params:oauth:grant-type:jwt-bearer":
            return self.send(400, {"error": "unsupported_grant_type"})
        ok = verify_jwt(form.get("assertion", ""), os.environ["STUB_SA_PUBKEY"], "RS256")
        if not ok:
            return self.send(400, {"error": "invalid_grant", "error_description": "Invalid JWT Signature."})
        claims = ok[1]
        if claims.get("scope") != "https://www.googleapis.com/auth/androidpublisher" or claims.get("aud") != BASE + "/token":
            return self.send(400, {"error": "invalid_scope"})
        return self.send(200, {"access_token": "play-token", "expires_in": 3599, "token_type": "Bearer"})

    def play(self, m, path, q, raw):
        mm = re.match(r"^(/upload)?/androidpublisher/v3/applications/([^/]+)/edits(?:/([^/:]+))?(?::(\w+))?(?:/(.*))?$", path)
        if not mm:
            return self.send(404, {"error": {"message": "no such endpoint"}})
        upload, pkg, edit, action, rest = mm.groups()
        if pkg != os.environ.get("STUB_PACKAGE", "dev.cisteps.fixture"):
            return self.send(404, {"error": {"message": "Package not found: " + pkg}})
        if edit is None and m == "POST":
            eid = f"edit{len(S['play_edits']) + 1}"
            S["play_edits"][eid] = {"tracks": {}, "bundles": [], "state": "open"}
            return self.send(200, {"id": eid, "expiryTimeSeconds": "9999999999"})
        e = S["play_edits"].get(edit)
        if not e or e["state"] != "open":
            return self.send(404, {"error": {"message": "This Edit has been deleted."}})
        if action == "commit":
            for t, r in e["tracks"].items():
                S["play_tracks"][t] = r
            S["play_bundles"].update({b["sha256"]: b["versionCode"] for b in e["bundles"]})
            e["state"] = "committed"
            return self.send(200, {"id": edit, "q": q})
        if action == "validate":
            return self.send(200, {"id": edit})
        if m == "DELETE" and not rest:
            e["state"] = "deleted"
            return self.send(204)
        if upload and rest in ("bundles", "apks") and m == "POST":
            sha = hashlib.sha256(raw).hexdigest()
            code = S["play_next_code"]  # every test file "contains" this versionCode
            if code in S["play_bundles"].values() or any(b["versionCode"] == code for b in e["bundles"]):
                return self.send(403, {"error": {"code": 403, "message": "APK specifies a version code that has already been used.", "status": "PERMISSION_DENIED"}})
            b = {"versionCode": code, "sha1": hashlib.sha1(raw).hexdigest(), "sha256": sha}
            e["bundles"].append(b)
            return self.send(200, b)
        if not upload and rest in ("bundles", "apks") and m == "GET":
            known = [{"versionCode": c, "sha256": s} for s, c in S["play_bundles"].items()] + e["bundles"]
            return self.send(200, {"kind": "androidpublisher#bundlesListResponse", rest: known})
        if upload and rest and rest.endswith("deobfuscationFiles/proguard"):
            return self.send(200, {"deobfuscationFile": {"symbolType": "proguard"}})
        mt = re.match(r"^tracks/([^/]+)$", rest or "")
        if mt and m == "PUT":
            body = json.loads(raw)
            for r in body["releases"]:
                for c in r["versionCodes"]:
                    if int(c) not in [b["versionCode"] for b in e["bundles"]] + list(S["play_bundles"].values()):
                        return self.send(403, {"error": {"message": f"Version code {c} could not be found."}})
            e["tracks"][mt.group(1)] = body
            return self.send(200, body)
        return self.send(404, {"error": {"message": f"stub: no Play route {m} {path}"}})

    # ---------------------------------------------------------------- App Store Connect
    def asc(self, m, path, q, raw):
        app = {"id": "6400000001", "type": "apps", "attributes": {"bundleId": os.environ.get("STUB_BUNDLE_ID", "dev.cisteps.fixture")}}
        body = json.loads(raw) if raw and path.startswith("/v1/") else {}
        if path == "/v1/apps" and m == "GET":
            return self.send(200, {"data": [app] if q.get("filter[bundleId]") == app["attributes"]["bundleId"] else []})
        if path == "/v1/buildUploads" and m == "POST":
            a = body["data"]["attributes"]
            uid = f"up{len(S['asc_uploads']) + 1}"
            S["asc_uploads"][uid] = {"version": a["cfBundleShortVersionString"], "build": a["cfBundleVersion"], "state": "AWAITING_UPLOAD", "polls": 0}
            return self.send(201, {"data": {"type": "buildUploads", "id": uid}})
        mu = re.match(r"^/v1/buildUploads/(\w+)$", path)
        if mu and m == "GET":
            u = S["asc_uploads"][mu.group(1)]
            if u["state"] == "PROCESSING":
                u["polls"] += 1
                if u["polls"] >= 2:
                    u["state"] = "COMPLETE"
                    S["asc_builds"][f"b{u['build']}"] = {"version": u["version"], "build": u["build"], "state": "PROCESSING", "polls": 0}
            return self.send(200, {"data": {"type": "buildUploads", "id": mu.group(1), "attributes": {"state": {"state": u["state"], "errors": []}}}})
        if path == "/v1/buildUploadFiles" and m == "POST":
            a = body["data"]["attributes"]
            fid = f"f{len(S['asc_files']) + 1}"
            size = a["fileSize"]
            half = size // 2
            S["asc_files"][fid] = {"upload": body["data"]["relationships"]["buildUpload"]["data"]["id"], "size": size, "parts": {}}
            ops = [{"method": "PUT", "url": f"{BASE}/asc-upload/{fid}/0", "offset": 0, "length": half,
                    "requestHeaders": [{"name": "Content-Type", "value": "application/octet-stream"}]},
                   {"method": "PUT", "url": f"{BASE}/asc-upload/{fid}/1", "offset": half, "length": size - half,
                    "requestHeaders": [{"name": "Content-Type", "value": "application/octet-stream"}]}]
            return self.send(201, {"data": {"type": "buildUploadFiles", "id": fid, "attributes": {"uploadOperations": ops}}})
        mp = re.match(r"^/asc-upload/(\w+)/(\d)$", path)
        if mp and m == "PUT":
            S["asc_files"][mp.group(1)]["parts"][int(mp.group(2))] = raw
            return self.send(200)
        mf = re.match(r"^/v1/buildUploadFiles/(\w+)$", path)
        if mf and m == "PATCH":
            f = S["asc_files"][mf.group(1)]
            data = b"".join(f["parts"][i] for i in sorted(f["parts"]))
            want = body["data"]["attributes"]["sourceFileChecksums"]["file"]["hash"]
            if len(data) != f["size"] or hashlib.sha256(data).hexdigest() != want:
                return self.send(409, {"errors": [{"status": "409", "detail": f"checksum mismatch ({len(data)} of {f['size']} bytes)"}]})
            S["asc_uploads"][f["upload"]]["state"] = "PROCESSING"
            return self.send(200, {"data": {"type": "buildUploadFiles", "id": mf.group(1)}})
        if path == "/v1/builds" and m == "GET":
            out = []
            for bid, b in S["asc_builds"].items():
                platform = q.get("filter[preReleaseVersion.platform]", b.get("platform", "IOS"))
                if b["build"] == q.get("filter[version]") and b["version"] == q.get("filter[preReleaseVersion.version]") and b.get("platform", "IOS") == platform:
                    if b["state"] == "PROCESSING":
                        b["polls"] += 1
                        if b["polls"] >= 2:
                            b["state"] = "VALID"
                    out.append({"type": "builds", "id": bid, "attributes": {"version": b["build"], "processingState": b["state"]}})
            return self.send(200, {"data": out})
        mb = re.match(r"^/v1/builds/(\w+)$", path)
        if mb and m == "PATCH":
            S["asc_builds"][mb.group(1)]["encryption"] = body["data"]["attributes"]["usesNonExemptEncryption"]
            return self.send(200, {"data": {"type": "builds", "id": mb.group(1)}})
        if path == f"/v1/apps/{app['id']}/betaGroups":
            return self.send(200, {"data": [{"type": "betaGroups", "id": k, "attributes": {"name": v, "isInternalGroup": v.startswith("Internal")}} for k, v in S["asc_groups"].items()]})
        mg = re.match(r"^/v1/betaGroups/(\w+)/relationships/builds$", path)
        if mg and m == "POST":
            S.setdefault("asc_group_builds", []).append([mg.group(1), body["data"][0]["id"]])
            return self.send(204)
        if path == f"/v1/apps/{app['id']}/appStoreVersions" and m == "GET":
            out = [{"type": "appStoreVersions", "id": k, "attributes": {"versionString": v["version"], "appVersionState": v["state"]}}
                   for k, v in S["asc_versions"].items() if v["version"] == q.get("filter[versionString]", v["version"]) and v["state"] in q.get("filter[appVersionState]", v["state"]).split(",")]
            return self.send(200, {"data": out})
        if path == "/v1/appStoreVersions" and m == "POST":
            a = body["data"]["attributes"]
            if any(v["state"] != "READY_FOR_DISTRIBUTION" for v in S["asc_versions"].values()):
                return self.send(409, {"errors": [{"status": "409", "detail": "You cannot create a new version of the App in the current state."}]})
            vid = f"v{len(S['asc_versions']) + 1}"
            S["asc_versions"][vid] = {"version": a["versionString"], "state": "PREPARE_FOR_SUBMISSION", "releaseType": a.get("releaseType"),
                                      "build": body["data"]["relationships"]["build"]["data"]["id"]}
            return self.send(201, {"data": {"type": "appStoreVersions", "id": vid}})
        mb = re.match(r"^/v1/appStoreVersions/(\w+)/build$", path)
        if mb and m == "GET":
            b = S["asc_versions"][mb.group(1)].get("build")
            return self.send(200, {"data": {"type": "builds", "id": b} if b else None})
        mv = re.match(r"^/v1/appStoreVersions/(\w+)(/relationships/build)?$", path)
        if mv and m == "PATCH":
            v = S["asc_versions"][mv.group(1)]
            if mv.group(2):
                v["build"] = body["data"]["id"]
                return self.send(204)
            a = body["data"]["attributes"]
            v["releaseType"], v["version"] = a.get("releaseType", v.get("releaseType")), a.get("versionString", v["version"])
            return self.send(200, {"data": {"type": "appStoreVersions", "id": mv.group(1)}})
        if path == "/v1/reviewSubmissions" and m == "GET":
            states = q.get("filter[state]", "").split(",")
            return self.send(200, {"data": [{"type": "reviewSubmissions", "id": k, "attributes": {"state": s["state"]}}
                                            for k, s in S["asc_submissions"].items() if s["state"] in states]})
        if path == "/v1/reviewSubmissions" and m == "POST":
            sid = f"s{len(S['asc_submissions']) + 1}"
            S["asc_submissions"][sid] = {"state": "READY_FOR_REVIEW", "items": []}
            return self.send(201, {"data": {"type": "reviewSubmissions", "id": sid}})
        if path == "/v1/reviewSubmissionItems" and m == "POST":
            r = body["data"]["relationships"]
            s = S["asc_submissions"][r["reviewSubmission"]["data"]["id"]]
            vid = r["appStoreVersion"]["data"]["id"]
            if S.get("asc_refuse_item"):
                return self.send(409, {"errors": [{"status": "409", "code": "STATE_ERROR.ENTITY_STATE_INVALID", "detail": "appStoreVersions with id v1 cannot be reviewed"}]})
            if vid in s["items"]:
                return self.send(409, {"errors": [{"status": "409", "detail": "already added"}]})
            s["items"].append(vid)
            return self.send(201, {"data": {"type": "reviewSubmissionItems", "id": "i1"}})
        ms = re.match(r"^/v1/reviewSubmissions/(\w+)/items$", path)
        if ms and m == "GET":  # relationships carry data only for what include= names
            inc = q.get("include") == "appStoreVersion"
            rel = lambda i: {"appStoreVersion": {"data": {"type": "appStoreVersions", "id": i}} if inc and i.startswith("v") else {}}
            return self.send(200, {"data": [{"type": "reviewSubmissionItems", "id": f"item-{i}", "attributes": {"state": "READY_FOR_REVIEW"}, "relationships": rel(i)}
                                            for i in S["asc_submissions"][ms.group(1)]["items"]]})
        ms = re.match(r"^/v1/reviewSubmissions/(\w+)$", path)
        if ms and m == "PATCH":
            s = S["asc_submissions"][ms.group(1)]
            if not s["items"]:
                return self.send(409, {"errors": [{"status": "409", "detail": "no items to submit"}]})
            s["state"] = "WAITING_FOR_REVIEW"
            for vid in s["items"]:
                if vid in S["asc_versions"]:
                    S["asc_versions"][vid]["state"] = "WAITING_FOR_REVIEW"
            return self.send(200, {"data": {"type": "reviewSubmissions", "id": ms.group(1)}})
        return self.send(404, {"errors": [{"status": "404", "detail": f"stub: no App Store Connect route {m} {path}"}]})

    # ---------------------------------------------------------------- AppGallery Connect
    def agc(self, m, path, q, raw):
        ok = {"ret": {"code": 0, "msg": "success"}}
        if path == "/api/oauth2/v1/token":
            b = json.loads(raw)
            if b.get("client_id") != "agc-id" or b.get("client_secret") != "agc-secret":
                return self.send(200, {"ret": {"code": 1, "msg": "client secret is wrong"}})
            return self.send(200, {"access_token": "agc-token", "expires_in": 172799})
        if path.startswith("/api/") and (self.headers.get("Authorization") != "Bearer agc-token" or self.headers.get("client_id") != "agc-id"):
            return self.send(200, {"ret": {"code": 205524993, "msg": "access token invalid"}})
        if path == "/api/publish/v2/appid-list":
            appids = [{"key": "dev.cisteps.fixture", "value": "104000001"}] if q.get("packageName") == "dev.cisteps.fixture" else []
            return self.send(200, {**ok, "appids": appids})
        if path == "/api/publish/v2/upload-url/for-obs":
            obj = f"obj{len(S['agc_objects']) + 1}"
            S["agc_objects"][obj] = {"name": q["fileName"], "size": int(q["contentLength"]), "sha256": q.get("sha256"), "data": None}
            return self.send(200, {**ok, "urlInfo": {"objectId": obj, "url": f"{BASE}/obs/{obj}", "method": "PUT",
                                                       "headers": {"Content-Type": "application/octet-stream", "x-obs-sign": "s1"}}})
        mo = re.match(r"^/obs/(\w+)$", path)
        if mo and m == "PUT":
            o = S["agc_objects"][mo.group(1)]
            if self.headers.get("x-obs-sign") != "s1" or len(raw) != o["size"] or (o["sha256"] and hashlib.sha256(raw).hexdigest() != o["sha256"]):
                return self.send(400, raw=b"<Error>bad upload</Error>")
            o["data"] = raw
            return self.send(200)
        if path == "/api/publish/v2/app-file-info" and m == "PUT":
            b = json.loads(raw)
            f = b["files"][0]
            o = S["agc_objects"].get(f["fileDestUrl"])
            if b.get("fileType") != 5 or not o or o["data"] is None:
                return self.send(200, {"ret": {"code": 204144647, "msg": "file not uploaded"}})
            pid = str(9000 + len(S["agc_pkgs"]) + 1)
            S["agc_pkgs"][pid] = {"polls": 0, "name": f["fileName"]}
            return self.send(200, {**ok, "pkgVersion": [pid]})
        if path == "/api/publish/v2/package/compile/status":
            out = []
            for pid in q["pkgIds"].split(","):
                p = S["agc_pkgs"][pid]
                p["polls"] += 1
                out.append({"pkgId": pid, "successStatus": 0 if p["polls"] >= 2 else 1})
            return self.send(200, {**ok, "pkgStateList": out})
        if path == "/api/publish/v2/app-submit" and m == "POST":
            S["agc_submit_tries"] += 1
            if S["agc_submit_tries"] == 1:
                return self.send(200, {"ret": {"code": 204144727, "msg": "the package is being compiled"}})
            S["agc_submitted"].append(q)
            return self.send(200, ok)
        return self.send(404, {"ret": {"code": 404, "msg": f"stub: no AppGallery route {m} {path}"}})


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), H)
    print(f"stub listening on {PORT}", flush=True)
    srv.serve_forever()

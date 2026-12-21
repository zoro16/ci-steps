"""Stub of the GitHub deployments API for metrics/dora: python3 api.py PORT. Times are relative to start-up.

production, 30-day window (expected: 2 deployed, 2 failed, lead time median 2 h, failure rate 0.5, restore 3 h):
  a0  40 days ago   success   base for a1's lead time (outside the window)
  a1  10 days ago   success   commits 2 h and 4 h before
  a2   5 days ago   failure
  a3   +1 h         failure   same outage
  a4   +3 h         success   commits 1 h and 3 h before; restores after 3 h
  a5   1 h ago      running   left out
staging has no deployments.
"""
import json, re, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs

now, H, D = time.time(), 3600, 86400
iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
t1, t2 = now - 10 * D, now - 5 * D
# sha, state, time of the final status
deps = [("a0", "success", now - 40 * D), ("a1", "success", t1), ("a2", "failure", t2),
        ("a3", "failure", t2 + H), ("a4", "success", t2 + 3 * H), ("a5", None, now - H)]
commits = {"a0...a1": [t1 - 2 * H, t1 - 4 * H], "a1...a4": [t2 + 2 * H, t2]}

class Api(BaseHTTPRequestHandler):
    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        if u.path.endswith("/deployments"):
            env, page = q.get("environment", [""])[0], q.get("page", ["1"])[0]
            body = [] if env != "production" or page != "1" else [
                {"id": i, "sha": s, "created_at": iso(t - 600)} for i, (s, _, t) in reversed(list(enumerate(deps)))]
        elif m := re.search(r"/deployments/(\d+)/statuses$", u.path):
            s, state, t = deps[int(m[1])]
            body = [{"state": "in_progress", "created_at": iso(t - 300)}] + ([{"state": state, "created_at": iso(t)}] if state else [])
        elif m := re.search(r"/compare/(.+)$", u.path):
            body = {"commits": [{"commit": {"committer": {"date": iso(t)}}} for t in commits[m[1]]]}
        else:
            return self.send_error(404)
        out = json.dumps(body).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a): pass

HTTPServer(("127.0.0.1", int(sys.argv[1])), Api).serve_forever()

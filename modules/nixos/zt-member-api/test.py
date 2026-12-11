"""./server.py against a stub controller: auth, source check, validation,
ownership (never touches a member it did not add), limits, persistence.
Run: python3 test.py (no network, no root)."""

import http.client
import json
import os
import re
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import server  # noqa: E402

NW = "e6a1d65b10ba5024"
AUTH = "ztauth"


class Stub:
    """The controller's member and peer endpoints, in memory."""

    def __init__(self):
        self.members = {}
        self.peers = {}
        self.calls = []

    def handler(stub):
        class H(BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def reply(self, code, obj=None):
                raw = json.dumps(obj).encode() if obj is not None else b""
                self.send_response(code)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def route(self, method):
                if self.headers.get("X-ZT1-Auth") != AUTH:
                    return self.reply(401, {})
                stub.calls.append((method, self.path))
                m = re.match(rf"^/controller/network/{NW}/member/([0-9a-f]{{10}})$", self.path)
                p = re.match(r"^/peer/([0-9a-f]{10})$", self.path)
                if m:
                    node = m.group(1)
                    if method == "GET":
                        return self.reply(200, stub.members[node]) if node in stub.members else self.reply(404, {})
                    if method == "POST":
                        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                        rec = stub.members.setdefault(node, {"id": node, "authorized": False, "ipAssignments": [], "lastDeauthorizedTime": 0})
                        rec.update(body)
                        if rec["authorized"] and not rec["ipAssignments"]:
                            rec["ipAssignments"] = ["10.194.0.150"]
                        return self.reply(200, rec)
                    if method == "DELETE":
                        return self.reply(200, stub.members.pop(node, {}))
                if p and method == "GET":
                    node = p.group(1)
                    return self.reply(200, stub.peers[node]) if node in stub.peers else self.reply(404, {})
                return self.reply(404, {})

            def do_GET(self):
                self.route("GET")

            def do_POST(self):
                self.route("POST")

            def do_DELETE(self):
                self.route("DELETE")

        return H


def serve(handler):
    srv = HTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


class T(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.stub = Stub()
        self.ctl = serve(self.stub.handler())
        for name, val in [("auth", AUTH), ("roman", "tok-roman"), ("other", "tok-other")]:
            with open(os.path.join(self.dir, name), "w") as f:
                f.write(val + "\n")
        # Dave's laptop-style member authorized by clan, and a revoked one
        self.stub.members["49278f6f8c"] = {"id": "49278f6f8c", "authorized": True, "ipAssignments": ["10.194.0.128"], "lastDeauthorizedTime": 0}
        self.stub.members["aaaaaaaaaa"] = {"id": "aaaaaaaaaa", "authorized": True, "ipAssignments": ["10.194.0.140"], "lastDeauthorizedTime": 0}
        self.stub.members["bbbbbbbbbb"] = {"id": "bbbbbbbbbb", "authorized": False, "ipAssignments": [], "lastDeauthorizedTime": 123}
        self.cfg = {
            "listen": "127.0.0.1",
            "port": 0,
            "network": NW,
            "controller": f"http://127.0.0.1:{self.ctl.server_address[1]}",
            "authFile": os.path.join(self.dir, "auth"),
            "stateFile": os.path.join(self.dir, "members.json"),
            "protectedIds": ["2f4e835d67"],
            "protectedIps": ["fde6:a1d6:5b10:ba50:2499:93b9:4860:972"],
            "clients": {
                "roman": {"tokenFile": os.path.join(self.dir, "roman"), "sources": ["127.0.0.1"], "maxMembers": 3, "changesPerHour": 20},
                "other": {"tokenFile": os.path.join(self.dir, "other"), "sources": ["192.0.2.1"], "maxMembers": 3, "changesPerHour": 20},
            },
        }
        self.start()

    def start(self):
        self.app = server.App(self.cfg)
        self.api = serve(server.make_handler(self.app))

    def tearDown(self):
        self.api.shutdown()
        self.ctl.shutdown()

    def call(self, method, path, body=None, token: "str | None" = "tok-roman", raw=None):
        c = http.client.HTTPConnection("127.0.0.1", self.api.server_address[1], timeout=5)
        h = {"Authorization": f"Bearer {token}"} if token else {}
        data = raw if raw is not None else (json.dumps(body) if body is not None else None)
        if data is not None:
            h["Content-Type"] = "application/json"
        c.request(method, path, data, h)
        r = c.getresponse()
        body = r.read()
        try:
            out = r.status, json.loads(body or b"null")
        except ValueError:
            out = r.status, body
        c.close()
        return out

    def changes(self):
        return [x for x in self.stub.calls if x[0] != "GET"]

    def test_auth(self):
        self.assertEqual(self.call("GET", "/v1/members", token=None)[0], 401)
        self.assertEqual(self.call("GET", "/v1/members", token="wrong")[0], 401)
        self.assertEqual(self.call("GET", "/v1/members", token="tok-roman ")[0], 200)
        # a valid token from a source not its own
        self.assertEqual(self.call("GET", "/v1/members", token="tok-other")[0], 401)
        self.assertEqual(self.call("POST", "/v1/members", {"node_id": "cccccccccc", "name": "x"}, token="tok-other")[0], 401)
        self.assertEqual(self.changes(), [])

    def test_add_list_remove(self):
        st, out = self.call("POST", "/v1/members", {"node_id": "C0FFEE1234", "name": "phone"})
        self.assertEqual(st, 200, out)
        self.assertTrue(out["authorized"])
        self.assertEqual(self.stub.members["c0ffee1234"]["name"], "roman-phone")
        self.stub.peers["c0ffee1234"] = {"paths": [{"lastReceive": 10**13}]}
        st, out = self.call("GET", "/v1/members")
        self.assertEqual(st, 200)
        (m,) = out["members"]
        self.assertEqual((m["node_id"], m["name"], m["online"]), ("c0ffee1234", "phone", True))
        self.assertIn("10.194.0.150", m["ips"])
        self.assertIn("fde6:a1d6:5b10:ba50:2499:93c0:ffee:1234", m["ips"])
        # persisted across a restart
        self.api.shutdown()
        self.start()
        self.assertEqual(len(self.call("GET", "/v1/members")[1]["members"]), 1)
        st, out = self.call("DELETE", "/v1/members/c0ffee1234")
        self.assertEqual(st, 200, out)
        self.assertNotIn("c0ffee1234", self.stub.members)
        self.assertEqual(self.call("GET", "/v1/members")[1]["members"], [])
        self.assertEqual(json.load(open(self.cfg["stateFile"])), {"roman": {}})

    def test_never_touches_others(self):
        for node in ["49278f6f8c", "aaaaaaaaaa", "bbbbbbbbbb", "2f4e835d67", "e6a1d65b10", "b948600972"]:
            st, out = self.call("POST", "/v1/members", {"node_id": node, "name": "steal"})
            self.assertEqual(st, 409, (node, out))
            st, out = self.call("DELETE", f"/v1/members/{node}")
            self.assertEqual(st, 404, (node, out))
        self.assertEqual(self.changes(), [])
        self.assertTrue(self.stub.members["aaaaaaaaaa"]["authorized"])
        self.assertNotIn("name", self.stub.members["aaaaaaaaaa"])

    def test_other_clients_member(self):
        self.app.state.members("other")["dddddddddd"] = {"name": "x", "addedAt": "t"}
        self.stub.members["dddddddddd"] = {"id": "dddddddddd", "authorized": True, "ipAssignments": [], "lastDeauthorizedTime": 0}
        self.assertEqual(self.call("POST", "/v1/members", {"node_id": "dddddddddd", "name": "y"})[0], 409)
        self.assertEqual(self.call("DELETE", "/v1/members/dddddddddd")[0], 404)
        self.assertEqual(self.changes(), [])

    def test_revoked_own_member_stays_revoked(self):
        self.assertEqual(self.call("POST", "/v1/members", {"node_id": "abcabcabca", "name": "tv"})[0], 200)
        self.stub.members["abcabcabca"].update(authorized=False, lastDeauthorizedTime=5)
        self.assertEqual(self.call("POST", "/v1/members", {"node_id": "abcabcabca", "name": "tv"})[0], 409)
        self.assertFalse(self.stub.members["abcabcabca"]["authorized"])
        # removing it stays possible
        self.assertEqual(self.call("DELETE", "/v1/members/abcabcabca")[0], 200)

    def test_pending_join_is_addable(self):
        # the device joined first: an unauthorized, never-revoked record
        self.stub.members["eeeeeeeeee"] = {"id": "eeeeeeeeee", "authorized": False, "ipAssignments": [], "lastDeauthorizedTime": 0}
        st, out = self.call("POST", "/v1/members", {"node_id": "eeeeeeeeee", "name": "tablet"})
        self.assertEqual(st, 200, out)
        self.assertTrue(out["joined"])

    def test_validation(self):
        bad = [
            {"node_id": "12345", "name": "a"},
            {"node_id": "123456789g", "name": "a"},
            {"node_id": "../../../x", "name": "a"},
            {"node_id": "1234567890", "name": ""},
            {"node_id": "1234567890", "name": "-x"},
            {"node_id": "1234567890", "name": "a b"},
            {"node_id": "1234567890", "name": "a" * 41},
            {"node_id": "1234567890", "name": "a\nb"},
            {"node_id": "1234567890\n0", "name": "a"},
            {"node_id": "1234567890"},
        ]
        for b in bad:
            self.assertEqual(self.call("POST", "/v1/members", b)[0], 400, b)
        self.assertEqual(self.call("POST", "/v1/members", raw="[1]")[0], 400)
        self.assertEqual(self.call("POST", "/v1/members", raw="{")[0], 400)
        self.assertEqual(self.call("POST", "/v1/members", raw="x" * 5000)[0], 400)
        self.assertEqual(self.call("DELETE", "/v1/members/..%2f..")[0], 400)
        self.assertEqual(self.call("DELETE", "/v1/members/1234567890%0a")[0], 400)
        self.assertEqual(self.call("PUT", "/v1/members")[0], 501)
        c = http.client.HTTPConnection("127.0.0.1", self.api.server_address[1], timeout=5)
        c.putrequest("POST", "/v1/members")
        c.putheader("Authorization", "Bearer tok-roman")
        c.putheader("Content-Length", "abc")
        c.endheaders()
        self.assertEqual(c.getresponse().status, 400)
        c.close()
        self.assertEqual(self.changes(), [])

    def test_limits(self):
        for i in range(3):
            self.assertEqual(self.call("POST", "/v1/members", {"node_id": f"f00000000{i}", "name": f"d{i}"})[0], 200)
        self.assertEqual(self.call("POST", "/v1/members", {"node_id": "f000000009", "name": "d9"})[0], 429)
        # renaming an own member is no new one
        self.assertEqual(self.call("POST", "/v1/members", {"node_id": "f000000000", "name": "renamed"})[0], 200)
        self.app.clients["roman"]["changesPerHour"] = 5
        self.assertEqual(self.call("DELETE", "/v1/members/f000000001")[0], 200)
        self.assertEqual(self.call("DELETE", "/v1/members/f000000002")[0], 429)

    def test_controller_down(self):
        self.ctl.shutdown()
        self.ctl.server_close()
        self.assertEqual(self.call("POST", "/v1/members", {"node_id": "1234567890", "name": "a"})[0], 502)


if __name__ == "__main__":
    unittest.main(verbosity=1)

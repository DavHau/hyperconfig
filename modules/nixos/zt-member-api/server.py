"""zt-member-api: lets named clients add, list and remove their own members
of one ZeroTier network on its controller (./default.nix has the why).

Config: a JSON file (argv[1]):
  {"listen": "0.0.0.0", "port": 9980, "network": "<16 hex>",
   "controller": "http://127.0.0.1:9993", "authFile": "<path>",
   "stateFile": "<path>", "protectedIds": ["<10 hex>", ...],
   "clients": {"<name>": {"tokenFile": "<path>", "sources": ["<ip>"],
                          "maxMembers": 50, "changesPerHour": 20}}}

API (Authorization: Bearer <client token>, JSON in and out):
  GET    /v1/members              the client's members, with addresses and
                                  whether the controller sees them online
  POST   /v1/members              {"node_id": "<10 hex>", "name": "<label>"}
  DELETE /v1/members/<node_id>    only a member this client added

A client never touches a member it did not add: an add of a node that is
already authorized (by anyone else) or protected is refused, a delete of
one not in the client's records too. Every change is logged to stdout
(the journal) with client, source address, node and name.
"""

import hmac
import http.client
import ipaddress
import json
import os
import re
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

NODE_RE = re.compile(r"[0-9a-f]{10}")
NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,39}")
MAX_BODY = 4096
ONLINE_WINDOW_MS = 5 * 60 * 1000


def log(msg):
    print(msg, flush=True)


class Controller:
    def __init__(self, url, auth_file, network):
        u = urllib.parse.urlparse(url)
        self.host, self.port = u.hostname or "127.0.0.1", u.port or 9993
        self.auth_file = auth_file
        self.network = network

    def _req(self, method, path, body=None):
        with open(self.auth_file) as f:
            token = f.read().strip()
        conn = http.client.HTTPConnection(self.host, self.port, timeout=10)
        try:
            headers = {"X-ZT1-Auth": token}
            data = None
            if body is not None:
                data = json.dumps(body)
                headers["Content-Type"] = "application/json"
            conn.request(method, path, data, headers)
            resp = conn.getresponse()
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw.strip() else None)
        finally:
            conn.close()

    def member(self, node):
        st, data = self._req("GET", f"/controller/network/{self.network}/member/{node}")
        if st == 404:
            return None
        if st != 200:
            raise RuntimeError(f"controller GET member {node}: {st}")
        return data

    def authorize(self, node, name):
        st, data = self._req(
            "POST",
            f"/controller/network/{self.network}/member/{node}",
            {"authorized": True, "name": name},
        )
        if st != 200:
            raise RuntimeError(f"controller POST member {node}: {st}")
        return data

    def delete(self, node):
        st, _ = self._req("DELETE", f"/controller/network/{self.network}/member/{node}")
        if st not in (200, 404):
            raise RuntimeError(f"controller DELETE member {node}: {st}")

    def peer(self, node):
        st, data = self._req("GET", f"/peer/{node}")
        return data if st == 200 else None


class State:
    """{client: {node: {"name", "addedAt"}}}, written atomically."""

    def __init__(self, path):
        self.path = path
        try:
            with open(path) as f:
                self.data = json.load(f)
        except FileNotFoundError:
            self.data = {}

    def members(self, client):
        return self.data.setdefault(client, {})

    def owner(self, node):
        for client, members in self.data.items():
            if node in members:
                return client
        return None

    def save(self):
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(self.data, f, indent=1, sort_keys=True)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.path)


class App:
    def __init__(self, cfg):
        self.cfg = cfg
        self.network = cfg["network"]
        if not re.fullmatch(r"[0-9a-f]{16}", self.network):
            raise SystemExit("bad network id")
        self.ctl = Controller(cfg["controller"], cfg["authFile"], self.network)
        self.state = State(cfg["stateFile"])
        self.protected = {p.lower() for p in cfg.get("protectedIds", [])}
        # rfc4193 member addresses (clan's zerotier-ip vars): the node id is
        # the low 40 bits
        for ip in cfg.get("protectedIps", []):
            self.protected.add(format(int(ipaddress.ip_address(ip)) & (2**40 - 1), "010x"))
        # the controller's own node id is the network id's first 10 hex
        self.protected.add(self.network[:10])
        self.clients = cfg["clients"]
        self.changes = {c: [] for c in self.clients}
        self.lock = threading.Lock()

    def client_for(self, header, source):
        if not header or not header.startswith("Bearer "):
            return None
        given = header[len("Bearer "):].strip().encode()
        found = None
        for name, c in self.clients.items():
            try:
                with open(c["tokenFile"]) as f:
                    token = f.read().strip().encode()
            except OSError:
                continue
            # compare against every token, no early exit
            if token and hmac.compare_digest(given, token):
                found = name
        if found is None:
            return None
        src = ipaddress.ip_address(source)
        if isinstance(src, ipaddress.IPv6Address) and src.ipv4_mapped:
            src = src.ipv4_mapped
        if not any(src in ipaddress.ip_network(s) for s in self.clients[found]["sources"]):
            return None
        return found

    def rate_ok(self, client):
        now = time.time()
        recent = [t for t in self.changes[client] if now - t < 3600]
        self.changes[client] = recent
        if len(recent) >= self.clients[client].get("changesPerHour", 20):
            return False
        recent.append(now)
        return True

    def rfc4193(self, node):
        h = f"fd{self.network}9993{node}"
        return str(ipaddress.ip_address(":".join(h[i:i + 4] for i in range(0, 32, 4))))

    def list(self, client):
        out = []
        now_ms = int(time.time() * 1000)
        for node, rec in sorted(self.state.members(client).items()):
            m = self.ctl.member(node) or {}
            p = self.ctl.peer(node) or {}
            last = max([x.get("lastReceive", 0) for x in p.get("paths", [])] or [0])
            out.append({
                "node_id": node,
                "name": rec["name"],
                "added_at": rec["addedAt"],
                "authorized": bool(m.get("authorized")),
                "ips": m.get("ipAssignments", []) + [self.rfc4193(node)],
                "online": now_ms - last < ONLINE_WINDOW_MS,
            })
        return 200, {"network": self.network, "members": out}

    def add(self, client, body, source):
        node = str(body.get("node_id", "")).strip().lower()
        name = str(body.get("name", "")).strip()
        if not NODE_RE.fullmatch(node):
            return 400, {"error": "node_id must be exactly 10 hex digits (zerotier-cli info)"}
        if not NAME_RE.fullmatch(name):
            return 400, {"error": "name: 1-40 of A-Z a-z 0-9 . _ -, starting with a letter or digit"}
        if node in self.protected:
            return 409, {"error": "this node is managed elsewhere and cannot be changed here"}
        owner = self.state.owner(node)
        if owner is not None and owner != client:
            return 409, {"error": "this node is managed elsewhere and cannot be changed here"}
        mine = self.state.members(client)
        if owner is None and len(mine) >= self.clients[client].get("maxMembers", 50):
            return 429, {"error": "member limit reached; remove one first"}
        existing = self.ctl.member(node)
        # authorized by someone else, or deauthorized by hand (this API
        # never deauthorizes, it deletes): a revocation is not undone here
        if existing and (existing.get("lastDeauthorizedTime") or (owner is None and existing.get("authorized"))):
            return 409, {"error": "this node is already a member, managed elsewhere"}
        if not self.rate_ok(client):
            return 429, {"error": "too many changes this hour"}
        full = f"{client}-{name}"
        previous = mine.get(node)
        mine[node] = {
            "name": name,
            "addedAt": (previous or {}).get("addedAt") or time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }
        # record first and keep it if the POST fails: the controller may
        # have applied it anyway, and the client can retry or delete
        self.state.save()
        m = self.ctl.authorize(node, full)
        log(f"ADD client={client} source={source} node={node} name={full}")
        return 200, {
            "node_id": node,
            "name": name,
            "authorized": bool(m and m.get("authorized")),
            "ips": (m or {}).get("ipAssignments", []) + [self.rfc4193(node)],
            "joined": existing is not None,
        }

    def remove(self, client, node, source):
        node = node.lower()
        if not NODE_RE.fullmatch(node):
            return 400, {"error": "node_id must be exactly 10 hex digits"}
        mine = self.state.members(client)
        if node not in mine or node in self.protected:
            return 404, {"error": "no such member added through this API"}
        if not self.rate_ok(client):
            return 429, {"error": "too many changes this hour"}
        self.ctl.delete(node)
        name = mine.pop(node)["name"]
        self.state.save()
        log(f"REMOVE client={client} source={source} node={node} name={client}-{name}")
        return 200, {"removed": node}


def make_handler(app):
    class H(BaseHTTPRequestHandler):
        server_version = "zt-member-api"
        sys_version = ""
        timeout = 15

        def log_message(self, format, *args):
            pass

        def send(self, status, obj):
            raw = json.dumps(obj).encode() + b"\n"
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def handle_any(self, method):
            source = self.client_address[0]
            client = app.client_for(self.headers.get("Authorization"), source)
            if client is None:
                log(f"DENY source={source} {method} {self.path[:80]!r}")
                return self.send(401, {"error": "unauthorized"})
            path = urllib.parse.urlparse(self.path).path.rstrip("/")
            try:
                with app.lock:
                    if method == "GET" and path == "/v1/members":
                        return self.send(*app.list(client))
                    if method == "POST" and path == "/v1/members":
                        try:
                            n = int(self.headers.get("Content-Length") or 0)
                        except ValueError:
                            n = -1
                        if n <= 0 or n > MAX_BODY:
                            return self.send(400, {"error": "JSON body required (max 4 KB)"})
                        try:
                            body = json.loads(self.rfile.read(n))
                        except ValueError:
                            return self.send(400, {"error": "invalid JSON"})
                        if not isinstance(body, dict):
                            return self.send(400, {"error": "JSON object required"})
                        return self.send(*app.add(client, body, source))
                    m = re.fullmatch(r"/v1/members/([^/]+)", path)
                    if method == "DELETE" and m:
                        return self.send(*app.remove(client, m.group(1), source))
                return self.send(404, {"error": "not found"})
            except Exception as e:  # controller unreachable, etc.
                log(f"ERROR client={client} {method} {path}: {e}")
                return self.send(502, {"error": "controller error, try again later"})

        def do_GET(self):
            self.handle_any("GET")

        def do_POST(self):
            self.handle_any("POST")

        def do_DELETE(self):
            self.handle_any("DELETE")

    return H


def main():
    with open(sys.argv[1]) as f:
        cfg = json.load(f)
    app = App(cfg)
    srv = HTTPServer((cfg["listen"], cfg["port"]), make_handler(app))
    log(f"listening on {cfg['listen']}:{cfg['port']} for network {app.network}, clients {sorted(app.clients)}")
    srv.serve_forever()


if __name__ == "__main__":
    main()

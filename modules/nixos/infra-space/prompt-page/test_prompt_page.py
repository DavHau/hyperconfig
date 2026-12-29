"""Unit tests of prompt_page.py, on hermes' python (./test.nix)."""

import json
import os
import re
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from html.parser import HTMLParser
from pathlib import Path

import prompt_page as pp

PROMPT = """You are Hermes Agent, built by Nous Research. Be direct.

## My rules
- one
- <script>alert(1)</script> [x](javascript:alert(2)) ![i](https://evil.example/i.png)

For help with Hermes Agent itself — read the manual.

# Finishing the job
Do it.
```
# a comment, not a heading
```

## Something new
Nobody described this.

## Skills
Scan them.

<available_skills>
  - deploy: Ship it.
  tools:
    - hermes-agent: Use Hermes Agent.
</available_skills>

Conversation started: today
Model: claude-opus-5-6

# Hermes runtime environment

Host: Linux
"""
TOOLS = [
    {"type": "function", "function": {
        "name": name, "description": f"Run <b>{name}</b>.",
        "parameters": {"type": "object", "properties": {"command": {"type": "string", "description": "What"}},
                       "required": ["command"]}}}
    for name in ("terminal", "read_file")]
# made up, and put together here so that no scanner takes them for real ones
SECRETS = {
    "github": "ghp_" + "a1B2" * 9,
    "anthropic": "sk-ant-oat01-" + "Zz9_" * 12,
    "bearer": "Authorization: Bearer " + "q7W8" * 8,
    "password": "password=" + "hunter2" * 2,
    "json": '"api_key": "' + "k3y5" * 8 + '"',
    "url": "https://bob:" + "s3cretpw" + "@example.org/",
    "age": "AGE-SECRET-KEY-1" + "QPZ9" * 14,
    "pem": "-----BEGIN PRIVATE" + " KEY-----\nMIIabc123\n-----END PRIVATE" + " KEY-----",
    "jwt": "eyJhbGciOiJI." + "eyJzdWIiOiIx." + "c2lnbmF0dXJl",
}
VALUES = ["a1B2a1B2", "Zz9_Zz9_", "q7W8q7W8", "hunter2", "k3y5k3y5", "s3cretpw", "QPZ9QPZ9", "MIIabc123", "eyJzdWIi"]


def database(path, rows):
    con = sqlite3.connect(path)
    con.execute("PRAGMA journal_mode=wal")
    con.execute("CREATE TABLE system_prompts (hash TEXT PRIMARY KEY, prompt TEXT)")
    con.execute("CREATE TABLE sessions (id TEXT, source TEXT, started_at REAL, model TEXT, billing_provider TEXT,"
                " system_prompt_hash TEXT, tool_names TEXT)")
    con.execute("CREATE TABLE messages (content TEXT)")
    con.execute("INSERT INTO messages VALUES ('PRIVATE CHAT')")
    con.execute("INSERT INTO system_prompts VALUES ('tools', ?)", (json.dumps({"tools": TOOLS}),))
    for i, (source, age, prompt) in enumerate(rows):
        con.execute("INSERT INTO system_prompts VALUES (?, ?)", (f"h{i}", prompt))
        con.execute("INSERT INTO sessions VALUES (?, ?, ?, 'claude-opus-5-6', 'anthropic', ?, 'tools')",
                    (str(i), source, time.time() - age, f"h{i}"))
    con.commit()
    return con


class Tags(HTMLParser):
    def __init__(self, page):
        super().__init__()
        self.seen, self.links, self.handlers = [], [], []
        self.feed(page)

    def handle_starttag(self, tag, attrs):
        self.seen.append(tag)
        self.links += [v for k, v in attrs if k in ("href", "src")]
        self.handlers += [k for k, _ in attrs if k.startswith("on")]


class Splitting(unittest.TestCase):
    def test_nothing_is_lost(self):
        for text in (PROMPT, "", "\n\n", "no newline at the end", "# only\n# headings",
                     PROMPT + "\r\n## x\r\nform\x0cfeed\u2028sep", "```\n# never closed\n## Skills\n", PROMPT * 3):
            self.assertEqual("".join(s.text for s in pp.split_prompt(text)), text)

    def test_parts(self):
        sections = pp.split_prompt(PROMPT)
        self.assertEqual([s.key for s in sections],
                         ["identity", "orders", "help", "finish", "", "skills", "index", "facts", "environment"])
        self.assertEqual([s.title for s in sections if not s.known], ["Something new"])


class Masking(unittest.TestCase):
    def test_credentials(self):
        for name, secret in SECRETS.items():
            masked = pp.mask(f"before {secret} after")
            for value in VALUES:
                self.assertNotIn(value, masked, name)
            self.assertIn("«redacted", masked, name)
            self.assertTrue(masked.startswith("before "), name)

    def test_prose_stays(self):
        for text in (PROMPT, "The password: ask for it. A Bearer token is sent.", "commit 316bd34a5, uid 1203"):
            self.assertEqual(pp.mask(text), text)

    def test_nested(self):
        masked = json.dumps(pp.mask_all({"a": [{"b": SECRETS["github"]}], "n": 1}))
        self.assertNotIn("a1B2a1B2", masked)


class PageTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.dir = Path(directory.name)
        self.db = str(self.dir / "state.db")

    def make(self, rows):
        self.con = database(self.db, rows)
        self.addCleanup(self.con.close)
        code, page = pp.current_page(self.db, None)
        return code, page.decode()

    def test_content(self):
        code, page = self.make([("desktop", 50, "OLD ONE"), ("desktop", 10, PROMPT),
                                ("subagent", 5, PROMPT + "\n## Extra\nmore\n"), ("novel", 5, "You are new.")])
        self.assertEqual(code, 200, page)
        self.assertNotIn("PRIVATE CHAT", page)
        self.assertNotIn("OLD ONE", page)
        self.assertIn("Nobody described this.", page)
        self.assertIn("Other: novel", page)
        self.assertIn("You are a focused subagent", page)
        self.assertIn("Left out: the task", page)
        # both forms, and the names the model sees
        self.assertIn("You are Hermes Agent, built by Nous Research.", page)
        self.assertIn("You are Claude Code, built by Anthropic.", re.sub("</?mark>", "", page))
        self.assertIn("mcp__terminal", page)
        # every line of the prompt is there, in the raw views
        raw = "".join(re.findall(r'<pre class="raw">(.*?)</pre>', page, re.S))
        for line in PROMPT.splitlines():
            self.assertIn(pp.esc(line), raw)

    def test_untrusted_text(self):
        evil = (PROMPT + '\n## <img src=x onerror=alert(1)>\n<iframe src="//evil"></iframe>\n'
                "[d](data:text/html,x) <javascript:x>\n")
        code, page = self.make([("desktop", 1, evil), ("<svg onload=1>", 1, evil)])
        self.assertEqual(code, 200)
        tags = Tags(page)
        self.assertEqual(tags.handlers, [])
        self.assertEqual(tags.seen.count("script"), 1)
        for tag in ("img", "iframe", "svg", "b", "object", "form"):
            self.assertNotIn(tag, tags.seen)
        for link in tags.links:
            self.assertRegex(link, r"^(#|https?://)")

    def test_credentials_never_reach_the_page(self):
        code, page = self.make([("desktop", 1, PROMPT + "\n".join(SECRETS.values()))])
        self.assertEqual(code, 200)
        for value in VALUES:
            self.assertNotIn(value, page)
        self.assertIn("«redacted", page)

    def test_policy_matches_the_page(self):
        _, page = self.make([("desktop", 1, PROMPT)])
        for tag in ("style", "script"):
            inline = re.search(rf"<{tag}>(.*?)</{tag}>", page, re.S)[1]
            self.assertIn(pp._source(inline), pp.CSP)
        self.assertNotIn(" style=", page)
        self.assertNotIn("unsafe", pp.CSP)

    def test_read_only_files(self):
        self.make([("desktop", 1, PROMPT)])
        for suffix in ("", "-wal", "-shm"):
            Path(self.db + suffix).chmod(0o444)
        self.dir.chmod(0o555)
        self.addCleanup(self.dir.chmod, 0o755)
        self.assertEqual(pp.current_page(self.db, None)[0], 200)

    def test_closed_database(self):
        self.make([("desktop", 1, PROMPT)])
        self.con.close()
        self.assertFalse(Path(self.db + "-wal").exists())
        self.dir.chmod(0o555)
        self.addCleanup(self.dir.chmod, 0o755)
        self.assertEqual(pp.current_page(self.db, None)[0], 200)

    def test_unreadable(self):
        code, page = pp.current_page(str(self.dir / "none.db"), None)
        self.assertEqual(code, 503)
        self.assertIn(b"be read right now", page)
        self.assertEqual(self.make([])[0], 503)

    def request(self, method, path="/prompts", peer=""):
        ours, theirs = socket.socketpair()
        handler = type("H", (pp.Handler,), {"db": self.db, "peer": peer})
        thread = threading.Thread(target=handler, args=(theirs, ("10.0.0.1", 1), None))
        ours.sendall(f"{method} {path} HTTP/1.0\r\n\r\n".encode())
        thread.start()
        thread.join()
        theirs.close()
        answer = b""
        while chunk := ours.recv(65536):
            answer += chunk
        ours.close()
        head, _, body = answer.decode().partition("\r\n\r\n")
        return int(head.split()[1]), head, body

    def test_http(self):
        # a small prompt: the answer must fit the socket pair's buffer
        self.make([("desktop", 1, "You are small.")])
        code, head, body = self.request("GET")
        self.assertEqual((code, "You are small." in body), (200, True))
        self.assertIn("Cache-Control: no-store", head)
        self.assertIn("Content-Security-Policy: default-src 'none'", head)
        self.assertEqual(self.request("HEAD")[2], "")
        for method in ("POST", "PUT", "DELETE", "PATCH"):
            code, _, body = self.request(method)
            self.assertEqual((code, "You are small." in body), (405, False))
        self.assertEqual(self.request("GET", "/other")[0], 404)
        self.assertEqual(self.request("GET", peer="10.0.0.2")[0], 403)
        self.assertEqual(self.request("GET", peer="10.0.0.1")[0], 200)

    def test_browser_that_left(self):
        # as the unit runs it: a visitor who is gone is no failure
        self.make([("desktop", 1, "You are small.")])
        with socket.create_server(("127.0.0.1", 0)) as server:
            ours = socket.create_connection(server.getsockname())
            theirs, _ = server.accept()
        ours.sendall(b"GET /prompts HTTP/1.0\r\n\r\n")
        ours.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        ours.close()  # a reset, not an orderly end
        with theirs:
            done = subprocess.run([sys.executable, "-P", pp.__file__, "--serve-stdin", "--db", self.db],
                                  stdin=theirs, capture_output=True, text=True, timeout=60)
        self.assertEqual((done.returncode, "Traceback" in done.stderr), (0, False), done.stderr)
        self.assertIn("not delivered", done.stderr)

    def test_links(self):
        shown = pp.render_markdown("[a](https://example.org/) [b](/api/x) ![c](d.png) [e](javascript:f)")
        self.assertEqual(re.findall(r'href="([^"]*)"', shown), ["https://example.org/"])

    def test_changed_words_are_marked(self):
        old, new = pp.marked("You are <b> Hermes Agent, built. " + "same " * 80, "You are <b> Claude Code, built. " + "same " * 80)
        self.assertIn("<mark>Hermes</mark> <mark>Agent</mark>", old.replace("<mark>Hermes Agent</mark>", "<mark>Hermes</mark> <mark>Agent</mark>"))
        self.assertIn("You are &lt;b&gt; <mark>Claude", new)
        self.assertLess(new.count("same"), 20)

    def test_time_names_its_offset(self):
        self.assertRegex(pp.when(0), r"\(UTC[+-]\d\d:\d\d\)$")

    def test_cache(self):
        self.make([("desktop", 1, "You are small.")])
        cache = self.dir / "page.html"
        self.assertEqual(pp.current_page(self.db, cache)[0], 200)
        self.assertEqual(pp.current_page("/nonexistent", cache)[0], 200)
        old = time.time() - pp.CACHE_SECONDS - 1
        os.utime(cache, (old, old))
        self.assertEqual(pp.current_page("/nonexistent", cache)[0], 503)


if __name__ == "__main__":
    unittest.main()

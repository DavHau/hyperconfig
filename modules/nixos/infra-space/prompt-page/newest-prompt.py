"""The longest line, as HTML shows it, of the newest main prompt stored in the
state.db given (../test.nix looks for it on the page)."""

import html
import sqlite3
import sys

con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True, timeout=10)
(prompt,) = con.execute(
    "SELECT p.prompt FROM sessions s JOIN system_prompts p ON p.hash = s.system_prompt_hash"
    " ORDER BY s.source = 'desktop' DESC, s.started_at DESC LIMIT 1").fetchone()
print(html.escape(max(prompt.splitlines(), key=len)))

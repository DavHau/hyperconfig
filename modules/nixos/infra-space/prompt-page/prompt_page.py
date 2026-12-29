"""A page that shows the system prompts and tool definitions a hermes agent
sends to its model, read live from hermes' state database (./default.nix).

  prompt_page.py --db state.db --out page.html   write the page to a file
  prompt_page.py --db state.db --serve-stdin     answer one HTTP request on
                                                 the socket at stdin

Runs on hermes' own python: the step from the stored prompt to the request
(agent.anthropic_adapter), the credential patterns (agent.redact) and the
subagents' extra text come from the hermes that is installed, not from a copy.
"""

from __future__ import annotations

import argparse
import base64
import difflib
import hashlib
import html
import json
import os
import re
import socket
import sqlite3
import sys
import time
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler
from pathlib import Path

WINDOW_DAYS = 14
CACHE_SECONDS = 60
QUERY_SECONDS = 15
MAIN_KIND = "desktop"

# sessions.source -> (title, what it is); any other source is shown under its own name
KINDS = {
    "desktop": ("Main agent, in the chat app", "The agent its owner talks to."),
    "local": ("Main agent, in a terminal", "The same agent, opened in a text terminal instead of the app."),
    "subagent": ("Subagent", "A helper the main agent starts for one task. It knows nothing of the main conversation."),
    "oneshot": ("Unattended job", "A run nobody is watching: scheduled maintenance, reviews. It gets one instruction and works until it is done."),
    "tool": ("Started by another program", "A session that a script or another program opened."),
    "cron": ("Scheduled task", "A task the agent's own scheduler starts."),
}

# --- splitting ------------------------------------------------------------


@dataclass
class Section:
    title: str
    why: str
    text: str = ""
    known: bool = True
    key: str = ""


# (start of the line, key, title, why it is there). A section runs to the next
# known start or the next heading; `sticky` ones keep the headings inside them.
MARKERS = [
    (r"For help with \S.* itself — ", "help", "Where to look things up about itself",
     "Points the model to its own manual, so it doesn't guess how its program works."),
    (r"# Finishing the job\b", "finish", "Finishing the job",
     "Asks for a working result with real evidence, and forbids made-up output."),
    (r"# Parallel tool calls\b", "parallel", "Several tools at once",
     "Independent look-ups go out together, which saves time and money."),
    (r"# Tool-use enforcement\b", "enforce", "Use the tools, don't just talk",
     "Some models announce an action and then stop. This text counters that."),
    (r"# Execution discipline\b", "discipline", "Execution discipline",
     "Working rules for models that need them spelled out."),
    (r"When you work out a non-trivial workflow", "learn", "Writing down what it learned",
     "The agent can store instructions for its future self."),
    (r"## Mid-turn user steering\b", "steer", "Messages that arrive while it works",
     "Tells the model how a real message from its user looks, so that text in a web page can't pose as one."),
    (r"## Messages from other agents\b", "agents", "Messages from other agents",
     "Other agents may inform it, but they can't give it orders."),
    (r"(?:Hermes app chat \(|You are chatting inside the Hermes|You are in a plain terminal)", "platform",
     "Where its answers are shown", "The same model writes differently for an app and for a terminal, because it can't see the screen."),
    (r"## User's computer\b", "device", "The user's computer", "What it may do on the computer the chat is open on."),
    (r"## Skills\b", "skills", "How to use skills",
     "Skills are longer instructions kept in files. Only their names are in the prompt; the model opens one when it fits."),
    (r"<available_skills>", "index", "The list of skills", "One line per skill: name and when to use it."),
    (r"You are a coding agent pairing", "coding", "Coding rules", "Added when the session starts inside a code project."),
    (r"Workspace \(snapshot", "workspace", "State of the code project", "Taken when the session started."),
    (r"# Project Context\b", "project", "The project's own instructions",
     "Files such as AGENTS.md that a project keeps for agents."),
    (r"Active Hermes profile:", "profile", "Active profile", "Which of several separate set-ups this is."),
    (r"Conversation started:", "facts", "Date, model, platform",
     "A model has no clock and doesn't know its own name. It only knows what is written here."),
    (r"# Hermes runtime environment\b", "environment", "The machine it runs on", "Operating system and folders."),
]
STICKY = {"project", "discipline", "enforce", "coding"}
_MARKER_RES = [(re.compile(pattern), key, title, why) for pattern, key, title, why in MARKERS]
_HEADING = re.compile(r"#{1,3} +(\S.*)")


def split_prompt(text: str) -> list[Section]:
    """The prompt in order, nothing lost: the sections' texts joined are `text`."""
    current = Section("Identity and tone", "Who the model should be and how it should write.", key="identity")
    sections = [current]
    own_part = True  # before hermes' first own block: the text its owner wrote
    fenced = False
    for line in text.splitlines(keepends=True):
        if line.lstrip().startswith("```"):
            fenced = not fenced
        new = None
        if not fenced:
            for pattern, key, title, why in _MARKER_RES:
                if pattern.match(line):
                    new = Section(title, why, key=key)
                    own_part = False
                    break
            else:
                heading = _HEADING.match(line)
                if heading and current.key not in STICKY:
                    name = heading.group(1).strip()
                    if own_part:
                        new = Section(f"Standing orders: {name}", "Rules the agent's owner wrote for it.", key="orders")
                    else:
                        new = Section(name, "This page has no explanation for this part.", known=False)
        if new:
            current = new
            sections.append(current)
        current.text += line
    return [s for s in sections if s.text]


# --- masking --------------------------------------------------------------

# hermes' own marker
MASK = "«redacted-secret»"
_EXTRA_SECRETS = [
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\Z)", re.S),
    re.compile(r"\bAGE-SECRET-KEY-[A-Z0-9-]{10,}"),
    re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?"),
    re.compile(r"(?<=://)[^\s/:@]+:[^\s/@]+(?=@)"),
]
# the value only, the name before it stays readable. A value has a digit:
# "password: string" and "Bearer token" in prose are not credentials.
_VALUE = r"(?=[^\s'\"`,;]*\d)[^\s'\"`,;«]{8,}"
_NAMED_SECRETS = [
    re.compile(rf"(?i)(\bbearer\s+)({_VALUE})"),
    re.compile(rf"(?i)(\b[\w-]*(?:password|passwd|passphrase|secret|token|api[-_]?key)[\"']?\s*[:=]\s*[\"']?)({_VALUE})"),
]


def mask(text: str) -> str:
    """`text` without anything that looks like a credential. Raises rather than
    returning unmasked text."""
    from agent.redact import redact_sensitive_text

    redacted = redact_sensitive_text(text, force=True, file_read=True, redact_url_credentials=True)
    for other in ("[REDACTED PRIVATE KEY]", "***"):  # one marker for the reader
        if other not in text:
            redacted = redacted.replace(other, MASK)
    text = redacted
    for pattern in _EXTRA_SECRETS:
        text = pattern.sub(MASK, text)
    for pattern in _NAMED_SECRETS:
        text = pattern.sub(lambda m: m.group(1) + MASK, text)
    return text


def mask_all(value):
    if isinstance(value, str):
        return mask(value)
    if isinstance(value, list):
        return [mask_all(v) for v in value]
    if isinstance(value, dict):
        return {mask(k): mask_all(v) for k, v in value.items()}
    return value


# --- reading --------------------------------------------------------------


@dataclass
class Example:
    kind: str
    started: float
    model: str
    provider: str
    prompt: str
    tools: list[dict]
    sessions: int = 0
    variants: int = 0


class Unreadable(Exception):
    """Why the state can't be shown, in words for the page."""


def _connect(db: str) -> sqlite3.Connection:
    # Read-only. While hermes runs, the -wal and -shm files exist and a
    # read-only connection uses them. Without a -wal file nobody has the
    # database open and everything is in the main file: `immutable` then
    # keeps SQLite from trying to create the two.
    mode = "mode=ro" if os.path.exists(db + "-wal") else "mode=ro&immutable=1"
    con = sqlite3.connect(f"file:{db}?{mode}", uri=True, timeout=5)
    deadline = time.monotonic() + QUERY_SECONDS
    con.set_progress_handler(lambda: time.monotonic() > deadline, 10000)
    return con


def load(db: str, now: float) -> list[Example]:
    """The newest example of every kind of session, the main agent's first."""
    try:
        con = _connect(db)
        try:
            counts = con.execute(
                "SELECT source, count(*), count(DISTINCT system_prompt_hash) FROM sessions"
                " WHERE started_at > ? AND system_prompt_hash IS NOT NULL GROUP BY source",
                (now - WINDOW_DAYS * 86400,)).fetchall()
            found = {kind: (n, variants) for kind, n, variants in counts}
            found.setdefault(MAIN_KIND, (0, 0))  # the main agent, however long ago
            examples = []
            for kind, (n, variants) in found.items():
                row = con.execute(
                    "SELECT s.started_at, s.model, s.billing_provider, p.prompt, t.prompt FROM sessions s"
                    " JOIN system_prompts p ON p.hash = s.system_prompt_hash"
                    " LEFT JOIN system_prompts t ON t.hash = s.tool_names"
                    " WHERE s.source = ? ORDER BY s.started_at DESC LIMIT 1", (kind,)).fetchone()
                if row:
                    started, model, provider, prompt, tools = row
                    examples.append(Example(kind, started, model or "unknown", provider or "", mask(prompt),
                                            _tools(tools), n, variants))
        finally:
            con.close()
    except sqlite3.Error as e:
        raise Unreadable(f"hermes' state database can't be read right now ({e}).") from e
    if not examples:
        raise Unreadable("hermes' state database holds no session with a system prompt.")
    order = list(KINDS)
    examples.sort(key=lambda e: (order.index(e.kind) if e.kind in order else len(order), e.kind))
    return examples


def _tools(stored: str | None) -> list[dict]:
    """The stored tool catalogue as [{name, description, parameters}]."""
    try:
        functions = [t["function"] for t in json.loads(stored or "")["tools"]]
        return [mask_all({"name": f["name"], "description": f.get("description") or "",
                          "parameters": f.get("parameters") or {}}) for f in functions]
    except (ValueError, KeyError, TypeError):
        return []


# --- from the stored prompt to the request --------------------------------


@dataclass
class Sent:
    renamed: bool  # hermes rewrites this route's requests
    identity: str = ""
    prompt: str = ""
    tool_names: dict = field(default_factory=dict)


def sent_form(example: Example) -> Sent:
    """What hermes makes of the stored prompt for the request, by hermes' own
    function. Only its `anthropic` route with a subscription login is
    rewritten; the login itself isn't looked at here (the page says so)."""
    provider = example.provider or ("anthropic" if example.model.startswith("claude") else "")
    names = {t["name"]: t["name"] for t in example.tools}
    if provider != "anthropic":
        return Sent(False, "", example.prompt, names)
    from agent.anthropic_adapter import build_anthropic_kwargs

    request = build_anthropic_kwargs(
        model=example.model, max_tokens=1000, reasoning_config=None, is_oauth=True,
        messages=[{"role": "system", "content": example.prompt}, {"role": "user", "content": "-"}],
        tools=[{"type": "function", "function": dict(t)} for t in example.tools])
    blocks = [b["text"] for b in request["system"]]
    sent_names = [t["name"] for t in request.get("tools", [])]
    if len(sent_names) == len(names):
        names = dict(zip(names, sent_names))
    return Sent(True, blocks[0], "".join(blocks[1:]), names)


def subagent_extra(example: Example) -> str:
    """The text hermes adds to a subagent's stored prompt in the request."""
    from agent.subagents.progress import _build_child_system_prompt

    can_delegate = any(t["name"] == "delegate_task" for t in example.tools)
    # a path that doesn't exist: the real one would pull in the project's files
    return mask(_build_child_system_prompt(workspace_path="(the folder it works in)",
                                           role="orchestrator" if can_delegate else "leaf"))


# --- rendering ------------------------------------------------------------

esc = html.escape


def _markdown():
    from markdown_it import MarkdownIt

    md = MarkdownIt("commonmark", {"html": False, "breaks": True}).enable("table").disable("image")
    # a relative address would point into the dashboard
    md.validateLink = lambda url: bool(re.match(r"(?i)https?://", url))

    def link_open(self, tokens, idx, options, env):
        tokens[idx].attrSet("rel", "noopener noreferrer nofollow")
        return self.renderToken(tokens, idx, options, env)

    md.add_render_rule("link_open", link_open)
    return md


_MD = None


def render_markdown(text: str) -> str:
    """HTML of untrusted Markdown: raw HTML escaped, no images, and links only
    to what markdown-it's validateLink allows (no javascript:, data:, file:)."""
    global _MD
    _MD = _MD or _markdown()
    return _MD.render(text)


def _index_markdown(text: str) -> str:
    """The skill index, whose indentation Markdown would misread, as lists."""
    out = []
    for line in text.splitlines():
        if re.fullmatch(r"</?available_skills>", line):
            continue
        entry = re.fullmatch(r"\s+- ([^\s:]+): (.*)", line)
        group = re.fullmatch(r"\s+([^\s:]+):(?: (.*))?", line)
        if entry:
            out.append(f"- **{entry[1]}**: {entry[2]}")
        elif group:
            out += ["", f"*{group[1]}*" + (f": {group[2]}" if group[2] else ""), ""]
        else:
            out.append(line)
    return "\n".join(out)


def size(n: int) -> str:
    return f"{n:,} characters"


def tokens(n: int) -> str:
    return f"about {round(n / 4, -2):,.0f} tokens"


def when(ts: float) -> str:
    # the offset, not %Z: a zone file that is missing makes that a wrong name
    at = time.localtime(ts)
    offset = time.strftime("%z", at)
    return time.strftime("%d %B %Y, %H:%M", at) + f" (UTC{offset[:3]}:{offset[3:]})"


def marked(old: str, new: str) -> tuple[str, str]:
    """Both texts as HTML with the differing words marked and long equal
    stretches shortened."""
    a, b = re.findall(r"\s+|\w+|[^\w\s]", old), re.findall(r"\s+|\w+|[^\w\s]", new)
    left = right = ""
    steps = difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()
    for n, (step, i, j, k, m) in enumerate(steps):
        if step == "equal":
            words = a[i:j]
            if len(words) > 50:
                head = "" if n == 0 else "".join(words[:20])
                tail = "" if n == len(steps) - 1 else "".join(words[-20:])
                same = f"{esc(head)} […] {esc(tail)}"
            else:
                same = esc("".join(words))
            left, right = left + same, right + same
        else:
            left += f"<mark>{esc(''.join(a[i:j]))}</mark>" if j > i else ""
            right += f"<mark>{esc(''.join(b[k:m]))}</mark>" if m > k else ""
    return left, right


class Page:
    def __init__(self):
        self.ids = 0

    def fold(self, title: str, inner: str, *, note: str = "", anchor: str = "", cls: str = "") -> str:
        ident = f' id="{esc(anchor)}"' if anchor else ""
        return (f'<details class="fold {cls}"{ident}><summary><span class="t">{esc(title)}</span>'
                f'<span class="n">{esc(note)}</span></summary><div class="in">{inner}</div></details>')

    def views(self, text: str, rendered: str) -> str:
        """The rendered text with a switch to the raw one (CSS only)."""
        self.ids += 1
        ident = f"raw{self.ids}"
        return (f'<div class="views"><input type="checkbox" id="{ident}"><label for="{ident}">Raw text</label>'
                f'<div class="md">{rendered}</div><pre class="raw">{esc(text)}</pre></div>')

    def section(self, s: Section, sent: str, anchor: str = "") -> str:
        why = f'<p class="why">{esc(s.why)}</p>'
        shown = _index_markdown(s.text) if s.key == "index" else s.text
        body = why + self.views(s.text, render_markdown(shown))
        if sent != s.text:
            body += self.changes(s.text, sent)
        return self.fold(s.title, body, note=size(len(s.text)) + (", reworded on the way" if sent != s.text else ""),
                         anchor=anchor, cls="" if s.known else "unknown")

    @staticmethod
    def changes(stored: str, sent: str) -> str:
        old, new = stored.splitlines(), sent.splitlines()
        if len(old) != len(new):
            pairs = [(stored, sent)]
        else:
            pairs = [(a, b) for a, b in zip(old, new) if a != b]
        rows = "".join(f"<dt>Stored by hermes</dt><dd>{a}</dd><dt>Received by the model</dt><dd>{b}</dd>"
                       for a, b in (marked(*pair) for pair in pairs))
        return ('<div class="changed"><p>hermes rewords this part before sending it. Only the changed passages, '
                f"with the changed words marked:</p><dl>{rows}</dl></div>")

    def tool(self, t: dict, sent_name: str) -> str:
        properties = t["parameters"].get("properties") if isinstance(t["parameters"], dict) else None
        required = t["parameters"].get("required") or [] if isinstance(t["parameters"], dict) else []
        rows = ""
        for name, spec in (properties or {}).items():
            spec = spec if isinstance(spec, dict) else {}
            kind = spec.get("type") or ("one of several forms" if spec.get("anyOf") else "")
            kind = " or ".join(map(str, kind)) if isinstance(kind, list) else str(kind)
            must = "required" if name in required else "optional"
            rows += (f'<li><code>{esc(name)}</code> <span class="n">{esc(kind)}, {must}</span>'
                     f'{render_markdown(str(spec.get("description") or ""))}</li>')
        raw = json.dumps(t, indent=2, ensure_ascii=False)
        rendered = render_markdown(t["description"]) + (f'<h4>Parameters</h4><ul class="params">{rows}</ul>' if rows else "")
        renamed = f'<p class="why">The model sees it as <code>{esc(sent_name)}</code>.</p>' if sent_name != t["name"] else ""
        return self.fold(t["name"], renamed + self.views(raw, rendered), note=size(tool_size(t)))


def tool_size(t: dict) -> int:
    return len(json.dumps(t, ensure_ascii=False, separators=(",", ":")))


def sent_sections(sections: list[Section], sent: Sent) -> list[str]:
    """The sent text of every section. hermes only swaps words, so the lines
    match up; if they ever don't, the whole text goes to the first section."""
    lines = sent.prompt.splitlines(keepends=True)
    counts = [len(s.text.splitlines()) for s in sections]
    if sum(counts) != len(lines):
        return [sent.prompt] + [s.text for s in sections[1:]]
    out, at = [], 0
    for n in counts:
        out.append("".join(lines[at:at + n]))
        at += n
    return out


def _tool_difference(example: Example, main: Example) -> str:
    mine = {t["name"]: t for t in example.tools}
    theirs = {t["name"]: t for t in main.tools}
    if not mine:
        return "Its tool definitions are not stored."
    parts = []
    for text, names in (("without", theirs.keys() - mine.keys()), ("with, in addition,", mine.keys() - theirs.keys()),
                        ("with other wording for", {n for n in mine.keys() & theirs.keys() if mine[n] != theirs[n]})):
        if names:
            parts.append(text + " " + ", ".join(f"<code>{esc(n)}</code>" for n in sorted(names)))
    return "It gets the same tools as the main agent" + (", but " + "; ".join(parts) if parts else "") + "."


def render(examples: list[Example], now: float) -> str:
    page = Page()
    main = next((e for e in examples if e.kind == MAIN_KIND), examples[0])
    sections = split_prompt(main.prompt)
    sent = sent_form(main)
    sent_texts = sent_sections(sections, sent)
    tools_size = sum(tool_size(t) for t in main.tools)
    total = tools_size + len(sent.identity) + len(sent.prompt)

    main_html = "".join(page.section(s, text, f"part-{i}") for i, (s, text) in enumerate(zip(sections, sent_texts)))
    tools_html = "".join(page.tool(t, sent.tool_names.get(t["name"], t["name"])) for t in main.tools)
    if not tools_html:
        tools_html = "<p>This session's tool definitions are not stored.</p>"

    if sent.renamed:
        route = (
            f"<p>The model behind this agent is reached with a Claude subscription. For that route hermes puts one line in "
            f"front, <q>{esc(sent.identity)}</q>, replaces its own product name with “Claude Code” and its maker's with "
            f"“Anthropic”, and puts <code>mcp__</code> before every tool name (two tools, <code>session_search</code> and <code>memory</code>, would get other names). Each part above that is changed this way shows both versions.</p>"
            "<p><strong>How sure is this?</strong> The text in the sections is what hermes stored for the session. "
            "The changes are recalculated for this page with hermes' own code, on the assumption that the subscription route was used. "
            "They are not a recording of the network traffic. Anything the gateway or the model's provider adds after "
            "hermes would not show up here.</p>")
        identity = page.fold("The line put in front", f'<p class="why">Not in the stored prompt. Added when the request is sent.</p>'
                             f"<pre>{esc(sent.identity)}</pre>", note=size(len(sent.identity)))
    else:
        route = "<p>On this model's route hermes sends the stored text unchanged. That is read from hermes' code, not from recorded traffic.</p>"
        identity = ""

    # section text -> its place in the main prompt, to not repeat it below
    seen = {s.text.strip(): i for i, s in enumerate(sections)}
    others, toc_others = "", ""
    for e in examples:
        if e is main:
            continue
        title, what = KINDS.get(e.kind, (f"Other: {e.kind}", "A kind of session this page has no description for."))
        own = split_prompt(e.prompt)
        own_sent = sent_sections(own, sent_form(e))
        body = ""
        for s, text in zip(own, own_sent):
            if s.text.strip() in seen:
                body += (f'<p class="same"><a href="#part-{seen[s.text.strip()]}">{esc(s.title)}</a>'
                         f'<span class="n">same text as the main agent\'s</span></p>')
            else:
                body += page.section(s, text)
        note = ""
        if e.kind == "subagent":
            extra = subagent_extra(e)
            body += page.fold("Its role as a helper", '<p class="why">Not in the stored prompt. hermes adds it to every request; rebuilt here with '
                              "hermes' own code. If the folder holds project instructions, they are added too.</p>"
                              + page.views(extra, render_markdown(extra)), note=size(len(extra)))
            note = "<p class=\"left\">Left out: the task the main agent gave it. That is its first message, not part of the system prompt.</p>"
        elif e.kind == "oneshot":
            note = ("<p class=\"left\">Left out: the job's instruction, which is its first message. Some jobs also get the full text "
                    "of a skill added to the system prompt; hermes doesn't store that, so it can't be shown.</p>")
        count = (f"{e.variants:,} different prompt{'s' * (e.variants != 1)} in {e.sessions:,} session{'s' * (e.sessions != 1)} "
                 f"in the last {WINDOW_DAYS} days. This is the newest.")
        inner = f"<p>{esc(what)}</p><p class=\"n\">Started {esc(when(e.started))}, model {esc(e.model)}. {count}</p>{note}<p>{_tool_difference(e, main)}</p>{body}"
        others += page.fold(title, inner, note=size(len(e.prompt)), anchor=f"kind-{re.sub(r'[^a-z0-9]+', '-', e.kind.lower())}", cls="kind")

    toc = "".join(f'<li><a href="#part-{i}">{esc(s.title)}</a></li>' for i, s in enumerate(sections))
    masked = any("«redacted" in json.dumps([e.prompt, e.tools], ensure_ascii=False) for e in examples)
    masked_note = ("Text that looked like a password or key is replaced by a marker («redacted…»)." if masked
                   else "Passwords and keys would be replaced by a marker («redacted…»); none were found.")
    title, _ = KINDS.get(main.kind, (main.kind, ""))

    body = f"""
<header><h1>What the AI is told before you say a word</h1>
<p>A language model remembers nothing between requests. Before each answer, the program around it sends a long text first:
who the model should be, which rules apply, and which tools it may use. That text is the <strong>system prompt</strong>.
You normally never see it.</p>
<p>This page shows the real one of an AI agent called hermes that looks after a fleet of computers.
It goes out with <strong>every single request</strong>, ahead of the conversation.</p>
<p class="big">{total:,} characters <span class="n">{tokens(total)}, a rough estimate at 4 characters per token</span></p>
<p class="n">{esc(title)}, session started {esc(when(main.started))}, model {esc(main.model)}. Page made {esc(when(now))}.</p>
</header>
<nav><h2>In the order the model receives it</h2><ol>
<li><a href="#tools">Tools</a> <span class="n">{len(main.tools)} tools, {size(tools_size)}</span></li>
<li><a href="#prompt">System prompt</a> <span class="n">{len(sections)} parts, {size(len(sent.identity) + len(sent.prompt))}</span>
<details><summary>All parts</summary><ul>{toc}</ul></details></li>
<li>The conversation <span class="n">not shown here</span></li></ol>
<p><a href="#kinds">Other kinds of sessions</a> · <a href="#route">What changes on the way to the model</a></p>
<p class="buttons"><button type="button" id="open">Expand all</button> <button type="button" id="close">Collapse all</button></p></nav>
<main>
<section id="tools"><h2>1. The tools</h2>
<p>A model can only write text. To act, it writes the name of a tool and its inputs, and the program runs it and sends back the result.
This is the list it can choose from. Rarely used tools are only named inside <code>tool_search</code>, and their full description is loaded when needed.</p>
{tools_html}</section>
<section id="prompt"><h2>2. The system prompt</h2>
<p>Split into its parts for this page. The model gets it as one long text.</p>
{identity}{main_html}</section>
<section><h2>3. The conversation</h2><p>Only now comes what the user wrote, with all earlier messages and tool results. This page leaves that out.</p></section>
<section id="kinds"><h2>Other kinds of sessions</h2>
<p>The same agent also works in other ways, and each starts with its own version of the prompt.</p>{others or '<p>None recently.</p>'}</section>
<section id="route"><h2>What changes on the way to the model</h2>{route}<p>{masked_note}</p></section>
</main>"""
    return document(body)


STYLE = """
:root{color-scheme:dark light;--bg:#14161a;--fg:#e4e6ea;--dim:#9aa2ad;--card:#1d2026;--line:#323741;--link:#8ab8ff;--mark:#e0b060}
@media (prefers-color-scheme:light){:root{--bg:#fafafa;--fg:#1d2126;--dim:#5b6470;--card:#fff;--line:#d5d9df;--link:#1a56b0;--mark:#8a5a00}}
*{box-sizing:border-box}
body{margin:0 auto;max-width:52rem;padding:1.5rem 1rem 5rem;background:var(--bg);color:var(--fg);font:1rem/1.55 system-ui,sans-serif;overflow-wrap:anywhere}
h1{font-size:1.7rem;line-height:1.2}h2{font-size:1.25rem;margin-top:2.5rem}a{color:var(--link)}
.n{color:var(--dim);font-size:.87rem;font-weight:400}.big{font-size:1.4rem;font-weight:600}.big .n{display:block}
nav{border:1px solid var(--line);border-radius:.5rem;padding:0 1rem .4rem;margin:1.5rem 0}nav h2{font-size:1rem;margin:1rem 0 .5rem}
nav ol,nav ul{padding-left:1.4rem;margin:.4rem 0}nav summary{cursor:pointer;color:var(--dim);font-size:.9rem;padding:.3rem 0}nav li{padding:.12rem 0}
button{font:inherit;color:inherit;background:var(--card);border:1px solid var(--line);border-radius:.4rem;padding:.45rem .9rem;cursor:pointer}
.fold{background:var(--card);border:1px solid var(--line);border-radius:.5rem;margin:.5rem 0}
.fold>summary{cursor:pointer;padding:.7rem .9rem;list-style-position:inside}.fold>summary .t{font-weight:600;margin-right:.6rem}
.fold>summary .n{display:inline-block}.fold .fold{background:var(--bg)}.in{padding:0 .9rem .9rem}.unknown>summary .t{font-style:italic}
.why{color:var(--dim);margin:.2rem 0 .8rem}.left{border-left:3px solid var(--mark);padding-left:.7rem}
.same{margin:.5rem 0;padding:.5rem .9rem;border:1px dashed var(--line);border-radius:.5rem}.same .n{margin-left:.6rem}
.views>input{margin:0 .4rem 0 0;vertical-align:middle}.views>label{font-size:.9rem;color:var(--dim);cursor:pointer}
.views>.raw{display:none}.views>input:checked~.raw{display:block}.views>input:checked~.md{display:none}
pre{white-space:pre-wrap;overflow-wrap:anywhere;font:.85rem/1.5 ui-monospace,monospace;background:var(--bg);border:1px solid var(--line);border-radius:.4rem;padding:.7rem;margin:.6rem 0}
code{font:.88em ui-monospace,monospace;background:var(--bg);border:1px solid var(--line);border-radius:.25rem;padding:0 .25rem}pre code{border:0;padding:0}
.md h1,.md h2,.md h3,.md h4{font-size:1.05rem;margin:1rem 0 .4rem}.md ul,.md ol{padding-left:1.3rem}.md table{display:block;overflow-x:auto;border-collapse:collapse}.md td,.md th{border:1px solid var(--line);padding:.25rem .5rem}
.params{list-style:none;padding:0!important}.params li{border-top:1px solid var(--line);padding:.5rem 0}.params p{margin:.2rem 0}
.changed{border-left:3px solid var(--mark);padding-left:.7rem;margin-top:1rem}.changed dt{font-weight:600;font-size:.9rem;margin-top:.7rem}mark{background:var(--mark);color:var(--bg);border-radius:.2rem;padding:0 .15rem}.changed dd{margin:0}
"""

SCRIPT = """
const all=o=>document.querySelectorAll('main details').forEach(d=>{d.open=o});
document.getElementById('open').onclick=()=>all(true);
document.getElementById('close').onclick=()=>all(false);
const reveal=()=>{const t=location.hash&&document.getElementById(location.hash.slice(1));if(!t)return;
for(let d=t;d;d=d.parentElement)if(d.tagName==='DETAILS')d.open=true;t.scrollIntoView()};
addEventListener('hashchange',reveal);reveal();
addEventListener('click',e=>{const a=e.target.closest('a[href^="#"]');if(a&&a.hash===location.hash)reveal()});
"""


def _source(text: str) -> str:
    return "'sha256-" + base64.b64encode(hashlib.sha256(text.encode()).digest()).decode() + "'"


CSP = (f"default-src 'none'; style-src {_source(STYLE)}; script-src {_source(SCRIPT)}; "
       "base-uri 'none'; form-action 'none'; frame-ancestors 'none'")


def document(body: str) -> str:
    return ('<!doctype html><html lang="en"><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="dark light">'
            f"<title>What the AI is told first</title><style>{STYLE}</style></head><body>{body}<script>{SCRIPT}</script></body></html>")


def error_document(message: str) -> str:
    return document(f"<h1>The prompts can't be shown</h1><p>{esc(message)}</p><p>Reload the page to try again.</p>"
                    '<p hidden><button id="open"></button><button id="close"></button></p>')


# --- serving --------------------------------------------------------------


def current_page(db: str, cache: Path | None) -> tuple[int, bytes]:
    now = time.time()
    if cache:
        try:
            if 0 <= now - cache.stat().st_mtime < CACHE_SECONDS:
                return 200, cache.read_bytes()
        except OSError:
            pass
    try:
        page = render(load(db, now), now).encode()
    except Unreadable as e:
        return 503, error_document(str(e)).encode()
    except Exception as e:  # the type only: a message could quote the prompt
        print(f"rendering failed: {type(e).__name__}", file=sys.stderr)
        return 500, error_document(f"Making the page failed ({type(e).__name__}).").encode()
    if cache:
        fresh = cache.with_name(f"{cache.name}.{os.getpid()}")
        try:
            fresh.write_bytes(page)
            fresh.replace(cache)
        except OSError as e:
            print(f"cache not written: {e.strerror}", file=sys.stderr)
    return 200, page


class Handler(BaseHTTPRequestHandler):
    server_version = "prompt-page"
    sys_version = ""
    timeout = 10
    db = ""
    peer = ""
    cache: Path | None = None

    def log_message(self, format, *args):  # nginx logs the requests
        pass

    def _send(self, code: int, body: bytes) -> None:
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        if code == 405:
            self.send_header("Allow", "GET, HEAD")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        if self.peer and self.client_address[0] != self.peer:
            self._send(403, error_document("Forbidden.").encode())
        elif self.path.partition("?")[0] != "/prompts":
            self._send(404, error_document("There is no such page.").encode())
        else:
            self._send(*current_page(self.db, self.cache))

    do_HEAD = do_GET

    def _refuse(self):
        self._send(405, error_document("This page can only be read.").encode())

    do_POST = do_PUT = do_PATCH = do_DELETE = do_OPTIONS = _refuse


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.partition("\n\n")[0])
    ap.add_argument("--db", required=True)
    ap.add_argument("--out", type=Path)
    ap.add_argument("--serve-stdin", action="store_true")
    ap.add_argument("--peer", default="", help="the only client address answered")
    ap.add_argument("--cache", type=Path)
    args = ap.parse_args()
    if args.out:
        code, page = current_page(args.db, None)
        args.out.write_bytes(page)
        sys.exit(code != 200)
    if args.serve_stdin:
        Handler.db, Handler.peer, Handler.cache = args.db, args.peer, args.cache
        try:
            with socket.socket(fileno=os.dup(0)) as client:
                Handler(client, client.getpeername(), None)
        except OSError as e:  # the browser left before the page was ready
            print(f"not delivered: {e.strerror or e}", file=sys.stderr)


if __name__ == "__main__":
    main()

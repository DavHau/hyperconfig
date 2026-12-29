"""inputs-bump-pins: the weekly inputs bump's deterministic helper
(../inputs-bump.nix, ./SKILL.md). No LLM, no judgement: it lists, checks
and rewrites; the agent decides.

  inputs                the root flake inputs the run moves with `nix flake
                        update`: every root input of flake.lock that is a
                        node of its own (not a `follows`), not a path, not
                        nixpkgs (the nightly nixpkgs bump's) or searxng
                        (moved by that bump too)
  list                  every pin of ./pins.json: id, followed or frozen
                        (and why), its current value in the repo
  check [--only ID]     the followed pins whose upstream has a newer
                        version, one JSON object per line
  set ID VALUE          move pin ID to VALUE: rewrite its version/rev
                        strings, prefetch and write the new source hash,
                        put a placeholder into each derived hash (vendor
                        hashes: build, take the `got:` hash); prints `next:`
                        lines (lock updates, builds) for the agent
  audit                 every .nix file with a fetcher call is registered
                        in ./pins.json (followed or frozen) and every
                        registered regex matches exactly once; exit 1 if not
  log INPUT [OLD NEW]   the commits between two revs of a root input
                        (default: main@origin's lock -> the working copy's),
                        from a treeless clone cached in ~/.cache/inputs-bump
  guard                 the lock check before the push (at the workspace
                        root): root nixpkgs and searxng nodes are
                        main@origin's byte for byte; every other moved root
                        input keeps its `original` (unless a commit message
                        has `flake.lock: node <node>: <why>`) and its new rev
                        descends from the old one and is on the input's ref
                        (an ancestor of, or equal to, the ref's tip now) -
                        for every changed node, root inputs and the nodes
                        of their own locks alike; and every followed pin
                        that moved is an upstream release / a commit on its
                        branch, with the prefetched source hash.
                        Last line `inputs-bump-guard: PASS` or exit 1.
  changed OLD NEW       attributes whose `nixpkgs-bump-eval` log (their
                        drvPath) differs between two log dirs: what to build

ROOT is the flake's root (default: cwd). Network: `git ls-remote` and
treeless `git fetch` (no API rate limit; nixpkgs' ancestry: GitHub's
compare API, two calls a node), npm's and PyPI's JSON, `nix flake
prefetch` / `nix store prefetch-file`. Every outside call goes through the
`Net` class, which the tests (./test_pins.py) replace.
"""

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.request

PLACEHOLDER = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
REGISTRY = "modules/nixos/infra-space/inputs-bump/pins.json"
# the nightly nixpkgs bump's inputs (../nixpkgs-bump/SKILL.md)
NOT_OURS = ("nixpkgs", "searxng", "nixpkgs-kernel")
FETCHER = re.compile(
    r"\b(fetchFromGitHub|fetchFromGitLab|fetchFromGitea|fetchFromCodeberg|fetchFromSourcehut"
    r"|fetchurl|fetchzip|fetchgit|fetchPypi|fetchNpmDeps|fetchPnpmDeps|fetchYarnDeps"
    r"|fetchCargoVendor|dockerTools\.pullImage|builtins\.fetch(?:Tarball|Git|url|Tree))\b"
)
SKIP_DIRS = {".git", ".jj", ".sbox", "node_modules"}


class Fail(Exception):
    pass


# --- outside world ---------------------------------------------------------


class Net:
    """Every network or nix call; ./test_pins.py swaps in a stub."""

    def run(self, argv, cwd=None, timeout=1800):
        try:
            p = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise Fail(f"{' '.join(argv[:4])}: no answer in {timeout} s")
        if p.returncode != 0:
            raise Fail(f"{' '.join(argv[:4])}: {p.stderr.strip()[-400:]}")
        return p.stdout

    def http_json(self, url):
        req = urllib.request.Request(url, headers={"Accept": "application/json", "User-Agent": "inputs-bump-pins"})
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)

    def ls_remote(self, url, pattern=None):
        """{ref: rev} of a remote (tags peeled to commits where git shows them)."""
        argv = ["git", "ls-remote", url] + ([pattern] if pattern else [])
        out = {}
        for line in self.run(argv).splitlines():
            rev, _, ref = line.partition("\t")
            if ref.endswith("^{}"):
                out[ref[:-3]] = rev
            else:
                out.setdefault(ref, rev)
        return out

    def prefetch_flake(self, ref):
        return json.loads(self.run(["nix", "flake", "prefetch", "--json", ref]))

    def prefetch_file(self, url, unpack=False):
        argv = ["nix", "store", "prefetch-file", "--json"] + (["--unpack"] if unpack else []) + [url]
        return json.loads(self.run(argv))["hash"]

    def git(self, *args, cwd=None):
        return self.run(["git"] + list(args), cwd=cwd)


# --- versions --------------------------------------------------------------


def vkey(v):
    """Sort key of a version string: its numeric parts, then the rest."""
    nums = [int(x) for x in re.findall(r"\d+", v)]
    return (nums, v)


def newest(values):
    return max(values, key=vkey) if values else None


def newer(latest, current):
    return latest is not None and latest != current and vkey(latest) > vkey(current)


# --- registry --------------------------------------------------------------


def load_registry(root, path=None):
    with open(os.path.join(root, path or REGISTRY)) as f:
        reg = json.load(f)
    ids = [p["id"] for p in reg["pins"]]
    dup = {i for i in ids if ids.count(i) > 1}
    if dup:
        raise Fail(f"pins.json: duplicate ids {sorted(dup)}")
    for p in reg["pins"]:
        if p.get("follow"):
            for k in ("version", "upstream"):
                if k not in p:
                    raise Fail(f"pins.json: followed pin {p['id']} has no {k}")
        elif not p.get("reason"):
            raise Fail(f"pins.json: frozen pin {p['id']} has no reason")
    return reg


def regexes(spec):
    return spec if isinstance(spec, list) else [spec]


def one_match(text, rx, pin, what):
    ms = list(re.finditer(rx, text, re.M))
    if len(ms) != 1:
        raise Fail(f"{pin['id']}: {what} regex matches {len(ms)} times in {pin['file']} (want 1): {rx}")
    return ms[0]


def read(root, pin):
    with open(os.path.join(root, pin["file"])) as f:
        return f.read()


def current(root, pin):
    """The pin's value now (the first `version` regex's group v)."""
    text = read(root, pin)
    return one_match(text, regexes(pin["version"])[0], pin, "version").group("v")


def latest(net, pin):
    up = pin["upstream"]
    kind = up["type"]
    if kind == "github-tag":
        refs = net.ls_remote(f"https://github.com/{up['repo']}", "refs/tags/*")
        rx = re.compile(up["tag"])
        found = {}
        for ref in refs:
            m = rx.match(ref[len("refs/tags/"):]) if ref.startswith("refs/tags/") else None
            if m:
                found[m.group("v")] = ref[len("refs/tags/"):]
        return newest(list(found))
    if kind == "github-branch":
        refs = net.ls_remote(f"https://github.com/{up['repo']}", f"refs/heads/{up['branch']}")
        rev = refs.get(f"refs/heads/{up['branch']}")
        if not rev:
            raise Fail(f"{pin['id']}: no branch {up['branch']} on {up['repo']}")
        return rev
    if kind == "npm":
        return net.http_json(f"https://registry.npmjs.org/{up['package']}")["dist-tags"]["latest"]
    if kind == "pypi":
        return net.http_json(f"https://pypi.org/pypi/{up['package']}/json")["info"]["version"]
    raise Fail(f"{pin['id']}: unknown upstream type {kind}")


def check(root, net, reg, only=None):
    out = []
    for pin in reg["pins"]:
        if not pin.get("follow") or (only and pin["id"] != only):
            continue
        cur = current(root, pin)
        try:
            new = latest(net, pin)
        except Exception as e:  # one unreachable upstream must not hide the rest
            out.append({"id": pin["id"], "current": cur, "error": str(e)})
            continue
        branch = pin["upstream"]["type"] == "github-branch"
        moved = (new != cur) if branch else newer(new, cur)
        out.append({"id": pin["id"], "current": cur, "latest": new, "newer": moved,
                    "group": pin.get("group"), "upstream": pin["upstream"]})
    return out


# --- set -------------------------------------------------------------------


def src_hash(net, pin, value):
    f = pin.get("fetch")
    if not f:
        return None
    t = f["type"]
    if t == "github":
        ref = f.get("ref", "{v}").format(v=value)
        return net.prefetch_flake(f"github:{f['repo']}/{ref}")["hash"]
    if t == "url":
        return net.prefetch_file(f["url"].format(v=value), unpack=f.get("unpack", False))
    if t == "pypi":
        rel = net.http_json(f"https://pypi.org/pypi/{f['package']}/{value}/json")["urls"]
        files = [u for u in rel if u["packagetype"] == f.get("packagetype", "sdist")]
        if not files:
            raise Fail(f"{pin['id']}: PyPI has no {f.get('packagetype', 'sdist')} of {value}")
        return net.prefetch_file(files[0]["url"])
    raise Fail(f"{pin['id']}: unknown fetch type {t}")


def replace_group(text, m, group, new):
    s, e = m.span(group)
    return text[:s] + new + text[e:]


def set_pin(root, net, reg, pin_id, value):
    pins = {p["id"]: p for p in reg["pins"]}
    if pin_id not in pins:
        raise Fail(f"no pin {pin_id} in pins.json")
    pin = pins[pin_id]
    if not pin.get("follow"):
        raise Fail(f"{pin_id} is frozen ({pin['reason']}): change pins.json first if that no longer holds")
    if pin["upstream"]["type"] == "github-branch" and not re.fullmatch(r"[0-9a-f]{40}", value):
        raise Fail(f"{pin_id}: a branch pin takes a 40-hex commit, not {value!r}")
    # the value lands inside a Nix string and a URL: upstream's version
    # strings are untrusted, so nothing that could close the string,
    # interpolate (${) or walk a path
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,63}", value) or ".." in value:
        raise Fail(f"{pin_id}: refusing version {value!r} (allowed: letters, digits, . _ + -)")
    text = read(root, pin)
    old = one_match(text, regexes(pin["version"])[0], pin, "version").group("v")
    for rx in regexes(pin["version"]):
        m = one_match(text, rx, pin, "version")
        text = replace_group(text, m, "v", value)
    h = src_hash(net, pin, value)
    if h:
        m = one_match(text, pin["hash"], pin, "hash")
        text = replace_group(text, m, "h", h)
    for rx in pin.get("derived", []):
        m = one_match(text, rx, pin, "derived")
        text = replace_group(text, m, "h", PLACEHOLDER)
    with open(os.path.join(root, pin["file"]), "w") as f:
        f.write(text)
    lines = [f"{pin_id}: {old} -> {value} in {pin['file']}"]
    if h:
        lines.append(f"  source hash {h}")
    if pin.get("derived"):
        lines.append(f"next: build to refresh the derived hash(es) (placeholder {PLACEHOLDER}, take `got:`)")
    for cmd in pin.get("after", []):
        lines.append(f"next: {cmd}")
    for attr in pin.get("checks", []):
        lines.append(f"next: nixpkgs-bump-nix build -L --no-link .#{attr}")
    if pin.get("recipe"):
        lines.append(f"recipe: {pin['recipe']}")
    return lines


# --- audit -----------------------------------------------------------------


def nix_files(root):
    for d, dirs, files in os.walk(root):
        dirs[:] = sorted(x for x in dirs if x not in SKIP_DIRS and not x.startswith("result"))
        for f in sorted(files):
            if f.endswith(".nix"):
                yield os.path.relpath(os.path.join(d, f), root)


def audit(root, reg):
    problems = []
    known = {p["file"] for p in reg["pins"]} | set(reg.get("ignore", {}))
    for rel in nix_files(root):
        with open(os.path.join(root, rel), errors="replace") as f:
            # drop comments (a `#` at a line's start or after a space; a
            # URL's fragment stays)
            code = "\n".join(re.sub(r"(^|\s)#.*$", "", line) for line in f.read().splitlines())
        if FETCHER.search(code) and rel not in known:
            problems.append(f"unregistered: {rel} fetches something; add it to pins.json (followed, frozen with a reason, or under `ignore` when it only names a fetcher)")
    for pin in reg["pins"]:
        if not os.path.exists(os.path.join(root, pin["file"])):
            problems.append(f"{pin['id']}: {pin['file']} does not exist")
            continue
        text = read(root, pin)
        rxs = []
        if pin.get("follow"):
            rxs = [("version", r) for r in regexes(pin["version"])]
            if pin.get("fetch"):
                rxs.append(("hash", pin["hash"]))
            rxs += [("derived", r) for r in pin.get("derived", [])]
        for what, rx in rxs:
            try:
                one_match(text, rx, pin, what)
            except Fail as e:
                problems.append(str(e))
    for rel in reg.get("ignore", {}):
        if not os.path.exists(os.path.join(root, rel)):
            problems.append(f"ignore: {rel} does not exist")
    return problems


# --- flake inputs ----------------------------------------------------------


def bumpable(lock):
    nodes = lock["nodes"]
    out = []
    for name, node in sorted(nodes[lock.get("root", "root")]["inputs"].items()):
        if not isinstance(node, str) or name in NOT_OURS:
            continue
        if nodes[node].get("locked", {}).get("type") == "path":
            continue
        out.append(name)
    return out


def root_node(lock, name):
    ref = lock["nodes"][lock.get("root", "root")]["inputs"].get(name)
    return ref if isinstance(ref, str) else None


def tarball_ok(original_url, locked_url):
    """A tarball lock is the archive the original URL names, resolved: a
    Gitea/Forgejo archive (`https://<h>/<o>/<r>/archive/<ref>.tar.gz` ->
    `https://<h>/api/v1/repos/<o>/<r>/archive/<rev>.tar.gz`) of the same
    repository, or a NixOS channel (`https://channels.nixos.org/nixos-<c>/
    nixexprs.tar.xz` -> `https://releases.nixos.org/nixos/<c>/nixos-.../
    nixexprs.tar.xz`). Anything else: not recognised (False)."""
    m = re.fullmatch(r"https://([A-Za-z0-9.-]+)/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)/archive/[A-Za-z0-9._/-]+\.tar\.gz", original_url or "")
    if m:
        h, o, r = m.groups()
        return re.fullmatch(rf"https://{re.escape(h)}/api/v1/repos/{re.escape(o)}/{re.escape(r)}/archive/[0-9a-f]{{40}}\.tar\.gz", locked_url or "") is not None
    m = re.fullmatch(r"https://channels\.nixos\.org/nixos-([A-Za-z0-9.-]+)/nixexprs\.tar\.xz", original_url or "")
    if m:
        c = re.escape(m.group(1))
        return re.fullmatch(rf"https://releases\.nixos\.org/nixos/{c}/nixos-[A-Za-z0-9.]+/nixexprs\.tar\.xz", locked_url or "") is not None
    return False


# Repositories whose ancestry GitHub's compare API answers (Clones.fetch):
# nixpkgs' history is over a million commits, and fetching it took the
# guard 30 min a run, or its timeout.
COMPARED = {
    "https://github.com/NixOS/nixpkgs.git": "NixOS/nixpkgs",
    "https://github.com/NixOS/nixpkgs": "NixOS/nixpkgs",  # a `git` lock (nixos-images')
}

REV = re.compile(r"[0-9a-f]{40}")
REF = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/+-]{0,127}")
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,99}")


def git_url(original):
    """The git URL of a github/git lock `original`; None for other types.
    Lock text is untrusted (it reaches git's argv): odd values fail."""
    t = original.get("type")
    if t == "github":
        owner, repo = original.get("owner", ""), original.get("repo", "")
        if not (NAME.fullmatch(owner) and NAME.fullmatch(repo)):
            raise Fail(f"odd github owner/repo {owner!r}/{repo!r}")
        return f"https://github.com/{owner}/{repo}.git"
    if t == "git":
        url = original.get("url", "")
        if not re.fullmatch(r"(https|ssh|file)://[A-Za-z0-9@._:/+~-]+", url):
            raise Fail(f"odd git url {url!r}")
        return url
    return None


class Clones:
    """Treeless clones (commits only) of inputs, cached across runs; for
    a COMPARED repository GitHub's compare API instead (the check
    ../nixpkgs-bump/guard.sh makes), the clone only when that fails."""

    def __init__(self, net, cache):
        self.net, self.cache = net, cache
        self.tip_source = {}  # clone dir -> (url, refspec) of its refs/tip
        self.compared = {}  # handle -> clone() arguments, for the fallback

    def fetch(self, original, revs=(), since=None):
        """(handle for is_ancestor, tip rev) of the input's ref."""
        url = git_url(original)
        if url not in COMPARED:
            return self.clone(original, revs, since)
        ref = original.get("ref")
        if ref is not None and (not REF.fullmatch(ref) or ".." in ref):
            raise Fail(f"odd ref {ref!r}")
        names = [f"refs/heads/{ref}", f"refs/tags/{ref}"] if ref else ["HEAD"]
        for name in names:
            tip = self.net.ls_remote(url, name).get(name)
            if tip:
                if not REV.fullmatch(tip):
                    raise Fail(f"odd tip {tip!r}")
                handle = f"{url} {ref or 'HEAD'}"
                self.compared[handle] = (original, tuple(revs), since)
                return handle, tip
        raise Fail(f"no ref {ref or 'HEAD'} on {url}")

    def compare(self, handle, a, b):
        """GitHub's answer to "is a an ancestor of b" (True/False); None
        when it gives none (unreachable, rate limit)."""
        repo = COMPARED[git_url(self.compared[handle][0])]
        try:
            status = self.net.http_json(f"https://api.github.com/repos/{repo}/compare/{a}...{b}?per_page=1")["status"]
            return {"ahead": True, "identical": True, "behind": False, "diverged": False}.get(status)
        except Exception:
            return None

    def clone(self, original, revs=(), since=None):
        """A bare treeless clone of the input's ref (refs/tip), back to
        `since` (unix time; a week of slack) when given: nixpkgs-sized
        histories stay small. Each rev in `revs` fetched too."""
        url = git_url(original)
        if not url:
            return None, None
        d = os.path.join(self.cache, re.sub(r"[^A-Za-z0-9._-]+", "_", url))
        if not os.path.isdir(d):
            os.makedirs(d)
            self.net.git("init", "-q", "--bare", d)
        ref = original.get("ref")
        if ref is not None and (not REF.fullmatch(ref) or ".." in ref):
            raise Fail(f"odd ref {ref!r}")
        # a branch or a tag (git resolves the short name on the remote)
        refspec = f"+{ref}:refs/tip" if ref else "+HEAD:refs/tip"
        depth = [f"--shallow-since={int(since) - 7 * 86400}"] if since else []
        self.net.git("fetch", "-q", "--filter=tree:0", *depth, "--end-of-options", url, refspec, cwd=d)
        for rev in revs:
            if rev:
                if not REV.fullmatch(rev):
                    raise Fail(f"odd rev {rev!r}")
                try:
                    self.net.git("cat-file", "-e", f"{rev}^{{commit}}", cwd=d)
                except Fail:
                    self.net.git("fetch", "-q", "--filter=tree:0", *depth, "--end-of-options", url, rev, cwd=d)
        self.tip_source[d] = (url, refspec)
        tip = self.net.git("rev-parse", "--verify", "refs/tip^{commit}", cwd=d).strip()
        return d, tip

    def is_ancestor(self, d, a, b):
        """a is b or an ancestor of it. A shallow clone (--shallow-since)
        can only prove yes: on a no it fetches the tip ref's full commit
        history (treeless, so commits only; one ref) and asks again."""
        if not (REV.fullmatch(a) and REV.fullmatch(b)):
            return False
        if d in self.compared:
            answer = self.compare(d, a, b)
            if answer is not None:
                return answer
            original, revs, since = self.compared[d]
            d, _ = self.clone(original, revs, since)
        for attempt in (0, 1):
            try:
                self.net.git("merge-base", "--is-ancestor", a, b, cwd=d)
                return True
            except Fail:
                pass
            if attempt or self.net.git("rev-parse", "--is-shallow-repository", cwd=d).strip() != "true":
                return False
            self.net.git("fetch", "-q", "--filter=tree:0", "--unshallow", "--end-of-options", *self.tip_source[d], cwd=d)
        return False


def unpinned(original):
    return {k: v for k, v in (original or {}).items() if k != "rev"}


def named(messages, node):
    return any(line.startswith(f"flake.lock: node {node}: ") for line in messages.splitlines())


def check_node(label, a, b, messages, clones, node, pinned_rev_ok):
    """One changed lock node: `a` main@origin's (None: new), `b` ours.
    (bad, ok) lines. The source (`original`) stays unless a commit message
    names the node; a github/git rev must be on the original's ref (its
    default branch when the ref is absent or a rev is pinned) and descend
    from main@origin's rev (a rewritten branch: named). `pinned_rev_ok`:
    a rev in `original` may move (a root input pinned by rev in
    flake.nix, afk); anywhere else a moved `original` needs the line."""
    bad, ok = [], []
    if a is not None:
        oa, ob = a.get("original"), b.get("original")
        if pinned_rev_ok:
            oa, ob = unpinned(oa), unpinned(ob)
        if oa != ob and not named(messages, node):
            return [f"{label}: its original changed ({a.get('original')} -> {b.get('original')}) without 'flake.lock: node {node}: <why>'"], []
    la, lb = (a or {}).get("locked", {}), b.get("locked", {})
    t = lb.get("type")
    if t == "path":
        return [f"{label}: moved to a path ({lb})"] if a is not None and la != lb else [], []
    if t == "tarball":
        if tarball_ok((b.get("original") or {}).get("url"), lb.get("url")):
            ok.append(f"{label}: tarball {lb.get('url')} (its original's repository; history not checked)")
        elif named(messages, node):
            ok.append(f"{label}: tarball {lb.get('url')} (named in a commit message)")
        else:
            bad.append(f"{label}: tarball {lb.get('url')} is not the archive of {(b.get('original') or {}).get('url')}")
        return bad, ok
    if t not in ("github", "git"):
        return [f"{label}: lock type {t!r} not checked; name it with 'flake.lock: node {node}: <why>'"] if not named(messages, node) else [], []
    old_rev, rev = la.get("rev"), lb.get("rev")
    if not rev or not REV.fullmatch(rev):
        return [f"{label}: odd rev {rev!r}"], []
    if old_rev == rev:
        if la != lb:
            bad.append(f"{label}: rev stayed but its lock node changed")
        return bad, ok
    original = dict(b.get("original") or {})
    pinned = original.pop("rev", None)
    if pinned and pinned != rev:
        return [f"{label}: locked rev {rev} is not its pinned {pinned}"], []
    try:
        d, tip = clones.fetch(original, revs=(old_rev, rev), since=la.get("lastModified"))
    except Fail as e:
        return [f"{label}: cannot fetch its history: {e}"], []
    where = original.get("ref") or "its default branch"
    try:
        on_ref = clones.is_ancestor(d, rev, tip)
        descends = not old_rev or clones.is_ancestor(d, old_rev, rev)
    except Fail as e:
        return [f"{label}: cannot check its history: {e}"], []
    if not on_ref:
        bad.append(f"{label}: {rev} is not on {where} (tip {tip[:8]}): a fork's commit?")
    elif not descends and not named(messages, node):
        bad.append(f"{label}: {rev[:8]} does not descend from main@origin's {old_rev[:8]} (a rewritten branch needs 'flake.lock: node {node}: <why>')")
    elif a is None:
        ok.append(f"{label}: NEW node {json.dumps(b.get('original'), sort_keys=True)} at {rev[:8]} on {where}")
    else:
        ok.append(f"{label}: {old_rev[:8]} -> {rev[:8]} on {where}")
    return bad, ok


def guard_locks(old, new, messages, clones):
    """Problems (empty = pass) and ok lines, for two parsed flake.locks.
    nixpkgs and searxng: byte for byte main@origin's. The root's input
    list: unchanged unless named. Every other node that changed (root
    inputs and every input's own lock nodes alike): check_node, and it
    must hang below one of our root inputs (`nix flake update <input>`
    brings that input's lock along) or be named."""
    bad, ok = [], []
    root = new.get("root", "root")
    for name in NOT_OURS:
        a, b = root_node(old, name), root_node(new, name)
        if a != b or (a and old["nodes"][a] != new["nodes"][b]):
            bad.append(f"{name} moved: the nightly nixpkgs bump's input, never this job's")
    ri_old = old["nodes"][old.get("root", "root")]["inputs"]
    ri_new = new["nodes"][root]["inputs"]
    if ri_old != ri_new and not named(messages, "root"):
        changed = sorted(k for k in set(ri_old) | set(ri_new) if ri_old.get(k) != ri_new.get(k))
        bad.append(f"the root's inputs changed ({', '.join(changed)}) and no commit message has 'flake.lock: node root: <why>'")
    roots = {root_node(new, n): n for n in ri_new if n not in NOT_OURS and root_node(new, n)}
    reach, todo = set(), list(roots)
    while todo:
        n = todo.pop()
        if n in reach:
            continue
        reach.add(n)
        todo += [v for v in new["nodes"][n].get("inputs", {}).values() if isinstance(v, str)]
    skip = {root} | {root_node(new, n) for n in NOT_OURS}
    for n in sorted(new["nodes"]):
        a, b = old["nodes"].get(n), new["nodes"][n]
        if n in skip or a == b:
            continue
        if n in roots:
            label = roots[n]
            a = old["nodes"].get(root_node(old, label) or "")
            if a == b:
                continue
            if a is None and not named(messages, n):
                bad.append(f"{label}: new input without 'flake.lock: node {n}: <why>'")
                continue
        else:
            label = f"node {n}"
            if n not in reach and not named(messages, n):
                bad.append(f"node {n} changed outside our inputs and no commit message has 'flake.lock: node {n}: <why>'")
                continue
        nb, nok = check_node(label, a, b, messages, clones, n, pinned_rev_ok=n in roots)
        bad += nb
        ok += nok
    return bad, ok


def guard_pins(reg, base_text, head_text, net, clones):
    """The followed pins of main@origin's registry that moved: the new
    value is an upstream release (a tag matching the pin's pattern, a
    published npm/PyPI version) or, for a branch pin, a commit on that
    branch descending from the old one; the source hash is what a fresh
    prefetch of that value says. `base_text`/`head_text`: file -> text
    (None: missing). Frozen pins are the reviews' (not mechanical)."""
    bad, ok = [], []
    for pin in reg["pins"]:
        if not pin.get("follow"):
            continue
        rx = regexes(pin["version"])[0]
        try:
            old = one_match(base_text(pin["file"]) or "", rx, pin, "version").group("v")
        except Fail:
            old = None
        head = head_text(pin["file"])
        try:
            new = one_match(head or "", rx, pin, "version").group("v")
            values = {one_match(head, r, pin, "version").group("v") for r in regexes(pin["version"])}
        except Fail as e:
            bad.append(f"pin {pin['id']}: {e}")
            continue
        if new == old:
            # same version, another source (owner, url, hash swapped):
            # the hash must still be what that version prefetches
            if pin.get("fetch") and base_text(pin["file"]) is not None:
                try:
                    h_old = one_match(base_text(pin["file"]), pin["hash"], pin, "hash").group("h")
                    h_new = one_match(head, pin["hash"], pin, "hash").group("h")
                    if h_old != h_new and src_hash(net, pin, new) != h_new:
                        bad.append(f"pin {pin['id']}: version {new} stayed but its source hash changed to one that is not the prefetched")
                except Exception as e:
                    bad.append(f"pin {pin['id']}: {e}")
            continue
        if len(values) != 1:
            bad.append(f"pin {pin['id']}: its version strings disagree ({sorted(values)})")
            continue
        up, label = pin["upstream"], f"pin {pin['id']}"
        try:
            if up["type"] == "github-branch":
                if not REV.fullmatch(new):
                    raise Fail(f"{new!r} is no commit")
                owner, repo = up["repo"].split("/", 1)
                d, tip = clones.fetch({"type": "github", "owner": owner, "repo": repo, "ref": up["branch"]},
                                      revs=(new,) + ((old,) if old and REV.fullmatch(old) else ()))
                if not clones.is_ancestor(d, new, tip):
                    raise Fail(f"{new[:8]} is not on {up['repo']} {up['branch']}: a fork's commit?")
                if old and REV.fullmatch(old) and not clones.is_ancestor(d, old, new):
                    raise Fail(f"{new[:8]} does not descend from {old[:8]}")
            elif up["type"] == "github-tag":
                tags = net.ls_remote(f"https://github.com/{up['repo']}", "refs/tags/*")
                trx = re.compile(up["tag"])
                if not any((m := trx.match(r[len("refs/tags/"):])) and m.group("v") == new for r in tags if r.startswith("refs/tags/")):
                    raise Fail(f"{up['repo']} has no release tag for {new}")
            elif up["type"] == "npm":
                if new not in net.http_json(f"https://registry.npmjs.org/{up['package']}").get("versions", {}):
                    raise Fail(f"npm has no {up['package']} {new}")
            elif up["type"] == "pypi":
                net.http_json(f"https://pypi.org/pypi/{up['package']}/{new}/json")
            if pin.get("fetch"):
                want = src_hash(net, pin, new)
                have = one_match(head, pin["hash"], pin, "hash").group("h")
                if want != have:
                    raise Fail(f"source hash {have} is not the prefetched {want}")
            ok.append(f"{label}: {old} -> {new}")
        except Exception as e:
            bad.append(f"{label}: {e}")
    return bad, ok


def jj(net, *args):
    return net.run(["jj", "--ignore-working-copy", "log", "--no-graph"] + list(args)).strip()


def guard(net, cache):
    root = net.run(["jj", "root"]).strip()
    if os.path.realpath(root) != os.path.realpath(os.getcwd()):
        raise Fail(f"run it at the workspace root ({root})")
    base = jj(net, "-r", "main@origin", "-T", "commit_id")
    if not jj(net, "-r", "main@origin & ::@", "-T", "commit_id"):
        raise Fail("@ does not descend from main@origin: fetch and rebase first")
    if jj(net, "-r", "(main@origin..@) & conflicts()", "-T", "commit_id"):
        raise Fail("conflicted commits between main@origin and @")
    if jj(net, "-r", "@", "-T", 'if(empty, "empty")') != "empty":
        raise Fail("@ is not empty: `jj new` first, so @- is what gets pushed")
    head = jj(net, "-r", "@-", "-T", "commit_id")
    if head == base:
        raise Fail("nothing on top of main@origin")
    if jj(net, "-r", '(main@origin..@-) & description(exact:"")', "-T", "commit_id"):
        raise Fail("an undescribed commit between main@origin and @-")
    messages = jj(net, "-r", "main@origin..@-", "-T", 'description ++ "\\n"')
    old = json.loads(net.git("show", f"{base}:flake.lock"))
    new = json.loads(net.git("show", f"{head}:flake.lock"))
    clones = Clones(net, cache)
    bad, ok = guard_locks(old, new, messages, clones)

    def at(commit):
        def text(path):
            try:
                return net.git("show", f"{commit}:{path}")
            except Fail:
                return None
        return text
    reg_text = at(base)(REGISTRY)
    if reg_text is None:
        ok.append("no pin registry on main@origin yet: pins not checked")
        return bad, ok
    reg = json.loads(reg_text)
    pb, pok = guard_pins(reg, at(base), at(head), net, clones)
    return bad + pb, ok + pok


def log_input(net, cache, root, name, old_rev=None, new_rev=None):
    with open(os.path.join(root, "flake.lock")) as f:
        new = json.load(f)
    node = root_node(new, name)
    if not node:
        raise Fail(f"no root input {name}")
    if not old_rev:
        commit = net.run(["jj", "--ignore-working-copy", "log", "--no-graph", "-r", "main@origin", "-T", "commit_id"], cwd=root).strip()
        base = json.loads(net.git("show", f"{commit}:flake.lock", cwd=root))
        n_old = root_node(base, name)
        old_rev = base["nodes"][n_old]["locked"].get("rev") if n_old else None
        since = base["nodes"][n_old]["locked"].get("lastModified") if n_old else None
    else:
        since = None
    new_rev = new_rev or new["nodes"][node]["locked"].get("rev")
    original = new["nodes"][node]["original"]
    c = Clones(net, cache)
    d, _ = c.clone(original, revs=(old_rev, new_rev), since=since)
    if not d:
        raise Fail(f"{name}: no git history ({original.get('type')})")
    rng = f"{old_rev}..{new_rev}" if old_rev else new_rev
    return net.git("log", "--format=%h %ad %s", "--date=short", rng, cwd=d)


def changed(old_dir, new_dir):
    """Attributes whose evaluation differs between two nixpkgs-bump-eval
    log dirs (each `<attr>.log` holds the drvPath/out it printed): the ones
    a run must build. New attributes count; `*.names.log` do not."""
    def logs(d):
        return {f[:-4] for f in os.listdir(d) if f.endswith(".log") and not f.endswith(".names.log")}

    out = []
    for attr in sorted(logs(new_dir)):
        with open(os.path.join(new_dir, attr + ".log"), errors="replace") as f:
            new = f.read().strip()
        old = None
        if os.path.exists(os.path.join(old_dir, attr + ".log")):
            with open(os.path.join(old_dir, attr + ".log"), errors="replace") as f:
                old = f.read().strip()
        if old != new:
            out.append(attr)
    return out


# --- cli -------------------------------------------------------------------


def main(argv=None, net=None):
    ap = argparse.ArgumentParser(prog="inputs-bump-pins", description="the weekly inputs bump's helper")
    ap.add_argument("--root", default=".")
    ap.add_argument("--registry", default=None, help=f"default: ROOT/{REGISTRY}")
    ap.add_argument("--cache", default=os.path.expanduser("~/.cache/inputs-bump/git"))
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("inputs")
    sub.add_parser("list")
    s = sub.add_parser("check")
    s.add_argument("--only")
    s = sub.add_parser("set")
    s.add_argument("id")
    s.add_argument("value")
    sub.add_parser("audit")
    s = sub.add_parser("log")
    s.add_argument("input")
    s.add_argument("old", nargs="?")
    s.add_argument("new", nargs="?")
    sub.add_parser("guard")
    s = sub.add_parser("changed")
    s.add_argument("old_dir")
    s.add_argument("new_dir")
    a = ap.parse_args(argv)
    net = net or Net()
    root = a.root
    try:
        if a.cmd == "inputs":
            with open(os.path.join(root, "flake.lock")) as f:
                print("\n".join(bumpable(json.load(f))))
        elif a.cmd == "list":
            for p in load_registry(root, a.registry)["pins"]:
                if p.get("follow"):
                    print(f"follow  {p['id']:28} {current(root, p):44} {p['file']}")
                else:
                    print(f"frozen  {p['id']:28} {p['file']}: {p['reason']}")
        elif a.cmd == "check":
            for r in check(root, net, load_registry(root, a.registry), a.only):
                print(json.dumps(r, sort_keys=True))
        elif a.cmd == "set":
            print("\n".join(set_pin(root, net, load_registry(root, a.registry), a.id, a.value)))
        elif a.cmd == "audit":
            problems = audit(root, load_registry(root, a.registry))
            for p in problems:
                print(f"inputs-bump-pins audit: {p}")
            if problems:
                return 1
            print("inputs-bump-pins audit: ok")
        elif a.cmd == "log":
            sys.stdout.write(log_input(net, a.cache, root, a.input, a.old, a.new))
        elif a.cmd == "changed":
            print("\n".join(changed(a.old_dir, a.new_dir)))
        elif a.cmd == "guard":
            try:
                bad, ok = guard(net, a.cache)
            except Fail as e:
                bad, ok = [str(e)], []
            for line in ok:
                print(f"inputs-bump-guard: ok: {line}")
            for line in bad:
                print(f"inputs-bump-guard: FAIL: {line}")
            if bad:
                print("inputs-bump-guard: push nothing")
                return 1
            print("inputs-bump-guard: PASS")
    except Fail as e:
        print(f"inputs-bump-pins: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

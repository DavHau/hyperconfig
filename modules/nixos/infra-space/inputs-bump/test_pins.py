"""Unit tests of ./pins.py, run by ../inputs-bump.nix at build time (no
network: a stub Net answers ls-remote, registries, prefetches and git)."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest

import pins

A = "a" * 40
B = "b" * 40
C = "c" * 40


class StubNet(pins.Net):
    def __init__(self, refs=None, http=None, flakes=None, files=None):
        self.refs, self.http, self.flakes, self.files = refs or {}, http or {}, flakes or {}, files or {}
        self.calls = []

    def ls_remote(self, url, pattern=None):
        self.calls.append(("ls-remote", url, pattern))
        if url not in self.refs:
            raise pins.Fail(f"unreachable {url}")
        return self.refs[url]

    def http_json(self, url):
        self.calls.append(("http", url))
        return self.http[url]

    def prefetch_flake(self, ref):
        self.calls.append(("flake", ref))
        return {"hash": self.flakes[ref]}

    def prefetch_file(self, url, unpack=False):
        self.calls.append(("file", url, unpack))
        return self.files[url]


PKG = '''{ fetchFromGitHub }:
buildGoModule rec {
  pname = "tool";
  version = "1.2.0";
  src = fetchFromGitHub {
    owner = "o";
    repo = "tool";
    rev = "v${version}";
    hash = "sha256-OLDSRC=";
  };
  vendorHash = "sha256-OLDVENDOR=";
}
'''

PY = '''{ fetchPypi }:
let
  dep = buildPythonPackage rec {
    pname = "dep";
    version = "1.0.0";
    src = fetchPypi { inherit pname version; hash = "sha256-DEP="; };
  };
in
buildPythonPackage rec {
  pname = "main";
  version = "2.0.0";
  src = fetchPypi {
    inherit pname version;
    hash = "sha256-MAIN=";
  };
}
'''

FLAKE = '''{
  inputs.afk.url = "github:DavHau/afk/%s";
}
''' % A

REG = {
    "pins": [
        {"id": "tool", "file": "pkgs/tool.nix", "follow": True,
         "version": '^  version = "(?P<v>[^"]+)";',
         "upstream": {"type": "github-tag", "repo": "o/tool", "tag": r"^v(?P<v>\d+\.\d+\.\d+)$"},
         "fetch": {"type": "github", "repo": "o/tool", "ref": "v{v}"},
         "hash": r'rev = "v\$\{version\}";\n\s*hash = "(?P<h>[^"]+)";',
         "derived": ['vendorHash = "(?P<h>[^"]+)";'],
         "checks": ["packages.x86_64-linux.tool"]},
        {"id": "main", "file": "pkgs/py.nix", "follow": True,
         "version": 'pname = "main";\\n\\s*version = "(?P<v>[^"]+)";',
         "upstream": {"type": "pypi", "package": "main"},
         "fetch": {"type": "pypi", "package": "main"},
         "hash": 'pname = "main";\\n\\s*version = "[^"]+";\\n(?:.*\\n)*?\\s*hash = "(?P<h>[^"]+)";'},
        {"id": "afk", "file": "flake.nix", "follow": True,
         "version": 'afk\\.url = "github:DavHau/afk/(?P<v>[0-9a-f]{40})";',
         "upstream": {"type": "github-branch", "repo": "DavHau/afk", "branch": "main"},
         "after": ["nixpkgs-bump-nix flake update afk"]},
        {"id": "frozen", "file": "pkgs/frozen.nix", "follow": False, "reason": "kept on purpose"},
    ],
    "ignore": {"pkgs/helper.nix": "no pin"},
}


class Repo(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        os.makedirs(os.path.join(self.root, "pkgs"))
        os.makedirs(os.path.join(self.root, os.path.dirname(pins.REGISTRY)))
        self.write("pkgs/tool.nix", PKG)
        self.write("pkgs/py.nix", PY)
        self.write("pkgs/frozen.nix", '{ fetchurl }: fetchurl { url = "x"; hash = "y"; }\n')
        self.write("pkgs/helper.nix", "{ fetchPnpmDeps }: fetchPnpmDeps\n")
        self.write("pkgs/plain.nix", "{ }: { a = 1; } # fetchurl in a comment only\n")
        self.write("flake.nix", FLAKE)
        self.write(pins.REGISTRY, json.dumps(REG))

    def tearDown(self):
        shutil.rmtree(self.root)

    def write(self, rel, text):
        with open(os.path.join(self.root, rel), "w") as f:
            f.write(text)

    def read(self, rel):
        with open(os.path.join(self.root, rel)) as f:
            return f.read()

    def reg(self):
        return pins.load_registry(self.root)


class Versions(unittest.TestCase):
    def test_numeric_order(self):
        self.assertEqual(pins.newest(["1.9.0", "1.10.0", "1.2.3"]), "1.10.0")
        self.assertTrue(pins.newer("0.1.15", "0.1.13"))
        self.assertFalse(pins.newer("0.1.13", "0.1.13"))
        self.assertFalse(pins.newer("0.1.9", "0.1.13"))
        self.assertFalse(pins.newer(None, "1"))


class Check(Repo):
    def net(self):
        return StubNet(
            refs={
                "https://github.com/o/tool": {"refs/tags/v1.2.0": A, "refs/tags/v1.10.0": B,
                                              "refs/tags/v2.0.0-rc1": C, "refs/tags/nightly": C},
                "https://github.com/DavHau/afk": {"refs/heads/main": B},
            },
            http={"https://pypi.org/pypi/main/json": {"info": {"version": "2.0.0"}}},
        )

    def test_reports_newer_only_by_rule(self):
        out = {r["id"]: r for r in pins.check(self.root, self.net(), self.reg())}
        self.assertNotIn("frozen", out)
        self.assertEqual((out["tool"]["latest"], out["tool"]["newer"]), ("1.10.0", True))  # rc and non-matching tags ignored
        self.assertEqual((out["main"]["latest"], out["main"]["newer"]), ("2.0.0", False))
        self.assertEqual((out["afk"]["current"], out["afk"]["latest"], out["afk"]["newer"]), (A, B, True))

    def test_unreachable_upstream_is_an_error_line_not_a_crash(self):
        net = self.net()
        del net.refs["https://github.com/o/tool"]
        out = {r["id"]: r for r in pins.check(self.root, net, self.reg())}
        self.assertIn("unreachable", out["tool"]["error"])
        self.assertIn("latest", out["afk"])

    def test_only(self):
        out = pins.check(self.root, self.net(), self.reg(), only="afk")
        self.assertEqual([r["id"] for r in out], ["afk"])


class Set(Repo):
    def test_set_rewrites_version_hash_and_placeholders(self):
        net = StubNet(flakes={"github:o/tool/v1.10.0": "sha256-NEWSRC="})
        lines = pins.set_pin(self.root, net, self.reg(), "tool", "1.10.0")
        text = self.read("pkgs/tool.nix")
        self.assertIn('version = "1.10.0";', text)
        self.assertIn('hash = "sha256-NEWSRC=";', text)
        self.assertIn(f'vendorHash = "{pins.PLACEHOLDER}";', text)
        self.assertNotIn("OLD", text)
        self.assertIn("tool: 1.2.0 -> 1.10.0 in pkgs/tool.nix", lines[0])
        self.assertTrue(any(line.startswith("next: nixpkgs-bump-nix build") and "packages.x86_64-linux.tool" in line for line in lines))

    def test_pypi_picks_the_right_package_in_a_shared_file(self):
        net = StubNet(http={"https://pypi.org/pypi/main/2.1.0/json": {"urls": [
            {"packagetype": "bdist_wheel", "url": "https://w"},
            {"packagetype": "sdist", "url": "https://s"}]}}, files={"https://s": "sha256-NEWMAIN="})
        pins.set_pin(self.root, net, self.reg(), "main", "2.1.0")
        text = self.read("pkgs/py.nix")
        self.assertIn('version = "2.1.0"', text)
        self.assertIn('hash = "sha256-NEWMAIN="', text)
        self.assertIn('version = "1.0.0"', text)  # dep untouched
        self.assertIn('hash = "sha256-DEP="', text)

    def test_branch_pin_takes_a_commit_and_says_next(self):
        lines = pins.set_pin(self.root, StubNet(), self.reg(), "afk", B)
        self.assertIn(f"github:DavHau/afk/{B}", self.read("flake.nix"))
        self.assertIn("next: nixpkgs-bump-nix flake update afk", lines)
        with self.assertRaises(pins.Fail):
            pins.set_pin(self.root, StubNet(), self.reg(), "afk", "main")

    def test_injected_version_refused(self):
        net = StubNet(flakes={})
        for bad in ['1.0"; evil = "x', "1.0${x}", "../1", "1 0", ""]:
            with self.assertRaisesRegex(pins.Fail, "refusing version"):
                pins.set_pin(self.root, net, self.reg(), "tool", bad)
        self.assertEqual(self.read("pkgs/tool.nix"), PKG)

    def test_frozen_and_unknown_refused(self):
        with self.assertRaisesRegex(pins.Fail, "frozen"):
            pins.set_pin(self.root, StubNet(), self.reg(), "frozen", "2")
        with self.assertRaises(pins.Fail):
            pins.set_pin(self.root, StubNet(), self.reg(), "nope", "2")

    def test_ambiguous_regex_refused_and_file_untouched(self):
        self.write("pkgs/tool.nix", PKG + PKG)
        with self.assertRaisesRegex(pins.Fail, "matches 2 times"):
            pins.set_pin(self.root, StubNet(flakes={"github:o/tool/v9.0.0": "x"}), self.reg(), "tool", "9.0.0")
        self.assertEqual(self.read("pkgs/tool.nix"), PKG + PKG)


class Registry(Repo):
    def test_frozen_needs_reason(self):
        reg = json.loads(json.dumps(REG))
        del reg["pins"][3]["reason"]
        self.write(pins.REGISTRY, json.dumps(reg))
        with self.assertRaisesRegex(pins.Fail, "no reason"):
            self.reg()

    def test_duplicate_ids(self):
        reg = json.loads(json.dumps(REG))
        reg["pins"].append(dict(reg["pins"][3]))
        self.write(pins.REGISTRY, json.dumps(reg))
        with self.assertRaisesRegex(pins.Fail, "duplicate"):
            self.reg()


class Audit(Repo):
    def test_clean(self):
        self.assertEqual(pins.audit(self.root, self.reg()), [])

    def test_url_fragment_is_no_comment(self):
        self.write("pkgs/frag.nix", '{ fetchurl }: { a = "https://x/#y"; b = fetchurl { }; }\n')
        self.assertTrue(any("unregistered: pkgs/frag.nix" in p for p in pins.audit(self.root, self.reg())))

    def test_new_fetcher_file_and_broken_regex(self):
        self.write("pkgs/new.nix", "{ fetchFromGitHub }: fetchFromGitHub { }\n")
        self.write("pkgs/tool.nix", PKG.replace('version = "1.2.0"', 'version="1.2.0"'))
        problems = pins.audit(self.root, self.reg())
        self.assertTrue(any("unregistered: pkgs/new.nix" in p for p in problems), problems)
        self.assertTrue(any(p.startswith("tool: version regex matches 0") for p in problems), problems)

    def test_skips_vcs_and_sbox(self):
        os.makedirs(os.path.join(self.root, ".sbox"))
        self.write(".sbox/x.nix", "fetchurl\n")
        self.assertEqual(pins.audit(self.root, self.reg()), [])


def lock(nodes, root_inputs):
    return {"version": 7, "root": "root", "nodes": dict(nodes, root={"inputs": root_inputs})}


def gh(owner, repo, rev, ref=None, pinned=None, inputs=None, mod=1000):
    orig = {"type": "github", "owner": owner, "repo": repo}
    if ref:
        orig["ref"] = ref
    if pinned:
        orig["rev"] = pinned
    n = {"locked": {"type": "github", "owner": owner, "repo": repo, "rev": rev, "narHash": "sha256-" + rev[:4], "lastModified": mod},
         "original": orig}
    if inputs:
        n["inputs"] = inputs
    return n


class FakeClones:
    """History per url: a list of commits, oldest first; tip = last."""

    def __init__(self, hist):
        self.hist = hist

    def fetch(self, original, revs=(), since=None):
        url = pins.git_url(original)
        return url, self.hist[url][-1]

    def is_ancestor(self, d, a, b):
        h = self.hist[d]
        return a in h and b in h and h.index(a) <= h.index(b)


class Lock(unittest.TestCase):
    def base(self):
        return lock({
            "nixpkgs_5": gh("NixOS", "nixpkgs", A, "nixpkgs-unstable"),
            "searxng": gh("searxng", "searxng", A),
            "disko": gh("nix-community", "disko", A, inputs={"nixpkgs": ["nixpkgs"]}),
            "afk": gh("DavHau", "afk", A, pinned=A, inputs={"llm-agents": "llm-agents"}),
            "llm-agents": gh("numtide", "llm-agents", A),
            "hyperhermes": {"locked": {"type": "path", "path": "./hyperhermes"}, "original": {"type": "path", "path": "./hyperhermes"},
                            "inputs": {"hermes-agent": "hermes-agent"}},
            "hermes-agent": gh("NousResearch", "hermes-agent", A, ref="v0.23.0"),
            "orphan": gh("x", "orphan", A),
        }, {"nixpkgs": "nixpkgs_5", "searxng": "searxng", "disko": "disko", "afk": "afk",
            "llm-agents": ["afk", "llm-agents"], "hyperhermes": "hyperhermes"})

    def clones(self):
        return FakeClones({
            "https://github.com/nix-community/disko.git": [A, B, C],
            "https://github.com/DavHau/afk.git": [A, B],
            "https://github.com/NixOS/nixpkgs.git": [A, B],
            "https://github.com/numtide/llm-agents.git": [A, B],
            "https://github.com/NousResearch/hermes-agent.git": [A, B],
            "https://github.com/x/orphan.git": [A, B],
        })

    def run_guard(self, new, messages=""):
        return pins.guard_locks(self.base(), new, messages, self.clones())

    def test_bumpable(self):
        self.assertEqual(pins.bumpable(self.base()), ["afk", "disko"])

    def test_unchanged_passes(self):
        self.assertEqual(self.run_guard(self.base())[0], [])

    def test_forward_moves_pass_with_nested_nodes(self):
        new = self.base()
        new["nodes"]["disko"] = gh("nix-community", "disko", C, inputs={"nixpkgs": ["nixpkgs"]})
        new["nodes"]["afk"] = gh("DavHau", "afk", B, pinned=B, inputs={"llm-agents": "llm-agents"})
        new["nodes"]["llm-agents"] = gh("numtide", "llm-agents", B)  # below afk
        new["nodes"]["hermes-agent"] = gh("NousResearch", "hermes-agent", B, ref="v1.0.2")  # below hyperhermes, new tag
        bad, ok = self.run_guard(new, "flake.lock: node hermes-agent: the hermes-agent pin moved to v1.0.2")
        self.assertEqual(bad, [])
        self.assertTrue(any(line.startswith("disko:") for line in ok), ok)

    def test_the_nightly_bumps_kernel_pin_is_not_ours(self):
        self.assertIn("nixpkgs-kernel", pins.NOT_OURS)

    def test_nixpkgs_or_searxng_moving_fails(self):
        for name, node in (("nixpkgs_5", gh("NixOS", "nixpkgs", B, "nixpkgs-unstable")), ("searxng", gh("searxng", "searxng", B))):
            new = self.base()
            new["nodes"][node and name] = node
            bad, _ = self.run_guard(new, "flake.lock: node %s: because" % name)
            self.assertTrue(any("nightly nixpkgs bump" in b for b in bad), bad)

    def test_backwards_or_off_branch_fails(self):
        new = self.base()
        new["nodes"]["disko"] = gh("nix-community", "disko", "d" * 40, inputs={"nixpkgs": ["nixpkgs"]})
        bad, _ = self.run_guard(new)
        self.assertTrue(any("is not on its default branch" in b for b in bad), bad)
        base = self.base()
        base["nodes"]["disko"] = gh("nix-community", "disko", C)
        new = self.base()
        new["nodes"]["disko"] = gh("nix-community", "disko", B)
        bad, _ = pins.guard_locks(base, new, "", self.clones())
        self.assertTrue(any("does not descend" in b for b in bad), bad)
        bad, _ = pins.guard_locks(base, new, "x\nflake.lock: node disko: upstream force-pushed\n", self.clones())
        self.assertEqual(bad, [])

    def test_original_change_needs_a_line(self):
        new = self.base()
        new["nodes"]["disko"] = gh("evil", "disko", A, inputs={"nixpkgs": ["nixpkgs"]})
        bad, _ = self.run_guard(new)
        self.assertTrue(any("original changed" in b for b in bad), bad)

    def test_pinned_input_fork_commit_fails(self):
        # D descends from A (the fake history says nothing about D) but is
        # on no branch of afk: GitHub serves forks' commits under the repo
        new = self.base()
        D = "d" * 40
        new["nodes"]["afk"] = gh("DavHau", "afk", D, pinned=D, inputs={"llm-agents": "llm-agents"})
        bad, _ = self.run_guard(new)
        self.assertTrue(any("afk:" in b and "fork" in b for b in bad), bad)

    def test_new_nested_node_is_shown(self):
        new = self.base()
        new["nodes"]["disko"]["inputs"] = {"nixpkgs": "orphan"}
        new["nodes"]["orphan2"] = gh("x", "orphan", B)
        new["nodes"]["disko"]["inputs"] = {"nixpkgs": "orphan2"}
        bad, ok = self.run_guard(new)
        self.assertTrue(any("NEW node" in line for line in ok), (bad, ok))

    def test_nested_node_checked_too(self):
        # an input's own lock node (hyperhermes' hermes-agent) on a fork
        new = self.base()
        new["nodes"]["hermes-agent"] = gh("NousResearch", "hermes-agent", "e" * 40, ref="v0.23.0")
        bad, _ = self.run_guard(new)
        self.assertTrue(any("node hermes-agent" in b for b in bad), bad)
        new = self.base()
        new["nodes"]["hermes-agent"] = gh("evil", "hermes-agent", B, ref="v1.0.2")
        bad, _ = self.run_guard(new)
        self.assertTrue(any("node hermes-agent: its original changed" in b for b in bad), bad)

    def test_odd_lock_values_never_reach_git(self):
        new = self.base()
        new["nodes"]["disko"] = gh("nix-community", "disko", "--upload-pack=x", inputs={"nixpkgs": ["nixpkgs"]})
        bad, _ = self.run_guard(new)
        self.assertTrue(any("odd rev" in b for b in bad), bad)
        with self.assertRaises(pins.Fail):
            pins.git_url({"type": "git", "url": "--upload-pack=touch /tmp/x"})
        with self.assertRaises(pins.Fail):
            pins.git_url({"type": "github", "owner": "-x", "repo": "y"})

    def test_pinned_input_rev_matches_flake_nix(self):
        new = self.base()
        new["nodes"]["afk"] = gh("DavHau", "afk", B, pinned=A, inputs={"llm-agents": "llm-agents"})
        bad, _ = self.run_guard(new)  # locked rev differs from the rev flake.nix pins
        self.assertTrue(any("not its pinned" in b for b in bad), bad)

    def test_root_inputs_and_orphan_nodes(self):
        new = self.base()
        new["nodes"]["root"]["inputs"]["disko"] = "orphan"
        bad, _ = self.run_guard(new)
        self.assertTrue(any("root's inputs changed" in b for b in bad), bad)
        new = self.base()
        new["nodes"]["orphan"] = gh("x", "orphan", B)
        bad, _ = self.run_guard(new)
        self.assertTrue(any("node orphan changed outside" in b for b in bad), bad)
        bad, _ = self.run_guard(new, "flake.lock: node orphan: why")
        self.assertEqual(bad, [])

    def test_tarball_is_its_originals_archive(self):
        def tb(o, lk):
            return {"locked": {"type": "tarball", "url": lk}, "original": {"type": "tarball", "url": o}}

        def bad_of(o, old, new, msg=""):
            return pins.check_node("n", tb(o, old), tb(o, new), msg, None, "n", False)[0]
        ch = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.xz"
        rel = "https://releases.nixos.org/nixos/unstable/nixos-26.11pre1.%s/nixexprs.tar.xz"
        self.assertEqual(bad_of(ch, rel % "aaa", rel % "bbb"), [])
        self.assertTrue(bad_of(ch, rel % "aaa", "https://releases.nixos.org/nixos/26.05/nixos-26.05.1.b/nixexprs.tar.xz"))
        self.assertTrue(bad_of(ch, rel % "aaa", "https://evil.org/b"))
        cl = "https://git.clan.lol/clan/clan-core/archive/main.tar.gz"
        api = "https://git.clan.lol/api/v1/repos/%s/clan-core/archive/%s.tar.gz"
        self.assertEqual(bad_of(cl, api % ("clan", A), api % ("clan", B)), [])
        self.assertTrue(bad_of(cl, api % ("clan", A), api % ("evil", B)))  # someone else's repo, same host
        self.assertTrue(bad_of(cl, api % ("clan", A), "https://git.clan.lol/api/v1/repos/clan/clan-core/archive/main.tar.gz"))
        self.assertEqual(bad_of(cl, api % ("clan", A), "https://x/y", "flake.lock: node n: moved by hand"), [])

    def test_rev_stays_but_node_changes(self):
        new = self.base()
        new["nodes"]["disko"]["locked"]["narHash"] = "sha256-other"
        bad, _ = self.run_guard(new)
        self.assertTrue(any("rev stayed" in b for b in bad), bad)


class GuardPins(Repo):
    def texts(self, files):
        return lambda path: files.get(path)

    def run_pins(self, head_files, net=None, hist=None):
        base = {"pkgs/tool.nix": PKG, "flake.nix": FLAKE, "pkgs/py.nix": PY}
        head = dict(base, **head_files)
        net = net or StubNet(
            refs={"https://github.com/o/tool": {"refs/tags/v1.2.0": A, "refs/tags/v1.10.0": B}},
            flakes={"github:o/tool/v1.10.0": "sha256-NEWSRC="},
            http={"https://pypi.org/pypi/main/2.1.0/json": {"urls": [{"packagetype": "sdist", "url": "https://s"}]}},
            files={"https://s": "sha256-NEWMAIN="})
        clones = FakeClones(hist or {"https://github.com/DavHau/afk.git": [A, B]})
        return pins.guard_pins(self.reg(), self.texts(base), self.texts(head), net, clones)

    def test_unchanged(self):
        self.assertEqual(self.run_pins({}), ([], []))

    def test_release_with_its_hash_passes(self):
        tool = PKG.replace('"1.2.0"', '"1.10.0"').replace("sha256-OLDSRC=", "sha256-NEWSRC=")
        bad, ok = self.run_pins({"pkgs/tool.nix": tool})
        self.assertEqual(bad, [])
        self.assertEqual(ok, ["pin tool: 1.2.0 -> 1.10.0"])

    def test_wrong_hash_or_no_release_fails(self):
        bad, _ = self.run_pins({"pkgs/tool.nix": PKG.replace('"1.2.0"', '"1.10.0"')})
        self.assertTrue(any("not the prefetched" in b for b in bad), bad)
        bad, _ = self.run_pins({"pkgs/tool.nix": PKG.replace('"1.2.0"', '"1.11.0"')})
        self.assertTrue(any("no release tag for 1.11.0" in b for b in bad), bad)

    def test_branch_pin_on_branch_or_fork(self):
        bad, ok = self.run_pins({"flake.nix": FLAKE.replace(A, B)})
        self.assertEqual(bad, [])
        bad, _ = self.run_pins({"flake.nix": FLAKE.replace(A, C)})
        self.assertTrue(any("fork" in b for b in bad), bad)

    def test_same_version_other_source_fails(self):
        swapped = PKG.replace('owner = "o"', 'owner = "evil"').replace("sha256-OLDSRC=", "sha256-EVIL=")
        net = StubNet(flakes={"github:o/tool/v1.2.0": "sha256-OLDSRC="})
        bad, _ = self.run_pins({"pkgs/tool.nix": swapped}, net=net)
        self.assertTrue(any("stayed but its source hash changed" in b for b in bad), bad)

    def test_pypi_and_frozen(self):
        py = PY.replace('version = "2.0.0"', 'version = "2.1.0"').replace("sha256-MAIN=", "sha256-NEWMAIN=")
        self.assertEqual(self.run_pins({"pkgs/py.nix": py})[0], [])
        # frozen pins are not checked mechanically
        self.assertEqual(self.run_pins({"pkgs/frozen.nix": "changed"})[0], [])


class Changed(unittest.TestCase):
    def test_changed(self):
        old, new = tempfile.mkdtemp(), tempfile.mkdtemp()
        for d, files in ((old, {"a": "1", "b": "2", "x.names": "n"}), (new, {"a": "1", "b": "3", "c": "4", "x.names": "m"})):
            for k, v in files.items():
                with open(os.path.join(d, k + ".log"), "w") as f:
                    f.write(v + "\n")
        self.assertEqual(pins.changed(old, new), ["b", "c"])


class Clones(unittest.TestCase):
    """The real Clones against a local git repo (no network)."""

    def test_fetch_and_ancestry(self):
        up = tempfile.mkdtemp()
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", up]
        subprocess.run(["git", "init", "-q", "-b", "main", up], check=True)
        revs = []
        for i in range(3):
            subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", f"c{i}"], check=True)
            revs.append(subprocess.run(git + ["rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip())
        cache = tempfile.mkdtemp()
        c = pins.Clones(pins.Net(), cache)
        d, tip = c.fetch({"type": "git", "url": "file://" + up, "ref": "main"}, revs=(revs[0],))
        self.assertEqual(tip, revs[2])
        self.assertTrue(c.is_ancestor(d, revs[0], revs[2]))
        self.assertFalse(c.is_ancestor(d, revs[2], revs[0]))
        out = pins.Net().git("log", "--format=%s", f"{revs[0]}..{revs[2]}", cwd=d)
        self.assertEqual(out.split(), ["c2", "c1"])


class Compared(unittest.TestCase):
    """nixpkgs' ancestry: GitHub's compare API, the clone as fallback."""

    URL = "https://github.com/NixOS/nixpkgs.git"
    ORIG = {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "ref": "nixpkgs-unstable"}

    def clones(self, status):
        api = "https://api.github.com/repos/NixOS/nixpkgs/compare/%s...%s?per_page=1"
        http = {api % (A, B): {"status": status}} if status else {}
        c = pins.Clones(StubNet(refs={self.URL: {"refs/heads/nixpkgs-unstable": B}}, http=http), "/nonexistent")
        c.cloned = []

        def clone(original, revs=(), since=None):
            c.cloned.append((original, revs, since))
            raise pins.Fail("cloned")
        c.clone = clone
        return c

    def test_status(self):
        for status, want in (("ahead", True), ("identical", True), ("behind", False), ("diverged", False)):
            c = self.clones(status)
            d, tip = c.fetch(self.ORIG, revs=(A,), since=1000)
            self.assertEqual(tip, B)
            self.assertIs(c.is_ancestor(d, A, tip), want, status)
            self.assertEqual(c.cloned, [])

    def test_no_or_odd_answer_falls_back_to_the_clone(self):
        for status in (None, "surprise", ["ahead"]):
            c = self.clones(status)
            d, tip = c.fetch(self.ORIG, revs=(A,), since=1000)
            with self.assertRaises(pins.Fail):
                c.is_ancestor(d, A, tip)
            self.assertEqual(c.cloned, [(self.ORIG, (A,), 1000)])

    def test_missing_ref_and_odd_values(self):
        c = self.clones("ahead")
        with self.assertRaises(pins.Fail):
            c.fetch(dict(self.ORIG, ref="gone"))
        with self.assertRaises(pins.Fail):
            c.fetch(dict(self.ORIG, ref="../x"))
        d, tip = c.fetch(self.ORIG)
        self.assertFalse(c.is_ancestor(d, "main", tip))

    def test_git_lock_of_the_same_repository(self):
        c = self.clones("ahead")
        url = "https://github.com/NixOS/nixpkgs"
        c.net.refs[url] = {"refs/heads/nixos-26.11": B}
        d, tip = c.fetch({"type": "git", "url": url, "ref": "nixos-26.11", "shallow": True}, revs=(A,))
        self.assertTrue(c.is_ancestor(d, A, tip))
        self.assertEqual(c.cloned, [])

    def test_failed_fallback_is_a_guard_failure_not_a_crash(self):
        c = self.clones(None)
        bad, ok = pins.check_node("n", gh("NixOS", "nixpkgs", A, "nixpkgs-unstable"),
                                  gh("NixOS", "nixpkgs", B, "nixpkgs-unstable"), "", c, "n", False)
        self.assertTrue(any("cannot check its history" in b for b in bad), bad)
        self.assertEqual(ok, [])

    def test_other_repositories_are_cloned(self):
        c = self.clones("ahead")
        with self.assertRaises(pins.Fail):
            c.fetch({"type": "github", "owner": "x", "repo": "nixpkgs"})
        self.assertEqual(len(c.cloned), 1)


if __name__ == "__main__":
    unittest.main()

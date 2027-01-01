"""Leaves only chosen subtests in a NixOS test script (./default.nix).

  select.py SCRIPT SECTION... > PARTIAL_SCRIPT

Everything outside of subtests stays, wherever it is, and so does a subtest in
a function: whoever calls that gets all of it. Of the other subtests, those
named stay, and every earlier one that a part that stays depends on: it reads
a variable, function or import which that one sets or changes, or has a comment
`# needs: <start of that one's name>` in it. In doubt one more stays. Not seen,
so for the comment: what a subtest leaves behind in the machine, and a change of
an object by a function it is given to (f(a), next(a)), by a method of its own
(a.up()) or through another name (b = a; b.append(1)); what a later section set in
a loop's round before; which of several functions a name has after an `if`. The
run fails when a chosen one was never reached. Lines keep their numbers.
"""
import ast
import io
import re
import sys
import tokenize

# as in ./module.nix, which makes the attribute names from the same text
NAME = re.compile(r'subtest\(\s*f?"([^"]*)"')
FUNCTIONS = (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)
COMPREHENSIONS = (ast.ListComp, ast.SetComp, ast.DictComp, ast.GeneratorExp)
MAYBE = (ast.If, ast.While, ast.For, ast.AsyncFor, ast.Try, ast.TryStar, ast.Match)
# methods that change a list, dict, set or deque in place
CHANGES = set(
    "add append appendleft clear difference_update discard extend extendleft insert intersection_update pop popitem"
    " popleft remove reverse rotate setdefault sort symmetric_difference_update update".split()
)


def slug(name):
    return "-".join(re.findall("[a-zA-Z0-9]+", name)).lower()


class Subtest:
    def __init__(self, node, source, inside, in_function):
        self.node = node
        found = NAME.search(source)
        self.name = found[1] if found else "(a name made at run time)"
        self.slug = slug(found[1]) if found else ""
        self.inside = inside  # the subtests around it
        self.in_function = in_function
        self.needs = []
        names = Names({}).walk([*node.items, *node.body])
        self.sets, self.imports = names.bound | names.changed, names.imports
        self.reads = names.free


def is_subtest(node):
    return isinstance(node, ast.With) and any(
        isinstance(i.context_expr, ast.Call) and getattr(i.context_expr.func, "id", "") == "subtest" for i in node.items
    )


class Names:
    """Walks code in the order it runs, without the subtests in LEFT_OUT ({node:
    Subtest}). `missing`: (name, subtest) for each read of a variable whose last
    value before, or last change, would have been that one's."""

    def __init__(self, left_out):
        self.left_out = left_out
        self.bound, self.imports, self.globals = set(), set(), set()
        self.changed = set()  # not bound here, but changed in place
        self.stale, self.missing = {}, []  # name -> the left-out subtest that sets it
        self.free = set()  # names read that nothing here has bound
        self.functions = {}  # name -> (what it reads from outside, what it changes there)

    def walk(self, nodes):
        for n in nodes:
            self.visit(n)
        return self

    def bind(self, name, imported=False):
        (self.imports.add if imported and name not in self.bound else self.imports.discard)(name)
        self.bound.add(name)
        self.stale.pop(name, None)
        self.functions.pop(name, None)

    def read(self, name, seen=()):
        if name in self.stale:
            self.missing.append((name, self.stale[name]))
        if name not in self.bound:
            self.free.add(name)
        # what a function does counts where it is used
        reads, changes = self.functions.get(name, ((), ()))
        for n in reads:
            if n not in seen:
                self.read(n, (*seen, name, n))
        for n in changes:
            self.change(n)

    def change(self, name):
        if name not in self.bound or name in self.globals:
            self.changed.add(name)

    def changed_by(self, names, seen):
        out = set()
        for n in set(names) - seen:
            seen.add(n)
            reads, changes = self.functions.get(n, ((), ()))
            out |= {*changes, *self.changed_by(reads, seen)}
        return out

    def function(self, node):
        """What it reads from outside, and what it changes there."""
        a = node.args
        inner = Names({})
        inner.bound = {x.arg for x in [*a.posonlyargs, *a.args, *a.kwonlyargs, a.vararg, a.kwarg] if x}
        inner.walk(node.body if isinstance(node.body, list) else [node.body])
        own = inner.bound - inner.globals
        return sorted(inner.free - own), sorted((inner.changed | inner.globals) - own)

    def branch(self, start, nodes):
        self.stale = dict(start)
        return self.walk(nodes).stale

    def visit(self, node):
        if node in self.left_out:
            s = self.left_out[node]
            # with what the functions change that it uses
            for name in s.sets | self.changed_by(s.reads, set()):
                # (importing it once more changes nothing)
                if not (name in s.imports and name in self.bound):
                    self.stale[name] = s
        elif isinstance(node, MAYBE):
            # what is only perhaps set there may still have the value from before
            first = dict(self.stale)
            if isinstance(node, (ast.For, ast.AsyncFor)):
                self.walk([node.iter, node.target])
            else:
                self.walk(v for f, v in ast.iter_fields(node) if f in ("test", "subject"))
            before = dict(self.stale)
            body = self.branch(before, getattr(node, "body", []))
            # handlers, a loop's else and finally come after (a part of) the body
            later = before if isinstance(node, (ast.If, ast.Match)) else before | body
            after = first | before | body
            for n in [*getattr(node, "handlers", []), *getattr(node, "cases", [])]:
                after |= self.branch(later, [n])
            self.stale = after | self.branch(later, getattr(node, "orelse", []))
            self.walk(getattr(node, "finalbody", []))
        elif isinstance(node, ast.Name):
            (self.read if isinstance(node.ctx, ast.Load) else self.bind)(node.id)
        elif isinstance(node, (ast.Subscript, ast.Attribute)) and not isinstance(node.ctx, ast.Load):
            self.walk(ast.iter_child_nodes(node))
            self.change_in(node)
        elif isinstance(node, ast.Call):
            self.walk(ast.iter_child_nodes(node))
            if isinstance(node.func, ast.Attribute) and node.func.attr in CHANGES:
                self.change_in(node.func)
        elif isinstance(node, ast.Global):
            self.globals |= set(node.names)
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            for a in node.names:
                self.bind((a.asname or a.name).split(".")[0], imported=True)
        elif isinstance(node, FUNCTIONS):
            self.walk([*node.args.defaults, *(d for d in node.args.kw_defaults if d)])
            does = self.function(node)
            if isinstance(node, ast.Lambda):
                self.use(*does)
            else:
                self.walk(node.decorator_list)
                self.bind(node.name)
                self.functions[node.name] = does
        elif isinstance(node, ast.ClassDef):
            self.walk([*node.decorator_list, *node.bases, *(k.value for k in node.keywords)])
            inner = Names({}).walk(node.body)
            self.use(sorted(inner.free), sorted(inner.changed))
            self.bind(node.name)
            # its methods count where the class is used
            does = list(inner.functions.values())
            self.functions[node.name] = tuple(sorted({n for d in does for n in d[i]}) for i in (0, 1))
        elif isinstance(node, COMPREHENSIONS):
            # its variables are its own
            kept = set(self.bound), dict(self.stale), dict(self.functions)
            for g in node.generators:
                self.walk([g.iter, g.target, *g.ifs])
            self.walk([node.key, node.value] if isinstance(node, ast.DictComp) else [node.elt])
            self.bound, self.stale, self.functions = kept
            for n in ast.walk(node):
                if isinstance(n, ast.NamedExpr):
                    self.bind(n.target.id)
        elif isinstance(node, (ast.Assign, ast.AnnAssign, ast.NamedExpr)):
            self.walk([node.value] if node.value else [])
            targets = node.targets if isinstance(node, ast.Assign) else [node.target]
            self.walk(targets)
            # f = lambda: x and g = f do what they do where they are used
            does = None
            if isinstance(node.value, ast.Lambda):
                does = self.function(node.value)
            elif isinstance(node.value, ast.Name):
                does = self.functions.get(node.value.id)
            for n in targets if does else ():
                if isinstance(n, ast.Name):
                    self.functions[n.id] = does
        elif isinstance(node, ast.AugAssign):
            self.walk([node.value])
            if isinstance(node.target, ast.Name):
                self.read(node.target.id)
            self.walk([node.target])
        else:
            # except .. as x, case x, case [*x], case {**x}
            for f in "name", "rest":
                if isinstance(getattr(node, f, None), str):
                    self.bind(getattr(node, f))
            self.walk(ast.iter_child_nodes(node))

    def use(self, reads, changes):
        for n in reads:
            self.read(n)
        for n in changes:
            self.change(n)

    def change_in(self, node):
        """x in x[..].y"""
        while isinstance(node, (ast.Subscript, ast.Attribute)):
            node = node.value
        if isinstance(node, ast.Name):
            self.change(node.id)


def subtests(tree, text):
    found = []

    def look(node, inside, in_function):
        for child in ast.iter_child_nodes(node):
            if is_subtest(child):
                s = Subtest(child, ast.get_source_segment(text, child) or "", inside, in_function)
                found.append(s)
                look(child, [*inside, s], in_function)
            else:
                look(child, inside, in_function or isinstance(child, FUNCTIONS))

    look(tree, [], False)
    for token in tokenize.generate_tokens(io.StringIO(text).readline):
        need = re.match(r"#\s*needs:\s*(.*)", token.string) if token.type == tokenize.COMMENT else None
        if need:
            line = token.start[0]
            around = [s for s in found if s.node.lineno <= line <= (s.node.end_lineno or 0)]
            if not around:
                sys.exit(f"line {line}: '{token.string}' is in no subtest; put it at the beginning of one")
            hits = [s for s in found if s.slug.startswith(slug(need[1]))]
            if not slug(need[1]) or not hits:
                sys.exit(f"line {line}: no subtest begins with '{need[1]}'")
            around[-1].needs += hits
    return found


def choose(text, wanted):
    """The partial script."""
    tree = ast.parse(text)
    every = subtests(tree, text)
    why = {}
    for w in wanted:
        hits = [s for s in every if s.slug == w]
        if not hits:
            sys.exit(f"no subtest {w}; there are:\n  " + "\n  ".join(s.slug for s in every))
        why.update({s: "chosen" for s in hits})
    chosen = list(why)

    def left_out():
        around = {a for s in why for a in s.inside}
        out = []
        for s in every:  # the outer ones first
            if any(a in out for a in s.inside):
                out.append(s)
            # (one around a chosen one stays without its other subtests)
            elif not (s in why or s in around or s.in_function or any(a in why for a in s.inside)):
                out.append(s)
        return out

    def missing():
        """A left-out subtest that something which stays depends on, and why."""
        out = left_out()
        for s in every:
            for e in s.needs if s not in out else ():
                if e in out:
                    return e, f"'{s.name}' needs it"
        for name, e in Names({s.node: s for s in out}).walk(tree.body).missing:
            return e, f"it sets {name}"
        return None

    while found := missing():
        why[found[0]] = found[1]

    lines = text.split("\n")
    for s in chosen:
        # it notes that it was reached: with subtest("x"), nullcontext(reached.add("x")):
        at = s.node.items[-1].optional_vars or s.node.items[-1].context_expr
        line = lines[at.end_lineno - 1].encode()
        mark = f", contextlib_.nullcontext(reached_.add({(s.slug, every.index(s))!r}))"
        lines[at.end_lineno - 1] = (line[: at.end_col_offset] + mark.encode() + line[at.end_col_offset :]).decode()
    out = left_out()
    for s in out:
        if any(a in out for a in s.inside):
            continue  # gone with that one
        first, last = s.node.lineno - 1, s.node.end_lineno
        lines[first:last] = [" " * s.node.col_offset + "pass", *[""] * (last - first - 1)]
    stay = [f"  {s.name} ({why.get(s, 'around a chosen one or in a function')})" for s in every if s not in out]
    head = "\n".join([f"PARTIAL RUN, not the check: {len(stay)} of {len(every)} sections", *stay, "left out:", *(f"  {s.name}" for s in out)])
    head = f"import contextlib as contextlib_; reached_ = set(); print({head!r})"
    end = f"""
for section_ in {[(s.slug, every.index(s)) for s in chosen]!r}:
    assert section_ in reached_, f"PARTIAL RUN: nothing that ran came to {{section_[0]}}; choose the section that calls its function"
print("PARTIAL RUN, not the check: passed")
"""
    # on the first line where that can be, so that the others keep their numbers
    for between in "; ", "\n":
        script = head + between + "\n".join(lines) + end
        try:
            ast.parse(script)
            break
        except SyntaxError:
            continue
    return script


if __name__ == "__main__":
    with open(sys.argv[1]) as script:
        sys.stdout.write(choose(script.read(), sys.argv[2:]))

"""../../lib/vm-test/select.py (here select_sections.py): what stays of a script."""
import ast
import contextlib
import io
import unittest

from select_sections import choose


def ran(script, *wanted):
    """The marks of the sections that run; each script calls mark(...)."""
    marks = []

    @contextlib.contextmanager
    def subtest(_):
        yield

    text = choose(script, wanted)
    with contextlib.redirect_stdout(io.StringIO()) as said:
        exec(text, {"subtest": subtest, "mark": marks.append})
    assert "PARTIAL RUN" in said.getvalue()
    return marks


class Select(unittest.TestCase):
    def test_setup_stays_others_go(self):
        s = 'mark("setup")\nwith subtest("a"):\n    mark("a")\nmark("between")\nwith subtest("b b"):\n    mark("b")\nmark("end")\n'
        self.assertEqual(ran(s, "b-b"), ["setup", "between", "b", "end"])
        self.assertEqual(ran(s, "a", "b-b"), ["setup", "a", "between", "b", "end"])

    def test_variable_function_import(self):
        s = (
            'with subtest("v"):\n    x = 1\nwith subtest("f"):\n    def f():\n        return x\n'
            'with subtest("i"):\n    import json\nwith subtest("none"):\n    mark("none")\n'
            'with subtest("t"):\n    mark(f())\nwith subtest("u"):\n    mark(json.dumps(2))\n'
        )
        self.assertEqual(ran(s, "t"), [1])
        self.assertEqual(ran(s, "u"), ["2"])

    def test_value_set_again_by_a_section(self):
        s = 'x = 1\nwith subtest("a"):\n    mark("a")\n    x = 2\nwith subtest("b"):\n    mark(x)\n'
        self.assertEqual(ran(s, "b"), ["a", 2])

    def test_own_variables_need_nobody(self):
        s = (
            'import time\nwith subtest("a"):\n    import time\n    out = mark("a")\n    n = 3\n    def g():\n        return 1\n'
            'with subtest("b"):\n    out = 1\n    mark(out)\n    mark([n for n in range(2)])\n    time.time()\n'
            '    def g():\n        n = 5\n        return n\n    mark(g())\n    for n in (7,):\n        mark(n)\n'
        )
        self.assertEqual(ran(s, "b"), [1, [0, 1], 5, 7])

    def test_function_reads_what_a_section_set(self):
        s = 'def f():\n    return y\nwith subtest("a"):\n    y = 1\nwith subtest("b"):\n    mark((lambda: f())())\nwith subtest("c"):\n    mark("c")\n'
        self.assertEqual(ran(s, "b"), [1])
        self.assertEqual(ran(s, "c"), ["c"])

    def test_the_setter_before_not_after(self):
        s = 'with subtest("a"):\n    x = 1\nwith subtest("b"):\n    mark(x)\nwith subtest("c"):\n    mark("c")\n    x = 3\n'
        self.assertEqual(ran(s, "b"), [1])

    def test_needs_comment(self):
        s = 'with subtest("First: thing"):\n    mark("first")\nwith subtest("b"):\n    # needs: first: th\n    mark("b")\n'
        self.assertEqual(ran(s, "b"), ["first", "b"])
        with self.assertRaises(SystemExit):
            choose(s.replace("first: th", "nothing"), ["b"])

    def test_nested(self):
        s = (
            'with subtest("o"):\n    mark("o")\n    with subtest("i1"):\n        mark("i1")\n    with subtest("i2"):\n        mark("i2")\n'
            'def f():\n    with subtest("in f"):\n        mark("f")\nf()\n'
        )
        self.assertEqual(ran(s, "i2"), ["o", "i2", "f"])
        self.assertEqual(ran(s, "o"), ["o", "i1", "i2", "f"])
        self.assertEqual(ran(s, "in-f"), ["f"])

    def test_subtest_in_a_helper_stays(self):
        s = 'def f(n):\n    with subtest(n):\n        mark(n)\nwith subtest("a"):\n    f("x")\nwith subtest("b"):\n    mark("b")\n'
        self.assertEqual(ran(s, "a"), ["x"])
        self.assertEqual(ran(s, "b"), ["b"])

    def test_chosen_but_never_reached(self):
        s = 'def f():\n    with subtest("in f"):\n        mark("f")\nwith subtest("a"):\n    f()\n'
        with self.assertRaisesRegex(AssertionError, "nothing that ran came to in-f"):
            ran(s, "in-f")
        self.assertEqual(ran(s, "a", "in-f"), ["f"])

    def test_changes_in_place(self):
        for start, change, read in (
            ("x = []", "x.append(1)", "x"),
            ("x = {}", 'x["k"] = 1', "x"),
            ("x = {1: []}", "x[1].append(2)", "x"),
            ("x = {1: 2}", "del x[1]", "x"),
            ("x = 0\ndef f():\n    global x\n    x = 1", "f()", "x"),
            ("x = []\ndef f():\n    x.append(1)", "f()", "x"),
            ("x = []\nclass K:\n    def m(self):\n        return list(x)", "x.append(1)", "K().m()"),
            ("x = 0", "x += 1", "x"),
            ("x = 0\nf = lambda: x", "x = 1", "f()"),
            ("x = []\nf = lambda v: x.append(v)", "f(1)", "x"),
            ("x = 0\ndef f():\n    return x\ng = f", "x = 1", "g()"),
            ("x = 0", "match 5:\n        case x:\n            pass", "x"),
        ):
            s = f'{start}\nwith subtest("a"):\n    {change}\n    mark("a")\nwith subtest("b"):\n    mark({read})\nwith subtest("c"):\n    mark("c")\n'
            with self.subTest(change):
                every = ran(s, "a", "b", "c")
                self.assertEqual(ran(s, "b"), every[:2])
                self.assertEqual(ran(s, "c"), ["c"])

    def test_set_only_perhaps(self):
        s = 'x = 0\nwith subtest("a"):\n    x = 1\nif x > 5:\n    x = 7\nwith subtest("b"):\n    mark(x)\n'
        self.assertEqual(ran(s, "b"), [1])
        s = 'x = 0\nwith subtest("a"):\n    x = 1\nif not x:\n    x = 7\nelse:\n    mark(x)\nwith subtest("b"):\n    mark("b")\n'
        self.assertEqual(ran(s, "b"), [1, "b"])

    def test_set_in_the_body_of_a_statement(self):
        a = '    with subtest("a"):\n        x = 1\n'
        for name, s in {
            "except": f"x = 0\ntry:\n{a}    raise ValueError\nexcept ValueError:\n    y = x\n",
            "else": f"x = 0\ntry:\n{a}except ValueError:\n    pass\nelse:\n    y = x\n",
            "finally": f"x = 0\ntry:\n{a}finally:\n    y = x\n",
            "for else": f"x = 0\nfor i in [1]:\n{a}else:\n    y = x\n",
            "handler, finally": f"x = 0\ntry:\n    raise ValueError\nexcept ValueError:\n{a}finally:\n    y = x\n",
            "no round": 'x = 0\nwith subtest("a"):\n    x = 1\nfor x in []:\n    pass\ny = x\n',
            "next case": 'x = 0\nwith subtest("a"):\n    x = 1\nmatch 2:\n    case 1:\n        x = 7\n    case _:\n        y = x\n',
        }.items():
            with self.subTest(name):
                self.assertEqual(ran(s + 'with subtest("b"):\n    mark(y)\n', "b"), [1])

    def test_bound_by_the_with(self):
        s = 'from contextlib import nullcontext\nx = 0\nwith subtest("a"), nullcontext(1) as x:\n    pass\nwith subtest("b"):\n    mark(x)\n'
        self.assertEqual(ran(s, "b"), [1])

    def test_two_of_one_name(self):
        s = 'def f():\n    with subtest("a"):\n        mark("never")\nwith subtest("a"):\n    mark("a")\n'
        with self.assertRaisesRegex(AssertionError, "came to a;"):
            ran(s, "a")

    def test_needs_outside_is_an_error(self):
        for s in (
            'with subtest("a"):\n    pass\n# needs: a\nwith subtest("b"):\n    pass\n',
            'with subtest("a"):\n    pass\nwith subtest("b"):\n    pass\n    # needs: a\n',
        ):
            with self.assertRaises(SystemExit) as e:
                choose(s, ["b"])
            self.assertIn("is in no subtest", str(e.exception))

    def test_names_what_is_left_out(self):
        said = choose('with subtest("a b"):\n    pass\nwith subtest("c"):\n    pass\n', ["c"]).split("\n")[0]
        self.assertIn("left out:\\n  a b", said)

    def test_recursion(self):
        s = 'def f(n):\n    return n and g(n)\ndef g(n):\n    return f(n - 1)\nwith subtest("a"):\n    mark(f(2))\n'
        self.assertEqual(ran(s, "a"), [0])

    def test_lines_keep_their_numbers(self):
        s = 'a = 1\nwith subtest("a"):\n    mark("""x\n  y""")\n    mark("a")\nwith subtest("b"):\n    mark("here")\n'
        line = next(n.lineno for n in ast.walk(ast.parse(choose(s, ["b"]))) if isinstance(n, ast.Constant) and n.value == "here")
        self.assertEqual(line, 7)

    def test_unknown(self):
        with self.assertRaises(SystemExit) as e:
            choose('with subtest("a b"):\n    pass\n', ["a"])
        self.assertIn("a-b", str(e.exception))


if __name__ == "__main__":
    unittest.main()

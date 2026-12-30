"""Compares the scopes of zpython with CPython's.

Usage: scopes.py --zpython PATH [--random N] [--seed N] [filter ...]

Every Python file of this interpreter's standard library, of test/parser and
test/scopes, and N random programs go through `zpython scopes`. What it prints
has to equal what the module symtable says, or CPython's error with its
position. The variables that zpython marks as "maybe unbound" have to include
those that CPython's compiler checks. The arguments after the options select
files by a part of their path.
"""

import argparse
import ast
import concurrent.futures
import dis
import os
import pathlib
import random
import re
import subprocess
import symtable
import sys
import sysconfig
import tempfile
import time
import types
import warnings

import _symtable

HERE = pathlib.Path(__file__).resolve().parent

ACCESS = {
    _symtable.LOCAL: "local",
    _symtable.CELL: "cell",
    _symtable.FREE: "free",
    _symtable.GLOBAL_EXPLICIT: "explicit global",
    _symtable.GLOBAL_IMPLICIT: "global",
}
FLAGS = (
    (_symtable.USE, "referenced"),
    (_symtable.DEF_LOCAL, "assigned"),
    (_symtable.DEF_PARAM, "parameter"),
    (_symtable.DEF_TYPE_PARAM, "type parameter"),
    (_symtable.DEF_IMPORT, "imported"),
    (_symtable.DEF_ANNOT, "annotated"),
    (_symtable.DEF_GLOBAL, "declared global"),
    (_symtable.DEF_NONLOCAL, "declared nonlocal"),
    (_symtable.DEF_FREE_CLASS, "free in class"),
    (_symtable.DEF_COMP_ITER, "iteration variable"),
    (_symtable.DEF_COMP_CELL, "comprehension cell"),
)
UNBOUND = ", maybe unbound"


def lines_of(table, depth=0):
    raw = table._table
    indent = "  " * depth
    yield "%s%s %s line %d%s" % (indent, table.get_type(), table.get_name(), table.get_lineno(),
                                 " nested" if table.is_nested() else "")
    for name, flags in sorted(raw.symbols.items(), key=lambda item: item[0].encode()):
        words = [ACCESS[flags >> _symtable.SCOPE_OFF & _symtable.SCOPE_MASK]]
        words += [word for flag, word in FLAGS if flags & flag]
        yield "%s  .%s: %s" % (indent, name, ", ".join(words))
    for child in table.get_children():
        yield from lines_of(child, depth + 1)


def checks_of(path, source):
    """Returns the functions, their lines and the names of the variables that CPython checks.

    Its compiler has crashed on a random program, so those get a process of their own.
    """
    if "random" in path:
        done = subprocess.run([sys.executable, __file__, "--checks", path], capture_output=True, encoding="utf-8")
        return ast.literal_eval(done.stdout) if done.returncode == 0 else set()
    try:
        return set(checked(compile(source, path, "exec", dont_inherit=True)))
    except SyntaxError:
        # An error that is found after the scopes.
        return set()


def checked(code):
    # CPython checks more than it has to from the 65th variable on, and after a
    # comprehension with a variable of the same name.
    simple = set(code.co_varnames[:64])
    simple -= {i.argval for i in dis.get_instructions(code) if i.opname == "LOAD_FAST_AND_CLEAR"}
    for instruction in dis.get_instructions(code):
        if instruction.opname == "LOAD_FAST_CHECK" and instruction.argval in simple:
            yield code.co_name, code.co_firstlineno, instruction.argval
    for constant in code.co_consts:
        if isinstance(constant, types.CodeType):
            yield from checked(constant)


def marked(lines):
    """The same from zpython's output, which has a mark at each such variable."""
    scopes = []
    for line in lines:
        depth = len(line) - len(line.lstrip(" "))
        name = line.strip()
        if name.startswith("."):
            if line.endswith(UNBOUND):
                yield scopes[depth // 2 - 1], name[1:].split(": ")[0]
        else:
            words = re.fullmatch(r".*? (\S+) line (\d+)( nested)?", name)
            scopes[depth // 2:] = [(words[1], int(words[2]))]


def run(zpython, path):
    return subprocess.run([zpython, "scopes", path], capture_output=True, encoding="utf-8", timeout=300)


def compare(zpython, path):
    """Returns how many variables zpython marks, how many CPython checks, and how zpython differs, if it does."""
    source = pathlib.Path(path).read_bytes()
    done = run(zpython, path)
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        try:
            expected = list(lines_of(symtable.symtable(source, path, "exec")))
        except SyntaxError as error:
            line = "%s:%d:%d: %s: %s\n" % (path, error.lineno, error.offset, type(error).__name__, error.msg)
            if done.returncode != 1 or done.stdout or not done.stderr.endswith(line):
                return 0, 0, "exit code %d, stdout %r, stderr %r instead of %r" % (
                    done.returncode, done.stdout[-300:], done.stderr[-300:], line)
            return 0, 0, None
        if done.returncode != 0:
            return 0, 0, "exit code %d: %s" % (done.returncode, done.stderr[-300:])
        lines = done.stdout.splitlines()
        for number, (ours, theirs) in enumerate(zip(lines + [None], expected + [None]), 1):
            if (ours or "").removesuffix(UNBOUND) != (theirs or ""):
                return 0, 0, "line %d differs:\n  zpython %r\n  CPython %r" % (number, ours, theirs)
        ours = {(*scope, name) for scope, name in marked(lines)}
        theirs = checks_of(path, source)
    # A decorated function starts at its decorator for CPython's compiler.
    known = {(scope, name) for scope, _, name in ours}
    missing = sorted((scope, line, name) for scope, line, name in theirs
                     if (scope, line, name) not in ours and (scope, name) not in known)
    if missing:
        return 0, 0, "CPython checks %s, zpython does not" % (missing,)
    return len(ours), len(theirs), None


class Program:
    """A random program that is about names and little else."""

    NAMES = ["a", "b", "c", "__p", "__class__", "super", "T"]

    def __init__(self, seed):
        self.random = random.Random(seed)
        # Without what is an error in most places, so that more is compared.
        self.careful = self.random.random() < 0.6
        self.lines = []

    def name(self):
        return self.random.choices(self.NAMES, (8, 8, 6, 4, 1, 1, 2))[0]

    def names(self):
        return ", ".join(self.random.sample(self.NAMES[:4], self.random.randint(1, 2)))

    def expr(self, depth=0):
        one = self.random.random
        if depth > 3 or one() < 0.4:
            return self.name() if one() < 0.85 else "0"
        inner = lambda: self.expr(depth + 1)
        kind = self.random.randrange(12)
        if kind == 0 and not (self.careful and one() < 0.9):
            return "(%s := %s)" % (self.name(), inner())
        if kind == 1:
            return "(lambda %s: %s)" % (self.arguments(depth, False), inner())
        if kind in (2, 3, 4, 5):
            clauses = ""
            for _ in range(self.random.choice((1, 1, 2))):
                clauses += " for %s in %s" % (self.name(), inner())
                if one() < 0.3:
                    clauses += " if " + inner()
            return ("[%s%s]", "{%s%s}", "(%s%s)", "{0: %s%s}")[kind - 2] % (inner(), clauses)
        if kind == 6:
            return "(%s if %s else %s)" % (inner(), inner(), inner())
        if kind == 7:
            return "(%s %s %s)" % (inner(), self.random.choice(("and", "or", "< 0 <", "+")), inner())
        if kind == 8:
            return "f'{%s}'" % self.name()
        if kind == 9:
            return self.random.choice(("(yield %s)", "(await %s)")) % inner() if one() < 0.2 and not self.careful else inner()
        return "%s(%s)" % (inner(), inner())

    def arguments(self, depth, annotated):
        names = self.random.sample(self.NAMES[:4], self.random.randint(0, 3))
        if names and not self.careful and self.random.random() < 0.05:
            names.append(names[0])
        result = []
        for i, name in enumerate(names):
            star = "*" if i == 1 and len(names) == 3 else ""
            result.append(star + name)
            if annotated and self.random.random() < 0.4:
                result[-1] += ": " + self.expr(depth + 2)
            if i + 1 == len(names) and self.random.random() < 0.3:
                result[-1] += "" if star else " = " + self.expr(depth + 2)
        return ", ".join(result)

    def type_parameters(self):
        if self.random.random() < 0.7:
            return ""
        first = "T"
        if self.random.random() < 0.4:
            first += ": " + self.expr(2)
        if self.random.random() < 0.3:
            first += " = " + self.expr(2)
        return "[%s%s]" % (first, self.random.choice(("", "", ", *__p", ", **c = " + self.expr(2))) if "=" not in first else "")

    def block(self, indent, depth):
        for _ in range(self.random.randint(1, 3 if depth else 6)):
            self.statement(indent, depth)

    def body(self, line, indent, depth):
        self.lines.append(indent + line)
        self.block(indent + " ", depth + 1)

    def statement(self, indent, depth):
        name, expr = self.name, self.expr
        add = lambda line: self.lines.append(indent + line)
        kind = self.random.randrange(28 if depth < 5 else 14)
        if kind < 3:
            add("%s = %s" % (name(), expr()))
        elif kind < 5:
            add(expr())
        elif kind == 5:
            add("del %s" % name())
        elif kind == 6 and not (self.careful and self.random.random() < 0.9):
            add("%s %s" % (self.random.choice(("global", "nonlocal")), self.names()))
        elif kind == 7:
            add("%s += %s" % (name(), expr()))
        elif kind in (8, 9):
            add("%s: %s%s" % (self.random.choice((name(), "(%s)" % name())), expr(1), self.random.choice(("", " = " + expr()))))
        elif kind == 10:
            add(self.random.choice(("import %s" % name(), "from a import b as %s" % name(), "import a.b")))
        elif kind == 11:
            add("type %s%s = %s" % (name(), self.type_parameters(), expr(1)))
        elif kind == 13 and depth:
            add(self.random.choice(("return %s" % expr(), "raise %s" % expr(), "break", "continue")))
        elif kind < 14:
            add("pass")
        elif kind < 18:
            self.body("%sdef %s%s(%s)%s:" % (self.random.choice(("", "", "", "async ")), name(), self.type_parameters(),
                                             self.arguments(1, True),
                                             " -> " + expr(1) if self.random.random() < 0.2 else ""), indent, depth)
        elif kind < 21:
            self.body("class %s%s(%s):" % (name(), self.type_parameters(), expr(1)), indent, depth)
        elif kind == 21:
            self.body("if %s:" % expr(), indent, depth)
            if self.random.random() < 0.5:
                self.body("else:", indent, depth)
        elif kind == 22:
            self.body("while %s:" % self.random.choice(("True", expr())), indent, depth)
        elif kind == 23:
            self.body("for %s in %s:" % (name(), expr()), indent, depth)
            if self.random.random() < 0.3:
                self.body("else:", indent, depth)
        elif kind == 24:
            self.body("with %s as %s:" % (expr(), name()), indent, depth)
        elif kind == 25:
            add("match %s:" % expr())
            self.body("case {0: %s, **%s}%s:" % ("b", "a", " if " + expr() if self.random.random() < 0.5 else ""), indent + " ", depth)
            if self.random.random() < 0.5:
                self.body("case _:", indent + " ", depth)
        else:
            self.body("try:", indent, depth)
            handlers = self.random.random() < 0.7
            if handlers:
                self.body("except %s as %s:" % (expr(), name()), indent, depth)
            if not handlers or self.random.random() < 0.5:
                self.body("finally:", indent, depth)

    def text(self):
        if self.random.random() < 0.1:
            self.lines.append("from __future__ import annotations")
        self.block("", 0)
        return "\n".join(self.lines) + "\n"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--zpython", type=os.path.abspath)
    parser.add_argument("--checks", help="only print what CPython checks in this file")
    parser.add_argument("--random", type=int, default=0)
    parser.add_argument("--seed", type=int, default=9)
    parser.add_argument("filters", nargs="*")
    options = parser.parse_args()
    if options.checks:
        warnings.simplefilter("ignore")
        print(checks_of("", pathlib.Path(options.checks).read_bytes()) or "set()")
        return 0
    if not options.zpython:
        parser.error("--zpython is missing")

    library = pathlib.Path(sysconfig.get_path("stdlib"))
    files = [str(path) for path in sorted(library.rglob("*.py")) if "site-packages" not in path.parts]
    in_library = len(files)
    files.append(str(HERE / "parser" / "grammar.py"))
    problems = []
    with tempfile.TemporaryDirectory() as temporary:
        directory = pathlib.Path(temporary)
        for part in ("valid", "invalid"):
            programs = (HERE / "scopes" / (part + ".txt")).read_text().split("\n---\n")
            for i, program in enumerate(programs):
                file = directory / ("%s-%d.py" % (part, i))
                file.write_text(program)
                files.append(str(file))
        for i in range(options.random):
            file = directory / ("random-%d.py" % (options.seed + i))
            file.write_text(Program(options.seed + i).text())
            files.append(str(file))
        files = [file for file in files if not options.filters or any(part in file for part in options.filters)]
        # The largest first: at the end they would keep one process busy alone.
        files.sort(key=os.path.getsize, reverse=True)
        ours = theirs = 0
        with concurrent.futures.ProcessPoolExecutor() as pool:
            for file, (own, checks, problem) in zip(files, pool.map(compare, [options.zpython] * len(files), files, chunksize=4)):
                ours += own
                theirs += checks
                if problem:
                    text = "\n" + pathlib.Path(file).read_text() if "random" in file else ""
                    problems.append("%s: %s%s" % (file, problem, text))

    for problem in problems:
        print("FAIL " + problem)
    print("%d files compared with CPython %s, %d of them of its library; %d variables may be unbound, CPython checks %d; %d problems" % (
        len(files), sys.version.split()[0], in_library, ours, theirs, len(problems)))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())

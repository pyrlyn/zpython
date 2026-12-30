"""Compares the syntax trees and syntax errors of zpython with CPython's.

Usage: parser.py --zpython PATH [filter ...]

Every Python file of this interpreter's standard library, of test/parser and
a few that are generated here go through `zpython ast`. What it prints has to
equal ast.dump(include_attributes=True), or CPython's error with its position.
The arguments after the options select files by a part of their path.
"""

import argparse
import ast
import concurrent.futures
import os
import pathlib
import random
import struct
import subprocess
import sys
import sysconfig
import tempfile
import warnings

HERE = pathlib.Path(__file__).resolve().parent
EXPORT = HERE.parent / "src" / "frontend" / "ast_export.py"
VERSION = "%d.%d" % sys.version_info[:2]


def nodes_of(tree):
    return {type(node).__name__ for node in ast.walk(tree)}


def expected(path):
    """What `zpython ast` has to do: exit code, stdout, the error, and the node classes in the file."""
    source = pathlib.Path(path).read_bytes()
    # ast.dump needs two frames for each level.
    sys.setrecursionlimit(10**5)
    try:
        tree = ast.parse(source, path)
    except SyntaxError as error:
        place = ""
        if (error.lineno or 0) > 0:
            place = ":%d" % error.lineno
            if (error.offset or 0) > 0:
                place += ":%d" % error.offset
        return 1, "", "%s%s: %s: %s\n" % (path, place, type(error).__name__, error.msg), set()
    except MemoryError as error:
        return 1, "", "%s: MemoryError: %s\n" % (path, error), set()
    return 0, ast.dump(tree, include_attributes=True) + "\n", "", nodes_of(tree)


def run(zpython, *arguments, path=None):
    environment = dict(os.environ)
    if path is not None:
        environment["PATH"] = str(path)
    return subprocess.run([zpython, *arguments], capture_output=True, encoding="utf-8",
                          errors="surrogateescape", env=environment, timeout=300)


def compare(zpython, path):
    """Returns the node classes in the file and, if zpython differs, how."""
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        code, out, err, nodes = expected(path)
    # The dump has no lone surrogate: repr escapes them.
    done = run(zpython, "ast", path)
    if done.returncode != code:
        return nodes, "exit code %d instead of %d: %s" % (done.returncode, code, done.stderr[-300:])
    if done.stdout != out:
        at = next((i for i, (a, b) in enumerate(zip(done.stdout, out)) if a != b), min(len(done.stdout), len(out)))
        return nodes, "the dump differs at %d:\n  zpython %r\n  CPython %r" % (
            at, done.stdout[max(at - 60, 0):at + 60], out[max(at - 60, 0):at + 60])
    # A file without an error may still have warnings.
    if code != 0 and not done.stderr.endswith(err):
        return nodes, "the error differs:\n  zpython %r\n  CPython %r" % (done.stderr[-300:], err)
    return nodes, None


def generate(directory):
    """Writes files with what no library file is sure to have."""
    characters = "".join(map(chr, range(sys.maxunicode + 1)))
    # As an escape, because some characters cannot stand in a source file.
    lines = ["'%s'" % "".join("\\U%08x" % ord(c) for c in characters[i:i + 4096]) for i in range(0, len(characters), 4096)]
    (directory / "characters.py").write_text("\n".join(lines))
    lines = [repr(bytes([a, b])) for a in range(256) for b in b"'\"a"]
    (directory / "bytes.py").write_text("\n".join(lines))

    numbers = random.Random(8)
    lines = []
    for exponent in range(-330, 311):
        lines += ["1e%d" % exponent, "9.999999999999999e%dj" % exponent]
    while len(lines) < 40000:
        number, = struct.unpack("<d", numbers.randbytes(8))
        if number == number and abs(number) != float("inf"):
            lines.append(repr(abs(number)))
        lines.append(repr(numbers.uniform(0, 10 ** numbers.randrange(20))))
        lines.append(repr(float(2 ** numbers.randrange(1024))))
        lines.append(repr(numbers.getrandbits(numbers.randrange(1, 600))))
    (directory / "numbers.py").write_text("\n".join(lines))

    (directory / "empty.py").write_bytes(b"")
    (directory / "bom.py").write_bytes(b"\xef\xbb\xbfa = 1\r\nb = '\xd0\xb6'\r\n")
    (directory / "latin.py").write_bytes("# coding: latin-1\na = 'é' + é\n".encode("latin-1"))
    (directory / "warning.py").write_text('a = "\\d"\n')
    (directory / "ast.py").write_text("raise Exception('zpython must not import this')\n")
    # As deep as zpython allows, with the module, the statement and the name.
    (directory / "deep.py").write_text("-" * 997 + "a\n")
    return [str(path) for path in sorted(directory.iterdir())]


def check_other_errors(zpython, directory):
    """The errors for which CPython's ast has no counterpart. Yields what is wrong."""

    def check(name, done, code, *parts):
        if done.returncode != code or done.stdout or not all(part in done.stderr for part in parts):
            yield "%s: exit code %d, stdout %r, stderr %r" % (name, done.returncode, done.stdout, done.stderr)

    file = str(HERE / "parser" / "grammar.py")
    empty = directory / "path"
    empty.mkdir()
    yield from check("no CPython", run(zpython, "ast", file, path=empty), 2,
                     "needs CPython " + VERSION, 'no "python%s" on PATH' % VERSION)
    yield from check("no file", run(zpython, "ast", "no/such/file.py"), 2, "cannot read no/such/file.py: No such file")

    fake = empty / ("python" + VERSION)
    for name, script, part in (
        ("no tree", "echo hello", "not a syntax tree"),
        ("a crash", "kill -9 $$", "was stopped"),
        ("an exit code", "exit 7", "exit code 7"),
    ):
        fake.write_text("#!/bin/sh\n%s\n" % script)
        fake.chmod(0o755)
        yield from check(name, run(zpython, "ast", file, path=str(empty) + ":/bin:/usr/bin"), 2, part)

    done = subprocess.run([sys.executable, EXPORT, "3.0", file], capture_output=True, text=True)
    yield from check("another version", done, 2, "needs CPython 3.0 to parse", "is cpython " + VERSION)

    deep = directory / "deep.py"
    deep.write_text("a = 1\nb = " + "-" * 2000 + "a\n")
    yield from check("too deep", run(zpython, "ast", str(deep)), 1,
                     str(deep) + ":2:", "nests more than 1000 levels deep")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--zpython", required=True, type=os.path.abspath)
    parser.add_argument("filters", nargs="*")
    options = parser.parse_args()

    library = pathlib.Path(sysconfig.get_path("stdlib"))
    files = [str(path) for path in sorted(library.rglob("*.py")) if "site-packages" not in path.parts]
    in_library = len(files)
    files += map(str, sorted((HERE / "parser").rglob("*.py")))
    problems = []
    seen = set()
    with tempfile.TemporaryDirectory() as temporary:
        directory = pathlib.Path(temporary)
        generated = directory / "generated"
        generated.mkdir()
        files += generate(generated)
        # From here, so that a module of the current directory could get in.
        os.chdir(generated)
        files = [file for file in files if not options.filters or any(part in file for part in options.filters)]
        # The largest first: at the end they would keep one process busy alone.
        files.sort(key=os.path.getsize, reverse=True)
        with concurrent.futures.ProcessPoolExecutor() as pool:
            for file, (nodes, problem) in zip(files, pool.map(compare, [options.zpython] * len(files), files)):
                seen |= nodes
                if problem:
                    problems.append("%s: %s" % (file, problem))
        problems += check_other_errors(options.zpython, directory)

    if not options.filters:
        text = EXPORT.read_text()
        known = set(text.split('GROUPS = """')[1].split('"""')[0].split())
        for name in sorted(known - seen):
            problems.append("no file has the node " + name)
        for name in sorted(seen - known):
            problems.append("ast_export.py does not know the node " + name)

    for problem in problems:
        print("FAIL " + problem)
    print("%d files compared with CPython %s, %d of them its library; %d node classes; %d problems" % (
        len(files), sys.version.split()[0], in_library, len(seen), len(problems)))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())

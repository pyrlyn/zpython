"""Compares the syntax trees and syntax errors of zpython with CPython's.

Usage: parser.py --zpython PATH [--random N] [--seed N] [filter ...]

Every Python file of this interpreter's standard library and of test/parser,
the lines of test/parser/snippets.txt, a few files that are generated here and
N programs with random mistakes go through `zpython ast`. What it prints has
to equal ast.dump(include_attributes=True), or CPython's error with its
position. Only for the random programs, the same line is enough: which one of
several mistakes CPython names can depend on the order in which its parser
tries the rules. The arguments after the options select files by a part of
their path.
"""

import argparse
import ast
import concurrent.futures
import os
import pathlib
import random
import re
import struct
import subprocess
import sys
import sysconfig
import tempfile
import unicodedata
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
    except MemoryError:
        # The stack of CPython's parser is full. That of zpython holds a little more.
        return 1, "", None, set()
    return 0, ast.dump(tree, include_attributes=True) + "\n", "", nodes_of(tree)


def run(zpython, *arguments, **options):
    return subprocess.run([zpython, *arguments], capture_output=True, encoding="utf-8",
                          errors="surrogateescape", timeout=300, **options)


def compare(zpython, path):
    """Returns the node classes in the file, whether only the words or the column of the error differ, and how."""
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        code, out, err, nodes = expected(path)
    # The dump has no lone surrogate: repr escapes them.
    done = run(zpython, "ast", path)
    if done.returncode != code:
        return nodes, False, "exit code %d instead of %d: %s" % (done.returncode, code, done.stderr[-300:])
    if done.stdout != out:
        at = next((i for i, (a, b) in enumerate(zip(done.stdout, out)) if a != b), min(len(done.stdout), len(out)))
        return nodes, False, "the dump differs at %d:\n  zpython %r\n  CPython %r" % (
            at, done.stdout[max(at - 60, 0):at + 60], out[max(at - 60, 0):at + 60])
    if err is not None and done.stderr != err:
        place = len(path) + 1
        same_line = done.stderr[place:].split(":")[0] == err[place:].split(":")[0]
        return nodes, same_line, "the error differs:\n  zpython %r\n  CPython %r" % (done.stderr[-300:], err)
    return nodes, False, None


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

    # Each character in a name, first and behind another one. Those that names
    # do not allow are errors, one for each file, so only a few of them.
    names = [c for c in characters if c.isidentifier()] + ["a" + c for c in characters if ("a" + c).isidentifier()]
    (directory / "names.py").write_text("\n".join(names))
    # Marks behind each other change places and make one character with others.
    marks = [c for c in characters if unicodedata.combining(c) and ("a" + c).isidentifier()]
    lines = [numbers.choice("aeiouAEIOU\u1100\uac00\u0915\u3042") + "".join(numbers.choices(marks, k=numbers.randint(1, 5)))
             for _ in range(20000)]
    (directory / "marks.py").write_text("\n".join(lines))
    called = [name for name in (unicodedata.name(c, None) for c in characters) if name]
    (directory / "called.py").write_text("\n".join('"\\N{%s}"' % name for name in called))
    for i, c in enumerate(numbers.sample([c for c in characters if not ("a" + c).isidentifier() and not 0xD800 <= ord(c) < 0xE000], 200)):
        (directory / ("character%d.py" % i)).write_text("a%s = 1\n" % c, newline="")

    (directory / "empty.py").write_bytes(b"")
    (directory / "bom.py").write_bytes(b"\xef\xbb\xbfa = 1\r\nb = '\xd0\xb6'\r\n")
    (directory / "latin.py").write_bytes("# coding: latin-1\na = 'é' + é\n".encode("latin-1"))
    (directory / "warning.py").write_text('a = "\\d"\n')
    (directory / "ast.py").write_text("raise Exception('zpython must not import this')\n")
    # As deep as zpython allows, with the module, the statement and the name.
    (directory / "deep.py").write_text("-" * 997 + "a\n")
    for i, line in enumerate((HERE / "parser" / "snippets.txt").read_text().splitlines()):
        snippet = ast.literal_eval(line)
        (directory / ("snippet%d.py" % (i + 1))).write_bytes(snippet if isinstance(snippet, bytes) else snippet.encode())
    return [str(path) for path in sorted(directory.iterdir())]


# What a mistake may put into a program, besides what is in it already.
PIECES = """if else elif for while def class return yield from import as in is not and or lambda try except finally with async
await pass break continue del global nonlocal assert raise match case type lazy print exec None True False _ x f a
( ) [ ] { } , : ; . ... -> ! := = == != <> < <= > >= + - * ** / // % @ | & ^ ~ << >> += $ ? \\ 1 2.5 3j 0x1 07 "s" b"b"
f"{x}" t"{x}" f"{x!r:>{w}}" u"u" ' f" {x } \t # c \u00e9 \u00b0 1_ 1a""".split() + ["\n", "\n ", "    ", "\t", " "]


def statements(files, count):
    """Short statements out of random files, without what is in front of them."""
    chosen = random.Random(1)
    result = []
    while len(result) < count:
        path = chosen.choice(files)
        try:
            source = pathlib.Path(path).read_text("utf-8")
            with warnings.catch_warnings():
                warnings.simplefilter("ignore")
                tree = ast.parse(source)
        except (SyntaxError, UnicodeDecodeError):
            continue
        lines = source.split("\n")
        for node in ast.walk(tree):
            if isinstance(node, ast.stmt) and node.end_lineno - node.lineno < 12:
                part = lines[node.lineno - 1:node.end_lineno]
                indent = len(part[0]) - len(part[0].lstrip(" "))
                # No docstrings: there are many, and little can go wrong in them.
                if part[0][indent:indent + 1] not in ("'", '"'):
                    result.append("".join((line[indent:] if line[:indent].isspace() else line) + "\n" for line in part))
    return result


def damage(chosen, text, others):
    parts = re.findall(r"\w+|\s+|[-+*/<>=!:]=|\*\*|//|->|.", text, re.DOTALL)
    for _ in range(chosen.choice((1, 1, 1, 2, 3))):
        if not parts:
            break
        at = chosen.randrange(len(parts))
        kind = chosen.randrange(6)
        if kind == 0:
            del parts[at]
        elif kind == 1:
            parts.insert(at, chosen.choice(PIECES))
        elif kind == 2:
            parts.insert(at, " " + chosen.choice(PIECES) + " ")
        elif kind == 3:
            parts[at] = chosen.choice(PIECES)
        elif kind == 4:
            other = chosen.randrange(len(parts))
            parts[at], parts[other] = parts[other], parts[at]
        else:
            parts[at:at + 1] = [parts[at], " ", parts[at]]
    text = "".join(parts)
    if chosen.random() < 0.2:
        text = text.rstrip("\n")
    if chosen.random() < 0.3:
        text += chosen.choice(others)
    return text


def generate_random(directory, files, count, seed):
    if count == 0:
        return []
    known = statements([str(HERE / "parser" / "grammar.py")] * 5 + files, 5000)
    result = []
    for i in range(seed, seed + count):
        chosen = random.Random(i)
        path = directory / ("random%d.py" % i)
        path.write_text(damage(chosen, chosen.choice(known), known), "utf-8", newline="")
        result.append(str(path))
    return result


def check_others(zpython, directory):
    """What has no counterpart in CPython's ast. Yields what is wrong."""

    def check(name, done, code, *parts):
        if done.returncode != code or done.stdout or not all(part in done.stderr for part in parts):
            yield "%s: exit code %d, stdout %r, stderr %r" % (name, done.returncode, done.stdout[-300:], done.stderr[-300:])

    file = str(HERE / "parser" / "grammar.py")
    done = run(zpython, "ast", file, env={"PATH": ""})
    if (done.returncode, done.stdout, done.stderr) != expected(file)[:3]:
        yield "no Python on PATH: exit code %d, stderr %r" % (done.returncode, done.stderr[-300:])
    yield from check("no file", run(zpython, "ast", "no/such/file.py"), 2, 'cannot read "no/such/file.py": FileNotFound')

    done = subprocess.run([sys.executable, EXPORT, "3.0", file], capture_output=True, text=True)
    yield from check("another version", done, 2, "needs CPython 3.0 to parse", "is cpython " + VERSION)

    # Whatever nests, the answer is an error and not a full stack.
    deep = directory / "deep.py"
    count = 20000
    for name, text in (
        ("signs", "-" * count + "a"),
        ("not", "not " * count + "a"),
        ("await", "await " * 2 + "a"),
        ("powers", "a**" * count + "a"),
        ("conditions", "a if b else " * count + "c"),
        ("lambdas", "lambda: " * count + "a"),
        ("sums", "a" + "+a" * count),
        ("attributes", "a" + ".a" * count),
        ("calls", "a" + "()" * count),
        ("elif", "if a: b\n" + "elif a: b\n" * count),
        ("round brackets", "(" * count),
        ("square brackets", "[" * count),
        ("f-strings", "f'{" * count),
        ("format specifications", "f'{a:" + "{a:" * count),
        ("blocks", "".join(" " * i + "if a:\n" for i in range(3000))),
        ("patterns", "match a:\n case " + "[" * count),
        ("pattern classes", "match a:\n case " + "a(" * count),
    ):
        deep.write_text("a = 1\n" + text + "\n")
        done = run(zpython, "ast", str(deep))
        if done.returncode != 1 or not done.stderr.startswith(str(deep) + ":"):
            yield "%d %s: exit code %d, stderr %r" % (count, name, done.returncode, done.stderr[-300:])
    deep.write_text("a = 1\nb = " + "-" * 2000 + "a\n")
    yield from check("too deep", run(zpython, "ast", str(deep)), 1,
                     str(deep) + ":2:", "nests more than 1000 levels deep")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--zpython", required=True, type=os.path.abspath)
    parser.add_argument("--random", type=int, default=0)
    parser.add_argument("--seed", type=int, default=49)
    parser.add_argument("filters", nargs="*")
    options = parser.parse_args()

    library = pathlib.Path(sysconfig.get_path("stdlib"))
    files = [str(path) for path in sorted(library.rglob("*.py")) if "site-packages" not in path.parts]
    in_library = len(files)
    of_library = files.copy()
    files += map(str, sorted((HERE / "parser").rglob("*.py")))
    problems = []
    seen = set()
    other_words = 0
    with tempfile.TemporaryDirectory() as temporary:
        directory = pathlib.Path(temporary)
        generated = directory / "generated"
        generated.mkdir()
        files += generate(generated)
        files += generate_random(generated, of_library, options.random, options.seed)
        # From here, so that a module of the current directory could get in.
        os.chdir(generated)
        files = [file for file in files if not options.filters or any(part in file for part in options.filters)]
        # The largest first: at the end they would keep one process busy alone.
        files.sort(key=os.path.getsize, reverse=True)
        with concurrent.futures.ProcessPoolExecutor() as pool:
            for file, (nodes, same_line, problem) in zip(files, pool.map(compare, [options.zpython] * len(files), files, chunksize=4)):
                seen |= nodes
                is_random = os.path.basename(file).startswith("random") and os.path.dirname(file) == str(generated)
                if problem and is_random and same_line:
                    other_words += 1
                elif problem:
                    text = "\n  in %r" % pathlib.Path(file).read_bytes()[:1000] if file.startswith(temporary) else ""
                    problems.append("%s: %s%s" % (file, problem, text))
        if not options.filters:
            problems += check_others(options.zpython, directory)

    if not options.filters:
        text = EXPORT.read_text()
        known = set(text.split('GROUPS = """')[1].split('"""')[0].split())
        for name in sorted(known - seen):
            problems.append("no file has the node " + name)
        for name in sorted(seen - known):
            problems.append("ast_export.py does not know the node " + name)

    for problem in problems:
        print("FAIL " + problem)
    print("%d files compared with CPython %s, %d of them its library; %d node classes; "
          "%d random programs with another error on the same line; %d problems" % (
              len(files), sys.version.split()[0], in_library, len(seen), other_words, len(problems)))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())

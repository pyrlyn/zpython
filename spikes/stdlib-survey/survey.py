"""Spike: how dynamic is the standard library of the Python that runs this script?

Parses every module in Lib (without tests, IDLE, vendored pip and similar) and counts constructs that matter to
an ahead-of-time compiler, then imports common modules and lists the C extension modules each needs.
Usage: python3 survey.py
"""

import ast
import collections
import pathlib
import subprocess
import sys
import sysconfig

LIB = pathlib.Path(sysconfig.get_path("stdlib"))
SKIP = {"test", "tests", "idlelib", "site-packages", "ensurepip", "lib2to3", "turtledemo", "lib-dynload", "__pycache__"}
COMMON = ["json", "re", "dataclasses", "collections", "typing", "enum", "functools", "datetime", "decimal", "asyncio",
          "pathlib", "argparse", "logging", "subprocess", "socket", "ssl", "hashlib", "sqlite3", "http.client", "unittest"]


def constructs(tree):
    found = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
            name = node.func.id
            if name in ("eval", "exec"):
                found.add("eval/exec call")
            elif name in ("setattr", "delattr") and len(node.args) > 1 and not isinstance(node.args[1], ast.Constant):
                found.add("setattr/delattr with a computed name")
            elif name in ("globals", "locals", "vars"):
                found.add("globals/locals/vars call")
            elif name == "__import__":
                found.add("__import__ call")
            elif name == "type" and len(node.args) == 3:
                found.add("class made by type(name, bases, dict)")
        elif isinstance(node, ast.Attribute) and node.attr == "_getframe":
            found.add("sys._getframe")
        elif isinstance(node, ast.ClassDef) and any(k.arg == "metaclass" for k in node.keywords):
            found.add("explicit metaclass")
        elif isinstance(node, ast.FunctionDef) and node.name in ("__getattr__", "__getattribute__"):
            found.add("__getattr__ or __getattribute__")
        elif isinstance(node, ast.FunctionDef) and node.name == "__del__":
            found.add("__del__")
    return found


files = functions = annotated = 0
counts = collections.Counter()
for path in sorted(LIB.rglob("*.py")):
    if SKIP & set(path.relative_to(LIB).parts):
        continue
    tree = ast.parse(path.read_bytes())
    files += 1
    counts.update(constructs(tree))
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            functions += 1
            a = node.args
            params = [p for p in a.posonlyargs + a.args + a.kwonlyargs if p.arg not in ("self", "cls")]
            annotated += node.returns is not None and all(p.annotation for p in params)

print(f"Python {sys.version.split()[0]}: {files} modules, {functions} functions, "
      f"{annotated} fully annotated ({annotated / functions:.1%})")
for name, n in counts.most_common():
    print(f"{n:5}  {n / files:5.1%}  {name}")

PROBE = """
import sys, importlib
importlib.import_module({name!r})
import importlib.machinery as m
native = [k for k, v in sys.modules.items() if getattr(getattr(v, '__spec__', None), 'loader', None) is m.BuiltinImporter
          or isinstance(getattr(getattr(v, '__spec__', None), 'loader', None), m.ExtensionFileLoader)]
print(len(sys.modules), len(native), ' '.join(sorted(native)))
"""
print("\nmodule: modules loaded, of them native (C)")
union = set()
for name in COMMON:
    out = subprocess.run([sys.executable, "-I", "-S", "-c", PROBE.format(name=name)], capture_output=True, text=True, check=True)
    total, native, names = (out.stdout.strip().split(" ", 2) + [""])[:3]
    union |= set(names.split())
    print(f"{name:12} {total:>4} {native:>3}")
print(f"union of native modules: {len(union)}\n{' '.join(sorted(union))}")

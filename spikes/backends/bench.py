"""Builds and runs the backend matrix; writes results.json. Every result is checked against CPython.

usage: python3.14 bench.py [rounds]      env: LLVM (prefix), PY314, PY315, PYCONFIG
"""
import json
import os
import pathlib
import statistics
import subprocess
import sys
import time

import emit
import kernels

HERE = pathlib.Path(__file__).parent
OUT = HERE / "build"
LLVM = os.environ.get("LLVM", "/opt/homebrew/opt/llvm")
CLANG = LLVM + "/bin/clang"
PY314 = os.environ.get("PY314", sys.executable)
PY315 = os.environ.get("PY315", os.path.expanduser("~/.local/share/mise/installs/python/3.15.2/bin/python3"))
PYCONFIG = os.environ.get("PYCONFIG", "/opt/homebrew/opt/python@3.14/bin/python3.14-config")
ROUNDS = int(sys.argv[1]) if len(sys.argv) > 1 else 5
MODELS = ["raw", "checked", "tagged"]


def sh(*cmd, env=None):
    p = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, env={**os.environ, **(env or {})})
    if p.returncode:
        sys.exit(f"{cmd}\n{p.stdout}{p.stderr}")
    return p.stdout


def timed(*cmd):
    t = time.perf_counter()
    sh(*cmd)
    return (time.perf_counter() - t) * 1e3


OUT.mkdir(exist_ok=True)
src = (HERE / "kernels.py").read_text()
pyflags = sh(PYCONFIG, "--includes").split(), sh(PYCONFIG, "--ldflags", "--embed").split()
sh(CLANG, "-O2", "-c", HERE / "rt.c", "-o", OUT / "rt.o")
sh(CLANG, "-O2", HERE / "lljit_host.c", OUT / "rt.o", f"-I{LLVM}/include", f"-L{LLVM}/lib", "-lLLVM", f"-Wl,-rpath,{LLVM}/lib", "-Wl,-export_dynamic", "-o", OUT / "lljit_host")
subprocess.run(["zig", "build", "--release=fast"], cwd=HERE / "zjit_host", check=True)
zjit = HERE / "zjit_host/zig-out/bin/zjit_host"

build = {}
for m in MODELS + ["boxed"]:
    (OUT / f"{m}.ll").write_text(emit.compile_module(src, "llvm", m))
    if m != "boxed":
        (OUT / f"{m}.zjit").write_text("\n".join(emit.compile_module(src, "zjit", m).values()))
    d = {"tagged": ["-DTAGGED"], "boxed": ["-DBOXED", *pyflags[0]]}.get(m, [])
    sh(CLANG, "-O2", *d, "-c", HERE / "aot_main.c", "-o", OUT / f"main_{m}.o")
    sh(CLANG, "-O2", *d, "-c", HERE / "rt.c", "-o", OUT / f"rt_{m}.o")
    comp = [timed(CLANG, "-O2", "-Wno-override-module", "-c", OUT / f"{m}.ll", "-o", OUT / f"{m}.o") for _ in range(ROUNDS)]
    link = [timed(CLANG, OUT / f"{m}.o", OUT / f"main_{m}.o", OUT / f"rt_{m}.o", *(pyflags[1] if m == "boxed" else []), "-o", OUT / f"aot_{m}") for _ in range(ROUNDS)]
    build[m] = {"compile_ms": statistics.median(comp), "link_ms": statistics.median(link), "exe_bytes": (OUT / f"aot_{m}").stat().st_size}

PYCODE = """
import sys, time, kernels
f, a, n = getattr(kernels, sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
ts = []
for _ in range(n):
    s = time.perf_counter(); r = f(a); ts.append((time.perf_counter() - s) * 1e3)
print(r, sorted(ts)[n // 2])
"""
run, jit = {}, {}


def record(conf, k, ms):
    run.setdefault(conf, {}).setdefault(k, []).append(ms)


want = {k: getattr(kernels, k)(a) for k, a in kernels.ARGS.items()}
for rnd in range(ROUNDS):
    for k, a in kernels.ARGS.items():
        def check(conf, r):
            assert int(r) == want[k], (conf, k, r, want[k])
        for conf, py, env in (("cpython-3.14", PY314, {}), ("cpython-3.15", PY315, {"PYTHON_JIT": "0"}), ("cpython-3.15-jit", PY315, {"PYTHON_JIT": "1"})):
            r, ms = sh(py, "-c", PYCODE, k, a, 5, env={**env, "PYTHONPATH": str(HERE)}).split()
            check(conf, r)
            record(conf, k, float(ms))
        for m in MODELS + ["boxed"]:
            r, ms, slow = sh(OUT / f"aot_{m}", k, a, 7).split()
            check("aot-" + m, r)
            record("aot-" + m, k, float(ms))
        for m in MODELS:
            t = int(m == "tagged")
            for host, file, lv in ((OUT / "lljit_host", f"{m}.ll", "O0"), (OUT / "lljit_host", f"{m}.ll", "O2"), (zjit, f"{m}.zjit", "o0"), (zjit, f"{m}.zjit", "o2")):
                conf = f"{'zjit' if host == zjit else 'lljit'}-{lv.lower()}-{m}"
                f = sh(host, OUT / file, lv, t, k, a, 7, 11).split()
                check(conf, f[0])
                record(conf, k, float(f[1]))
                rss = sh(host, OUT / file, lv, t, k, a, 1, 1).split()[6]  # one compile: the hosts never free code
                jit.setdefault(conf, []).append([*map(float, f[2:6]), float(rss), *map(float, f[7:])])

# 2**70 does not fit: what does each model return for grow(70)?
overflow = {"cpython": str(kernels.grow(70))}
for m in MODELS + ["boxed"]:
    p = subprocess.run([str(OUT / f"aot_{m}"), "grow", "70", "1"], capture_output=True, text=True)
    overflow[m] = p.stdout.split()[0] if p.returncode == 0 else p.stderr.strip()

summary = {
    "overflow_grow_70": overflow,
    "load": os.getloadavg(),
    "rounds": ROUNDS,
    "args": kernels.ARGS,
    "build": build,
    "run_ms": {c: {k: {"median": statistics.median(v), "min": min(v), "max": max(v)} for k, v in ks.items()} for c, ks in run.items()},
    # per configuration over all kernels and rounds: the module (all functions) is compiled each time
    "jit_us": {c: dict(zip(["parse", "opt", "codegen", "cold", "rss_mb", "code_bytes"], (statistics.median(x) for x in zip(*v)))) for c, v in jit.items()},
}
(HERE / "results.json").write_text(json.dumps(summary, indent=1) + "\n")
geo = lambda c: statistics.geometric_mean(run_ms[k]["median"] / summary["run_ms"][c][k]["median"] for k in kernels.ARGS)
run_ms = summary["run_ms"]["cpython-3.14"]
print("| configuration | " + " | ".join(kernels.ARGS) + " | geomean vs 3.14 |\n|---|" + "--:|" * (len(kernels.ARGS) + 1))
for c in summary["run_ms"]:
    print(f"| {c} | " + " | ".join(f"{summary['run_ms'][c][k]['median']:.2f}" for k in kernels.ARGS) + f" | {geo(c):.1f}x |")
print(json.dumps(summary["jit_us"]), overflow)
print(json.dumps(build), summary["load"])

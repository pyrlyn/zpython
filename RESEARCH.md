# zpython — Research: compiling Python to native code

Status: research, December 2026. Nothing here is decided. Recommendations are
marked **Recommendation**; choices that belong to the project owner are listed
in [§11 Open questions](#11-open-questions).

zpython is meant to sit next to its sibling projects
[pyrlyn/zgo](https://github.com/pyrlyn/zgo) (Go → LLVM, Zig backend, ARC) and
[pyrlyn/zjar](https://github.com/pyrlyn/zjar) (JAR → native, Zig + LLVM). This
document asks one question: **what would it take to compile Python ahead of
time into a native executable, and which design gives the best trade-off
between compatibility and speed?**

---

## Contents

1. [What "Python to native" can mean](#1-what-python-to-native-can-mean)
2. [Why Python is hard to compile](#2-why-python-is-hard-to-compile)
3. [Prior art](#3-prior-art)
4. [Lessons from prior art](#4-lessons-from-prior-art)
5. [Design space for zpython](#5-design-space-for-zpython)
6. [Recommended architecture](#6-recommended-architecture)
7. [Runtime and object model](#7-runtime-and-object-model)
8. [Standard library and C extensions](#8-standard-library-and-c-extensions)
9. [Testing and measuring](#9-testing-and-measuring)
10. [Risks](#10-risks)
11. [Open questions](#11-open-questions)
12. [Suggested next steps](#12-suggested-next-steps)
13. [References](#13-references)

---

## 1. What "Python to native" can mean

Five different things travel under the name "Python compiler". They differ in
what they keep of Python and what they give up.

| Approach | Output | Keeps | Gives up | Examples |
|---|---|---|---|---|
| **A. Bundle** | interpreter + bytecode in one file | everything | no speedup at all | PyInstaller, PyOxidizer |
| **B. CPython-API compiler** | C/native code that calls libpython for every operation | full semantics, all C extensions | modest speedups; libpython is still the runtime | Nuitka, Cython (pure Python mode), mypyc |
| **C. Static subset with its own runtime** | standalone native code, no libpython | Python syntax, most idioms | dynamic features, CPython C extensions, sometimes int semantics | Codon, Shed Skin, RPython, LPython, Pythran, SPy |
| **D. Superset language** | native code | Python look and feel | it is a different language; typed annotations are mandatory for speed | Mojo, Cython `.pyx` |
| **E. JIT** | machine code at run time | full semantics | not ahead of time; warm-up; memory | PyPy, CPython's experimental JIT, Cinder, Pyston |

zpython, by its name and family, is an ahead-of-time compiler (B, C or a
hybrid of the two). E is out of scope, but its type-specialisation and
guard techniques are relevant (§4).

---

## 2. Why Python is hard to compile

Every item below is something a static compiler would like to assume and
Python does not let it.

### 2.1 Names and bindings

- **Module globals and builtins are mutable dictionaries.** `len` can be
  rebound in a module or in `builtins` at any time, from any module. A call
  `len(x)` is a dictionary lookup unless the compiler proves nobody rebinds it.
- **Attributes live in `__dict__`.** Instances can grow attributes after
  `__init__`; classes can be patched (`Cls.method = f`); `__slots__` is opt-in.
- **`__class__` assignment** changes an object's type in place.
- **`globals()`, `locals()`, `vars()`, `sys._getframe()`** expose namespaces
  and frames as objects. PEP 667 (Python 3.13) made `locals()` in functions
  return a snapshot and `frame.f_locals` a write-through proxy, which helps a
  compiler a little: only frame introspection still needs real frames.

### 2.2 Operators and the data model

- `a + b` means: try `type(a).__add__(a, b)`, if `NotImplemented` try
  `type(b).__radd__(b, a)`, with a subclass-first rule. Every binary operator,
  comparison, `in`, indexing, iteration, `with` and attribute access goes
  through special methods, descriptors (`__get__`/`__set__`), `__getattr__`
  and `__getattribute__`.
- **Metaclasses, `__init_subclass__`, class decorators and
  `__set_name__`** run arbitrary code while a class is being built.
- **`int` has arbitrary precision.** `2**100` must work. Silently wrapping at
  64 bits (Codon's default) breaks real programs.
- **`float` is IEEE double**, but `int / int` returns `float` and mixed
  arithmetic follows promotion rules.
- **`str` is a sequence of code points** with O(1) indexing expected by most
  code; CPython uses PEP 393 (latin-1 / UCS-2 / UCS-4 per string).

### 2.3 Control flow

- **Exceptions are ordinary control flow.** `for` ends through
  `StopIteration`, `hasattr` and `getattr(x, n, default)` swallow
  `AttributeError`, `dict.get` vs `d[k]` + `KeyError` are both idiomatic.
  Throwing must be cheap.
- **Generators, `async`/`await`, `yield from`** need suspended frames.
- **Tracebacks and `except*` / `ExceptionGroup`** are observable.

### 2.4 Program structure

- **Imports execute code.** A module is a script run once at first import;
  the set of modules can depend on run-time values (`importlib`,
  `__import__(name)`, plugin discovery via entry points).
- **`eval`, `exec`, `compile`, `pickle` of classes by name, `type(name,
  bases, ns)`** create code and types at run time.
- **Type hints are optional and not enforced.** With PEP 649/749 (Python 3.14)
  annotations are evaluated lazily, so they are cheap to keep around but a
  compiler still cannot trust them without checks.

### 2.5 Memory and threads

- **CPython's memory semantics are observable.** Objects die as soon as the
  last reference goes (reference counting); `__del__` and `weakref` callbacks
  run deterministically for acyclic garbage; a cycle collector cleans up the
  rest. Lots of code relies on files closing when they go out of scope.
- **The GIL is going away.** Free-threaded CPython became officially
  supported in 3.14 (PEP 779). New code can no longer assume a global lock,
  and a new compiler should not either.

### 2.6 The ecosystem

Most of Python's value lives in C extensions (NumPy, pandas, lxml,
cryptography, …). They are written against the CPython C API and assume
CPython's object layout (`PyObject` header with `ob_refcnt` and `ob_type`).
A compiler with its own runtime either reimplements that ABI, bridges to a
real CPython, or gives these libraries up.

---

## 3. Prior art

Facts below are taken from the projects' documentation and announcements;
speedups are the projects' own claims, not measured by us.

### 3.1 CPython-API compilers (approach B)

**Nuitka** — compiles a whole program (or extension modules) to C that calls
the CPython C API. Full language compatibility, works with every C
extension, produces standalone folders/one-file binaries. Actively
developed (4.x series in 2026, Apache-2.0). Speedups are modest on general
code because objects, dicts and dispatch are still CPython's; the big wins
are startup, distribution and some constant folding / type shape knowledge.

**mypyc** — compiles type-annotated modules to C extensions, used to compile
mypy and black. Trusts annotations at function boundaries (checks at entry,
raises `TypeError` on mismatch), uses native ints/bools and vtable-based
classes for "native classes", falls back to generic `PyObject*` operations
elsewhere. The mypy project reports roughly 4x speedup from compiling mypy
itself. Restrictions on native classes: no monkey-patching, limited
metaclasses.

**Cython** — superset language, but its "pure Python mode" accepts plain
Python with optional type declarations. Emits C extensions against the
C API. Mature, ubiquitous in scientific Python.

### 3.2 Static subsets with their own runtime (approach C)

**Codon** (Exaloop) — Python-syntax language with whole-program type
inference, compiled through its own IR to LLVM. No GIL, real parallelism
(OpenMP-style `@par`), GPU support. Integers are 64-bit by default, `str` is
ASCII-oriented, collections are homogeneous; dynamic features are absent.
Interop with CPython via `from python import` (calls into an embedded
CPython) and `@python` functions. Relicensed from BSL to **Apache-2.0** in
2025 (v0.18). Claims 10–100x over CPython on typical compute code and
C-like speed. The closest existing design to "Python → LLVM", and the main
reference for type inference and monomorphisation.

**Shed Skin** — translates implicitly typed Python (a restricted subset) to
C++ via whole-program type inference. Long-lived research project; good
reference on inference precision versus program size.

**RPython** (PyPy's implementation language) — restricted Python analysed
after import (it compiles the live object graph, not source), whole-program
annotator, translated to C with a pluggable GC. The key idea worth stealing:
**run the module top level at build time, then compile the resulting
objects**, which handles decorators, metaprogramming and class construction
for free.

**LPython** (LCompilers) — statically typed Python subset (annotations
mandatory) lowered to ASR, shared with LFortran, then LLVM/C/WASM. Fast
compiles, small runtime. Activity in 2026 is unclear.

**SPy** (Antonio Cuni, Anaconda) — a new statically typed Python variant with
an interpreter for development and a compiler that emits C. Central idea:
**"redshifting"** — code is partially evaluated at compile time ("blue"
code runs during compilation, "red" code remains), so metaprogramming is
done by the compiler rather than forbidden. Under active development in 2026
(EuroPython 2026 talk).

**Pythran** — compiles numeric Python (NumPy-heavy kernels) to C++
extension modules. Narrow but very effective; shows the value of
recognising NumPy semantics.

**Numba** — JIT (LLVM) for numeric functions with an `@njit` decorator, but
supports AOT too. Typed "nopython mode" versus fallback "object mode" is the
same two-tier idea recommended below.

### 3.3 JITs and VMs (approach E, for lessons)

**PyPy** — meta-tracing JIT, generational moving GC, UTF-8 strings with an
index, storage strategies for lists (a list of ints is an `int64` array
until something else is stored), maps/hidden classes for instances.
Typically several times faster than CPython on pure Python code. C
extension support (cpyext) is slow — the clearest evidence that
**emulating the CPython C API on a different object model is expensive.**

**CPython** — specialising adaptive interpreter (PEP 659, 3.11+) does inline
caches and quickening. The experimental copy-and-patch JIT (3.13+) did not
become a supported component: PEP 836 was withdrawn in October 2026.
Free-threading (PEP 703) uses **biased reference counting**, immortal
objects and per-object locks; this is the reference for a thread-safe RC
runtime.

**Cinder / Static Python** (Meta) — a CPython fork where modules marked
`__static__` use annotations as enforced types, compile to typed bytecode
and JIT with unboxed primitives; untyped modules interoperate at
boundaries with checks. Strongest evidence that **gradual typing with
boundary checks works at production scale.**

**HPy** — a handle-based C API designed to be implementable efficiently on
runtimes that are not CPython. Few extensions have migrated, so it cannot be
relied on, but it is the right target if zpython ever offers its own
extension API.

### 3.4 Superset languages (approach D)

**Mojo** (Modular) — Python-like syntax, MLIR-based, ownership and value
semantics, `def` vs `fn`. Shows that once performance is the goal, people end
up designing a new language; zpython should stay with real Python.

---

## 4. Lessons from prior art

1. **Two tiers are unavoidable.** Every successful project either restricts
   the language (C) or keeps a generic slow path (B). The ones that last
   (Numba, mypyc, Cinder) do both: a fast typed tier and a generic boxed
   tier in the same program, with checked conversion at the boundary.
2. **Whole-program inference beats annotations for speed, annotations beat
   inference for predictability.** Codon and Shed Skin infer everything and
   reject what they cannot type; mypyc and LPython trust annotations. A
   compiler that uses annotations as seeds and inference to fill in,
   falling back to the generic tier instead of rejecting, gives both.
3. **Do metaprogramming at build time** (RPython, SPy). Executing module top
   level and class bodies at compile time turns decorators, `dataclass`,
   `enum`, `namedtuple`, `functools.wraps` and most metaclasses into
   constants the compiler can see.
4. **Do not change `int` semantics silently.** Codon's 64-bit ints are its
   most-cited incompatibility. Overflow-checked `i64` with promotion to a
   big integer costs one branch on the fast path (`llvm.sadd.with.overflow`).
5. **Emulating the CPython C API on a foreign object model is slow**
   (PyPy cpyext). Either be layout-compatible or bridge at coarse grain.
6. **Python already uses reference counting plus a cycle collector.** For
   zgo and zjar, ARC is a semantic change; for Python it *is* the semantics.
   The pyrlyn ARC work (escape analysis, RC elision, trial-deletion cycle
   collector) transfers directly and gains a correctness argument instead
   of losing one.
7. **Exceptions must be cheap to raise.** Zero-cost unwinding (C++ style) is
   free on the happy path but costs microseconds per throw; `StopIteration`
   and `KeyError` are thrown constantly. Nuitka and CPython use
   error-flag returns. Zig error unions map onto this directly.

---

## 5. Design space for zpython

### 5.1 Scope options

| Option | Description | Speed | Compatibility | Effort |
|---|---|---|---|---|
| **S1. Nuitka-like** | compile to calls into libpython | 1–2x | ~100% | medium |
| **S2. Codon-like** | static subset, own runtime, reject the rest | 10–100x on typed code | low; no C extensions | high |
| **S3. Hybrid** | own runtime, typed fast tier + generic tier implementing the full object model, build-time metaprogramming, optional CPython bridge | typed code near S2, untyped near S1 | high for pure Python; C extensions via bridge | very high |

**Recommendation: S3, staged so that the first milestones look like S2.**
Start with the typed tier on a well-defined subset (it produces visible
results), but design the IR and runtime so every value can also exist as a
generic boxed object. Never reject a program the generic tier could run;
only reject what is impossible without an interpreter (`eval`/`exec` of
unknown strings), and report it clearly.

### 5.2 Frontend language and parser

| Option | Pros | Cons |
|---|---|---|
| Parser in Zig (port of CPython's PEG grammar) | single binary, no Python needed at build time | must track grammar changes each release |
| Use CPython's `ast` module, serialise to zpython IR | exact parser, free with every release | needs CPython on the build machine |
| Front in Python, back in Zig (like zgo's Go front + Zig back) | build-time evaluation (§6.2) needs a Python interpreter anyway | two languages, bootstrap question |

**Recommendation:** the frontend in Python running on the host CPython
(pinned version), using `ast` and `symtable`, plus build-time execution of
module top levels. It emits a serialised typed IR ("ZPIR") consumed by the
Zig backend. This mirrors zgo's `zgo-front` (Go) → Zig backend split. A
self-hosted Zig parser can come later if build-time execution is replaced
by an abstract interpreter.

### 5.3 Type information

Sources, in decreasing trust:

1. **Build-time facts** — values that exist after running the module top
   level: classes, functions, decorators, constants, `Final`, `Enum`.
2. **Local inference** — literals, constructor calls, operator results on
   known types, flow-sensitive narrowing (`isinstance`, `is None`).
3. **Annotations** — treated as *checked* contracts: callers in the typed
   tier trust them, entries from the generic tier check them (mypyc and
   Static Python model).
4. **Whole-program inference** (Codon / Shed Skin style) over call graphs
   for unannotated functions; monomorphise per call-site type tuple with a
   cap, beyond which the function is compiled once in the generic tier.

Anything unknown is `object` (generic tier). Optional strict mode
(`--strict`) turns every fallback into an error, giving Codon-like
guarantees for those who want them.

### 5.4 Dynamic features policy

| Feature | Plan |
|---|---|
| monkey-patching module globals / builtins | allowed; the compiler assumes "not rebound" for builtins and globals it can see are never stored to, guarded by a per-module version counter checked on store (cheap) |
| patching classes after definition | classes are frozen after build time by default ("sealed"); unsealed classes (detected by stores to class attributes, or `--open-classes`) use dict-based dispatch |
| instance attributes outside `__init__` | hidden-class/shape objects (PyPy maps), dict fallback |
| `__getattr__`, descriptors, metaclasses | supported in the generic tier; known descriptors (`property`, `staticmethod`, `classmethod`, `functools.cached_property`) specialised |
| `eval`/`exec`/`compile` of strings | unsupported in M0–M6; later optional embedded interpreter |
| `sys._getframe`, `f_locals`, tracing (`sys.settrace`) | unsupported by default; shadow frames available behind a flag for tracebacks and `inspect` |
| dynamic `import` by name | allowed if the module set is closed at build time (`--include`), otherwise error at run time |
| `__del__`, `weakref` | supported; deterministic for acyclic garbage, like CPython |

---

## 6. Recommended architecture

```
 .py sources
     │
     ▼
 zpython-front  (Python, runs on the host CPython)
   ├─ parse (ast, symtable)
   ├─ build-time execution of module top levels (sandboxed import)
   ├─ snapshot of classes / functions / constants
   ├─ type inference + monomorphisation
   └─ emit ZPIR (typed, SSA, serialised)
     │
     ▼
 zpython backend  (Zig)
   ├─ ZPIR verifier
   ├─ lowering to MIR (shared design with zgo)
   ├─ generator / coroutine state machines
   ├─ exception lowering to error returns
   ├─ RC insertion + RC elision (escape analysis, borrow inference)
   └─ LLVM IR via LLVM C API
     │
     ▼
 LLVM (O2/O3, LTO with runtime)  →  object files
     │
     ▼
 zig cc / lld  + libzpyrt (Zig runtime)  →  native executable
```

### 6.1 Why share with zgo

zgo already plans an MIR, ARC insertion/optimisation, a trial-deletion
cycle collector and an LLVM C API emitter in Zig. zpython's backend after
ZPIR is the same problem with a different object model. **Recommendation:**
factor the shared parts (MIR, RC passes, cycle collector, LLVM emitter,
driver) into a common Zig package once zgo's M-stages stabilise, rather than
copying.

### 6.2 Build-time execution

Running user code at compile time is powerful and dangerous:

- Benefits: decorators, dataclasses, enums, `typing` constructs, registries
  and metaclasses resolve to concrete objects; constants fold; import
  graph becomes known.
- Costs: side effects at build time (network, files), non-determinism,
  `if __name__ == "__main__"` and environment-dependent code paths.
- Rules: only module top levels and class bodies run; `__main__` does not;
  the snapshot records which objects were created and fails the build if a
  needed object is not serialisable (open file, socket, thread). An opt-out
  per module (`# zpython: runtime-init`) compiles the top level as ordinary
  code executed at program start instead.

### 6.3 Exceptions

Every function that can raise returns an error flag (Zig `!T` in the
runtime, `{T, i1}` or out-parameter in LLVM). The current exception lives in
thread state (like CPython). Tracebacks are built lazily from a static
table of call-site locations, not from frames. `for` loops over known
iterators never materialise `StopIteration`.

### 6.4 Generators and async

Lower to explicit state machines in MIR (heap-allocated frame object with a
resume index), not LLVM coroutine intrinsics: the frame layout must be
visible to RC and cycle collection, and zgo needs the same for closures.
`async` functions are generators with an awaitable protocol; `asyncio` runs
on top unchanged once its C accelerators exist (§8).

### 6.5 Threads

Target the free-threaded model from day one: no GIL. Use biased reference
counting (owner thread non-atomic, other threads atomic) and immortal
objects for constants, as in PEP 703. Container operations take per-object
locks only when the object is shared (bit in header). A `--single-thread`
build drops atomics entirely.

---

## 7. Runtime and object model

### 7.1 Values

- **Unboxed in the typed tier:** `int` as `i64` with overflow branch to
  big-int, `float` as `f64`, `bool` as `i1`, `None` as unit, small tuples as
  structs, `str` as pointer to string object, sealed class instances as
  structs with a header.
- **Boxed in the generic tier:** a tagged 64-bit word — small ints and
  floats can be tagged (NaN-boxing or low-bit tagging), everything else is a
  pointer to an object with a header `{refcnt, type, flags}`.

### 7.2 Objects

- Header compatible in *shape* with CPython (`refcount`, `type`) but not ABI
  compatible; see §8.2 for why.
- Instances use shapes (hidden classes) for attribute layout; `__slots__`
  and sealed classes get fixed layout; `__dict__` materialises on demand.
- `list` uses storage strategies (int / float / object) like PyPy.
- `dict` is the compact ordered dict (index table + entries), with
  key-sharing for instance dicts.
- `str`: **UTF-8 with a lazily built code-point index** (PyPy's choice),
  ASCII fast path. Cheaper interop with C/Zig than PEP 393, slower worst
  case for random indexing of non-ASCII strings.

### 7.3 Memory

Reference counting is Python's semantics, so it is not a compromise here:

- RC insertion on MIR, elision via escape analysis and borrowed references
  (Lobster and Swift-style; the same passes as zgo).
- Trial-deletion (synchronous Bacon–Rajan) cycle collector over container
  objects, triggered by allocation thresholds — the same policy family as
  CPython's `gc` module. `gc.collect()`, `gc.disable()` work.
- Allocator: size-class arenas per thread (mimalloc-like), as CPython 3.13+
  free-threading uses mimalloc.

---

## 8. Standard library and C extensions

### 8.1 Standard library

Most stdlib modules are pure Python; the rest are C modules or have C
accelerators. Pure-Python
modules compile like user code (with generic-tier fallbacks wherever they
are dynamic). C modules must be replaced by Zig implementations. Rough
priority, by how often programs need them:

1. Core builtins and types: `builtins`, `sys`, `_io`, `_codecs`, `_weakref`,
   `_thread`, `errno`, `time`, `math`, `_operator`, `_functools`,
   `_collections`, `itertools`, `_abc`.
2. Text and data: `_sre` (regex engine), `_json`, `_struct`, `binascii`,
   `_datetime`, `_random`, `_bisect`, `_heapq`, `unicodedata`.
3. OS and I/O: `posix`, `_socket`, `select`, `_signal`, `_stat`, `_posixsubprocess`.
4. Heavier: `_ssl` (via a TLS library), `_hashlib`, `zlib`, `_sqlite3`,
   `_decimal`, `_asyncio`, `_pickle`, `_ctypes`.

Many of these have pure-Python fallbacks in CPython (`_pydecimal`,
`_pydatetime`, `_pyio`, `json` without `_json`) that can be used first.

### 8.2 C extensions

Options, from cheapest to most compatible:

| Option | Cost | Compatibility | Performance |
|---|---|---|---|
| None (Codon-like) | 0 | no NumPy etc. | — |
| **CPython bridge**: embed libpython, import extension modules there, pass proxies across the boundary | medium | most extensions | boundary crossings are slow; fine for coarse calls (NumPy ops on whole arrays) |
| Emulate the C API on zpython objects (cpyext-like) | very high | most extensions | slow (PyPy experience) |
| Make objects ABI-compatible with CPython | extreme; freezes zpython's layout to CPython's | best | good |
| HPy | low | only HPy-ported extensions | good |

**Recommendation:** no extensions until the core is solid, then a CPython
bridge (Codon's `from python import` model, but transparent: `import numpy`
resolves to the bridge when no zpython implementation exists). Native
NumPy-subset support (Codon v0.18 did this, Pythran did it first) is a
separate, later optimisation.

---

## 9. Testing and measuring

- **Differential testing against CPython:** every test program runs under
  the pinned CPython and zpython; stdout, stderr, exit code and raised
  exception types must match. Same oracle model as zjar's JVM fixtures.
- **CPython's own test suite** (`Lib/test`) as a compatibility score,
  tracked per module, with a published pass rate.
- **Benchmarks:** pyperformance (general), the Codon and Shed Skin example
  sets (typed compute), plus startup time and binary size. Compare against
  CPython, PyPy, Nuitka, Codon.
- **Fuzzing:** grammar-based program generation compared against CPython.
- **RC correctness:** a debug runtime that poisons freed objects and checks
  refcounts at exit (leaks and use-after-free are the typical ARC bugs).

---

## 10. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| Scope: Python's object model and stdlib are huge | never reaches usefulness | typed-subset milestones first; reuse pure-Python stdlib; publish compatibility score |
| Build-time execution side effects | surprising builds, security | run in a subprocess sandbox; opt-out per module; document clearly |
| Inference blow-up on large programs | slow compiles | per-function caps, fall back to generic tier |
| C extensions dominate real workloads | users cannot adopt | CPython bridge milestone; target CLI tools / services first |
| Generic tier is no faster than CPython | "why bother" | the generic tier is a correctness net; speed comes from the typed tier and RC elision |
| Python versions keep moving (grammar, `typing`) | maintenance | pin one version per release; frontend uses host `ast` |
| Overlap with zgo backend causes coupling | slows both | share only after zgo's MIR stabilises; versioned shared package |

---

## 11. Open questions

These are the owner's to decide.

1. **Scope:** S2 (static subset, Codon-like) or S3 (hybrid with generic
   tier)? This research recommends S3, staged.
2. **Pinned Python version:** 3.14 (stable, free-threading officially
   supported, lazy annotations) or 3.15 (released October 2026)?
3. **Frontend language:** Python on the host CPython (recommended) or a
   parser in Zig from the start?
4. **Build-time execution of module top levels:** default on (recommended),
   opt-in, or not at all?
5. **Integer semantics:** exact Python ints by default with overflow
   promotion (recommended), or `i64` by default like Codon?
6. **C extensions:** none, CPython bridge (recommended later), or C API
   emulation?
7. **Shared backend with zgo:** common Zig package, or independent copy?
8. **Targets:** macOS arm64 + Linux x86_64/arm64 first, as in zgo?
9. **Product focus:** standalone CLI tools/services (startup + distribution)
   or compute kernels (raw speed)? This decides which milestones come first.

---

## 12. Suggested next steps

If S3 is accepted, a plan document (`PLAN.md`) would turn this into tasks.
A first sketch of milestones:

- **M0** — repo scaffold (Zig build, mise, CI), frontend parses a file and
  emits ZPIR for functions on `int`/`float`/`bool`; backend compiles to an
  executable; differential test harness against CPython.
- **M1** — typed tier: functions, loops, `if`, exact `int` with overflow
  promotion, `float`, `str` basics, `list`/`dict`/`tuple` of known types,
  `print`.
- **M2** — classes (sealed), methods, inheritance, `__init__`, special
  methods for operators; RC insertion without elision.
- **M3** — exceptions (error returns, tracebacks), generators, closures,
  comprehensions.
- **M4** — generic tier: boxed values, dynamic dispatch, descriptors,
  `__getattr__`, open classes; mixed typed/generic code with boundary
  checks.
- **M5** — build-time execution of module top levels, imports, pure-Python
  stdlib modules compile.
- **M6** — RC elision, cycle collector, benchmarks published.
- **M7** — Zig replacements for core C modules (§8.1 groups 1–2).
- **M8** — threads (biased RC), `asyncio`.
- **M9** — CPython bridge for C extensions.

---

## 13. References

Approach B:
- Nuitka — https://nuitka.net/ and https://github.com/Nuitka/Nuitka
- mypyc — https://mypyc.readthedocs.io/
- Cython — https://cython.org/

Approach C:
- Codon — https://github.com/exaloop/codon, docs https://docs.exaloop.io/;
  Shajii et al., "Codon: A Compiler for High-Performance Pythonic
  Applications and DSLs", CC 2023; license change:
  https://www.exaloop.io/blog/codon-2025
- Shed Skin — https://github.com/shedskin/shedskin
- RPython — https://rpython.readthedocs.io/
- LPython — https://github.com/lcompilers/lpython
- SPy — https://github.com/spylang/spy
- Pythran — https://github.com/serge-sans-paille/pythran
- Numba — https://numba.pydata.org/

Approach D/E and runtime techniques:
- PyPy — https://www.pypy.org/
- PEP 659 (specialising adaptive interpreter) — https://peps.python.org/pep-0659/
- PEP 703 (free-threading, biased RC) — https://peps.python.org/pep-0703/
- PEP 779 (free-threading supported) — https://peps.python.org/pep-0779/
- PEP 667 (`locals()` semantics) — https://peps.python.org/pep-0667/
- PEP 649 / 749 (deferred annotations) — https://peps.python.org/pep-0649/
- PEP 836 (supported JIT, withdrawn) — https://peps.python.org/pep-0836/
- Cinder / Static Python — https://github.com/facebookincubator/cinder
- HPy — https://hpyproject.org/
- Mojo — https://www.modular.com/mojo

Memory management:
- Bacon & Rajan, "Concurrent Cycle Collection in Reference Counted
  Systems", ECOOP 2001.
- Choi, Shull, Torrellas, "Biased Reference Counting", PACT 2018.
- Chambers, Ungar, Lee, "An Efficient Implementation of SELF", OOPSLA 1989
  (maps / hidden classes); PyPy blog, "Efficiently Implementing Python
  Objects with Maps", 2010.

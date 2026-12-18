---
title: "Research: compiling Python to native code"
aliases:
  - Research
tags:
  - zpython
  - research
---

# zpython — Research: compiling Python to native code

Status: research, December 2026. Two things are decided by the owner:

- **Two compilation modes:** ahead of time through LLVM, and a JIT that uses
  LLVM IR together with [zjit](https://github.com/pyrlyn/zjit), the code
  generator [zrust](https://github.com/pyrlyn/zrust) uses.
- **Two memory modes:** GC through [zgc](https://github.com/pyrlyn/zgc), or ARC.

Everything else is a recommendation, marked **Recommendation**. The owner has
since decided many of these points: [PLAN.md §2](PLAN.md#2-decisions) is the
current list, and it wins where this document says something else. The plan
built on this research is [PLAN.md](PLAN.md).

Two names need care. `zjit` here is pyrlyn/zjit, not Ruby's ZJIT. `zgc` is
pyrlyn/zgc, not the Java ZGC.

zpython is meant to sit next to its sibling projects
[pyrlyn/zgo](https://github.com/pyrlyn/zgo) (Go → LLVM, Zig backend, ARC) and
[pyrlyn/zjar](https://github.com/pyrlyn/zjar) (JAR → native, Zig + LLVM). This
document asks one question: **what would it take to compile Python to native
code, both ahead of time and at run time, and which design gives the best
trade-off between compatibility and speed?**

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
12. [Next steps](#12-next-steps)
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

zpython combines a hybrid of B and C for ahead-of-time builds with E for
running a program directly. Both modes share one frontend, one IR and one
runtime (§6).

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
become a supported component: PEP 836 was withdrawn in October 2026, and LWN
expects the JIT to leave CPython's main branch early in the 3.16 cycle. The PEP
reports a geometric mean gain of 4–12% over the interpreter for 3.15.
Free-threading (PEP 703) uses **biased reference counting**, immortal
objects and per-object locks; this is the reference for a thread-safe RC
runtime.

**Cinder / Static Python** (Meta) — a CPython fork where modules marked
`__static__` use annotations as enforced types, compile to typed bytecode
and JIT with unboxed primitives; untyped modules interoperate at
boundaries with checks. Strongest evidence that **gradual typing with
boundary checks works at production scale.**

Its successor **CinderX** is an extension for stock CPython 3.14+. It is a
method JIT: bytecode → typed SSA (HIR) → LIR → machine code. Reference counts
are explicit in HIR and inserted by the last HIR pass, which classifies each
value as uncounted, borrowed or owned. Guards carry a frame state, and a
failing guard rebuilds the frame and continues in the interpreter.

**Unladen Swallow** (Google, 2009–2011) — a CPython fork with an LLVM JIT, and
the direct precedent for "Python through LLVM at run time". PEP 3146 reports
1.0–2.9x on most benchmarks against a goal of 5x, peak memory 1.1–7.9x that of
CPython, start-up 1.4–2.5x slower, and a stripped binary of 12 MB instead of
1.3–1.6 MB. The retrospective calls LLVM's code generation good but expensive
and says the useful optimisations need run-time type feedback, which LLVM does
not supply.

**Pyston** — started with an LLVM tier (2014). Its second version replaced it
with a very low-overhead DynASM JIT, quickening and attribute caches, and
claims roughly 30% on web macrobenchmarks. The repository was archived in
November 2026.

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
4. **Do not change `int` semantics silently.** Codon's 64-bit ints are a
   visible incompatibility. Overflow-checked `i64` with promotion to a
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
8. **LLVM must not be the only JIT tier.** Unladen Swallow and the first Pyston
   both paid for it in compile time and memory. A cheap baseline tier has to
   make code runnable at once; LLVM is worth its cost only on hot code with
   type feedback, compiled in the background.
9. **A JIT on top of CPython's object model gains little.** CPython's own JIT
   reached 4–12%. The large gains (PyPy, Codon) come from owning the object
   model: unboxed values, shapes and removed reference counts.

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

**Recommendation:** a parser in Zig. An earlier version of this document
recommended CPython's `ast` module. The JIT mode changes the answer:

- `zpython run` compiles at run time. A frontend hosted on CPython would make
  every program start a second Python and depend on one being installed.
- `eval`, `exec` and `compile` need the frontend inside the process.
- Build-time execution (§6.2) no longer needs CPython: the JIT can run module
  top levels itself, on zpython's own objects.

CPython stays as the **test oracle**. Its `ast.dump` output gives an exact
check of the Zig parser on the whole standard library, so the risk of a parser
that drifts from the grammar is easy to control.

### 5.3 Type information

Sources, in decreasing trust:

1. **Build-time facts** — definitions the compiler can see in the source, or,
   with build-time execution, values that exist after running the module top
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
(`--strict`) refuses code without annotations in the user's own modules; the
standard library and installed packages stay permissive.

### 5.4 Dynamic features policy

| Feature | Plan |
|---|---|
| monkey-patching module globals / builtins | allowed; the compiler assumes "not rebound" for builtins and globals it can see are never stored to, guarded by a per-module version counter checked on store (cheap) |
| patching classes after definition | allowed; classes carry a version. Code that assumed a layout or method checks the version (AOT) or is invalidated (JIT). `--sealed-classes` forbids patching and removes the checks |
| instance attributes outside `__init__` | hidden-class/shape objects (PyPy maps), dict fallback |
| `__getattr__`, descriptors, metaclasses | supported in the generic tier; known descriptors (`property`, `staticmethod`, `classmethod`, `functools.cached_property`) specialised |
| `eval`/`exec`/`compile` of strings | JIT mode: supported, the compiler is in the process. AOT mode: an error at run time that names the call. CPython's `dataclasses` and `namedtuple` use them, so AOT needs replacements |
| `sys._getframe`, `f_locals`, tracing (`sys.settrace`) | unsupported by default; shadow frames available behind a flag for tracebacks and `inspect` |
| dynamic `import` by name | allowed if the module set is closed at build time (`--include`), otherwise error at run time |
| `__del__`, `weakref` | supported; deterministic for acyclic garbage, like CPython |

---

## 6. Recommended architecture

```
                 .py sources
                      │
                      ▼
        frontend (Zig): parser, scopes
                      │
                      ▼
        MIR (typed SSA, explicit ownership)
        generators, exceptions, RC insertion
                      │
      ┌───────────────┴────────────────┐
      ▼                                ▼
 zpython build (AOT)             zpython run (JIT)
 inference, RC elision           tier 1: MIR → zjit IR → machine code
 MIR → LLVM IR → object          tier 2: hot code + type feedback
 link with libzpyrt                      MIR → LLVM IR → ORC
      │                                │
      └───────────────┬────────────────┘
                      ▼
       libzpyrt (Zig): objects, builtins, stdlib
                      │
          memory: GC (zgc) or ARC
```

### 6.1 Why share with zgo

zgo already plans an MIR, ARC insertion/optimisation, a trial-deletion
cycle collector and an LLVM C API emitter in Zig. zpython's backend after
the frontend is the same problem with a different object model. **Recommendation:**
factor the shared parts (MIR, RC passes, cycle collector, LLVM emitter,
driver) into a common Zig package once zgo's M-stages stabilise, rather than
copying. *Decided since:* no shared code at the start; task T3 checks whether a
shared LLVM package makes sense.

### 6.2 Build-time execution

**Recommendation:** not in the first milestones. Compile each module top level
as ordinary code that runs at program start, as CPython does. Add build-time
execution later as an opt-in start-up optimisation, run by zpython's own JIT.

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

The target is the free-threaded model of PEP 703: biased reference counting,
immortal constants and per-object locks on containers. It cannot be the first
step, because the collectors in zgc run on a single mutator thread: counts are
plain 32-bit fields, and the trial-deletion collectors keep their state in
global variables.

**Recommendation:** start with one global runtime lock, the model every Python
program already works with. Keep every count behind a MIR operation, so that a
thread-safe count can replace it in one place once zgc supports more than one
mutator.

### 6.6 JIT mode: LLVM IR plus zjit

What the two code generators offer (zjit at
[`6ace677`](https://github.com/pyrlyn/zjit/commit/6ace6776e8e281911a7916f83870b47226132785),
LLVM 22):

| | zjit | LLVM through ORC |
|---|---|---|
| Role | baseline tier, every function | optimising tier, hot functions |
| Input | its own IR, built in memory | LLVM IR |
| Strength | fast emission, small, pure Zig | code quality |
| Weakness | fewer optimisations | compile time, memory, a large library |
| Hosts | macOS, Linux, Windows; x86-64 and AArch64 for full IR | the same and more |

zjit does not read LLVM IR. zrust solves the same problem by lowering its own
mid-level IR to each generator separately, and zpython can do the same:

| Option | Cost |
|---|---|
| **MIR → zjit IR and MIR → LLVM IR** (zrust's way) | two lowerings to keep in step |
| MIR → LLVM IR → zjit IR | one lowering, but every baseline compile pays for LLVM, and a translator for LLVM IR has to be written |

**Recommendation:** two lowerings from one MIR. The generic tier is mostly
calls into the runtime, so each lowering is small, and the baseline tier works
without loading LLVM at all.

Gaps found in zjit's IR that the baseline has to work around or fix upstream:

- No add, subtract or multiply that reports overflow. Addition can test the
  signs of its operands and result. Multiplication needs a runtime call or a
  new instruction.
- No atomic operations, which matters only for free threading.
- No deoptimisation, stack maps or patchable code. Its tiered engine switches
  tiers at calls only and frees old code only when the engine is destroyed.
- `JitPool`, which packs functions into shared memory, is not thread-safe. Its
  `JitRuntime` maps at least 16 KiB for each function, too much for thousands
  of Python functions.

**Deoptimisation.** LLVM's stack maps, patch points and statepoints are all
documented as experimental, with no compatibility between releases, and zjit
has none. **Recommendation:** do not depend on them. Give every function a
canonical frame in memory, as Stator's baseline JIT does. Baseline code keeps
locals there. Optimised code keeps them in registers, and each guard has a cold
exit block that stores the live values into the frame and jumps to the
baseline's entry for that point. This is ordinary IR in both generators. Its
cost is code size in cold blocks, which a spike should measure first.

Inline caches need no code patching either: each site owns a small data record
(version, slot, target) that the code loads.

### 6.7 What each mode is for

| | `zpython build` (AOT) | `zpython run` (JIT) |
|---|---|---|
| Result | standalone executable | runs the program in place |
| Type knowledge | annotations, inference | the same, plus observed types |
| Wrong guess | generic path in the same binary | exit to baseline code |
| `eval`/`exec` | no | yes |
| Start-up | native | pays for compilation |
| LLVM at run time | no | only for the second tier |

Both must produce the same output for the same program. That gives a strong
test: each mode is an oracle for the other, beside CPython.

---

## 7. Runtime and object model

### 7.1 Values

Tagging matters because of the integers. NaN-boxing leaves about 48 bits for a
small int but keeps floats out of the heap. Low-bit tagging gives 63-bit ints
and allocates floats in the generic tier. **Recommendation:** low-bit tagging,
confirmed by a spike, because unboxed floats are the typed tier's job.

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

#### What zgc provides

Both memory modes count references. None of zgc's collectors is a classic
tracing GC: each one is reference counting plus a way to find cycles.

| zgc collector | Cycles | When an object without cycles dies | Fit for Python |
|---|---|---|---|
| `perceus` | collected, synchronous | at once | **GC mode default** |
| `incremental` | collected in time slices | at once | GC mode, shorter pauses |
| `epoch` | collected on a background thread | later | gated: delays `__del__` and closing files |
| `compact` | collected, small collector | at once | not needed at first |
| `rc` | leak | at once | **ARC mode** |

This is good news. One object header, one ownership pass and one code generator
serve both modes, and the mode only selects the library that is linked:

- **`--memory=gc`** (default): counting plus cycle collection, the behaviour
  CPython users know.
- **`--memory=arc`**: counting only. No collector and no pauses, but cycles are
  never freed. zkotlin has the same switch and the same rule. zpython should
  report leaked cycles on request and point to `weakref`.

The language reference calls immediate destruction a CPython implementation
detail, but much code depends on it, so both modes should keep it.

#### What Python needs and zgc lacks

- **Finalizers.** Python calls every `__del__` and weak reference callback of a
  garbage cycle before it destroys the cycle, and an object may bring itself
  back to life. zgc has no hook between finding garbage and freeing it. This
  needs a change in zgc.
- **More than one mutator thread** (§6.5).
- **Introspection** for the `gc` module: `get_objects`, `freeze`, generations.

#### Where Python makes counting harder

- Almost every container can be part of a cycle, so most objects go to the
  collector's traced region. In other languages types rule most objects out.
- Cycles are common: every class refers to itself through its MRO, a nested
  recursive function refers to itself through its closure, and an exception can
  refer to the frame that holds it. ARC mode must treat classes and modules as
  immortal and avoid keeping frames in tracebacks, or ordinary programs leak.
- **Release at last use**, which zkotlin applies, is visible in Python: a local
  lives until it is rebound, deleted or the function returns. Early release is
  correct only for values whose destruction cannot run user code.

#### Counting and allocation

- RC insertion on MIR, elision via escape analysis and borrowed references
  (Lobster and Swift-style; the same passes as zgo).
- Allocation goes through zgc's regions. `gc.collect()` and `gc.disable()` map
  to the collector in GC mode.
- A lesson from CPython: 3.14.0–3.14.4 shipped an incremental collector and
  returned to the generational one in 3.14.5 because garbage piled up. Measure
  peak memory as well as pauses before changing the default collector.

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
| Implement only `abi3t`, the stable ABI of Python 3.15 ([PEP 803](https://peps.python.org/pep-0803/)) | not measured | only extensions built for it | not measured; `PyObject` is opaque, so a different object layout may work without proxies |

**Recommendation:** no extensions until the core is solid, then a CPython
bridge (Codon's `from python import` model, but transparent: `import numpy`
resolves to the bridge when no zpython implementation exists). Native
NumPy-subset support (Codon v0.18 did this, Pythran did it first) is a
separate, later optimisation. The owner chose Python 3.15 partly for `abi3t`;
task T43 compares it with the bridge.

---

## 9. Testing and measuring

First measurements, with their limits, are in
[spikes/README.md](spikes/README.md).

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
| Python versions keep moving (grammar, `typing`) | maintenance | pin one version per release; compare the Zig parser with CPython's `ast` |
| Overlap with zgo backend causes coupling | slows both | share only after zgo's MIR stabilises; versioned shared package |
| Two code generators and two memory modes | four configurations to keep correct | one MIR, one runtime; run every test in all four |
| LLVM makes the JIT slow and large, as in Unladen Swallow | JIT mode loses to CPython on short programs | zjit baseline first; load LLVM only when a function is hot |
| zjit and zgc lack features zpython needs | blocked tasks | list gaps in early spikes; fix upstream, not in a fork |
| Python leaks under ARC mode | memory growth users do not expect | GC mode is the default; leak report; documentation |

---

## 11. Open questions

These are the owner's to decide.

[PLAN.md §12](PLAN.md#12-open-questions) lists the questions that remain, each
with the default it assumes. [PLAN.md §2](PLAN.md#2-decisions) lists what is
decided.

---

## 12. Next steps

[PLAN.md](PLAN.md) turns this research into an architecture, phases and tasks.
[AGENT_PROMPT.md](AGENT_PROMPT.md) tells a coding agent how to work through
them.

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
- CPython JIT removal — https://lwn.net/Articles/1102102/
- CPython 3.14 GC change — https://github.com/python/cpython/blob/main/Doc/whatsnew/3.14.rst
- Cinder / Static Python — https://github.com/facebookincubator/cinder;
  Lu et al., "Gradual Soundness: Lessons from Static Python",
  https://arxiv.org/abs/2206.13831
- CinderX JIT internals — https://facebookincubator.github.io/cinderx/jit
- Unladen Swallow — https://peps.python.org/pep-3146/ and
  http://qinsb.blogspot.com/2011/03/unladen-swallow-retrospective.html
- Pyston — https://github.com/pyston/pyston
- HPy — https://hpyproject.org/
- Mojo — https://www.modular.com/mojo

Code generation:
- zjit — https://github.com/pyrlyn/zjit (`docs/OPTIMIZER.md`,
  `docs/LIMITATIONS.md`, `src/core/ir.zig`)
- zrust's use of zjit — https://github.com/pyrlyn/zrust/blob/main/docs/ZJIT.md
- LLVM ORC — https://llvm.org/docs/ORCv2.html
- LLVM stack maps and patch points — https://llvm.org/docs/StackMaps.html
- LLVM statepoints — https://llvm.org/docs/Statepoints.html

Memory management:
- zgc — https://github.com/pyrlyn/zgc (`zgc.h`, `docs/architecture.md`)
- zkotlin ARC mode — https://github.com/pyrlyn/zkotlin/blob/main/compiler/docs/arc.md
- Reinking et al., "Perceus: Garbage Free Reference Counting with Reuse",
  PLDI 2021.
- Python data model, object lifetime —
  https://docs.python.org/3/reference/datamodel.html
- Bacon & Rajan, "Concurrent Cycle Collection in Reference Counted
  Systems", ECOOP 2001.
- Choi, Shull, Torrellas, "Biased Reference Counting", PACT 2018.
- Chambers, Ungar, Lee, "An Efficient Implementation of SELF", OOPSLA 1989
  (maps / hidden classes); PyPy blog, "Efficiently Implementing Python
  Objects with Maps", 2010.

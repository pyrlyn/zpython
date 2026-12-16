# ZPython: research on compiling Python to native code

Date: 2026-12-17. Status: research, no compiler code yet. Items marked **(owner)** need a decision from the project
owner; they are collected in [section 12](#12-open-questions).

**Names.** In this document ZJIT is [pyrlyn/zjit](https://github.com/pyrlyn/zjit), the code generator that
[pyrlyn/zrust](https://github.com/pyrlyn/zrust) uses for unoptimized builds, and ZGC is
[pyrlyn/zgc](https://github.com/pyrlyn/zgc). Neither is related to Ruby's ZJIT or to the ZGC of the JVM.

**Evidence.** Claims carry one of three marks. *Measured*: run for this document, code in [`spikes/`](../spikes).
*Source*: read in the linked document or repository. *Judgment*: a conclusion that nothing here proves.

## 1. Summary

1. **The project is feasible if it keeps Python's semantics and specializes behind guards.** Compilers that get C-like
   speed do it by changing the language: Codon has 64-bit integers and no run-time class changes. Compilers that keep
   the language, such as Nuitka, run on `libpython`. The gap between them is the opportunity.
2. **Both modes should share everything down to one mid-level IR (ZPIR).** AOT lowers it through LLVM. JIT lowers it
   through zjit first and recompiles hot functions through LLVM ORC. Guards, reference counts and error edges are
   explicit in ZPIR, so neither backend has to know Python.
3. **The JIT needs both backends.** On the same IR, zjit compiled a small function in 0.8 µs and LLVM at `-O2` in
   1,130 to 1,220 µs. LLVM cannot be the first tier of a Python JIT, and zjit does not speculate.
4. **"GC or ARC" is mostly a link-time choice, because every zgc collector is reference counting.** The `rc` collector
   is ARC, and leaks cycles. `perceus` runs on the same generated code and collects cycles. Only `epoch` needs
   different code.
5. **Use error returns, not stack unwinding, for exceptions.** A raise caught one frame up cost 7.8 µs with unwinding
   and 5 ns with a checked return. There was no measurable difference when nothing was raised.
6. **Exact integers are affordable.** Overflow-checked `i64` cost 23 to 29% over wrapping arithmetic and was still 15
   to 48 times faster than CPython on two small kernels. ZPython does not need Codon's 64-bit `int`.
7. **Annotations cannot be the main source of types.** 3.9% of the functions in CPython's own library are fully
   annotated. Inference and run-time feedback have to carry most programs.
8. **The largest cost is the runtime and library, not code generation.** Twenty common modules pull in 48 C modules
   that ZPython must replace.

**Recommendation:** start with AOT through LLVM on a small subset, with `perceus` and `rc` both wired in from the first
heap object. Add the zjit tier next and the LLVM tier of the JIT last. Section 11 gives the order and the points at
which to stop.

## 2. What "native Python" can mean

| Level | Meaning | Example | Cost |
|---|---|---|---|
| A. Python-like language | Python syntax, static semantics | Codon, SPy | Existing programs need changes |
| B. Typed subset inside CPython | Annotated modules become C extensions | mypyc, Cython | Needs CPython at run time |
| C. Full language on `libpython` | Control flow is compiled, operations call CPython | Nuitka | Speed is bounded by CPython's object model |
| D. Full language, own runtime | Same source and results, no CPython | PyPy (JIT), Pylir (AOT, unfinished) | Runtime and library must be rebuilt |

**Recommendation: level D, reached in stages (owner).** Each stage accepts fewer programs than CPython but never gives
a different answer. This is the "refuse, never approximate" rule of zrust's backend
([source](https://github.com/pyrlyn/zrust/blob/main/docs/ZJIT.md)). A construct that is not supported is a compile
error that names it.

## 3. Prior art

| Project | Approach | What ZPython should take from it |
|---|---|---|
| [Codon](https://docs.exaloop.io/language/overview/) | AOT and JIT through LLVM, whole-program type inference, Apache-2.0 | Specializing unannotated functions per argument type works. Its documented differences are what to avoid: 64-bit `int`, tuple length fixed at compile time, no run-time changes to a class. It claims [10 to 100 times](https://github.com/exaloop/codon) over CPython and says it is not a drop-in replacement |
| [mypyc](https://mypyc.readthedocs.io/en/latest/introduction.html) | Annotated modules to C extensions | Reports 1.5 to 5 times on existing annotated code and 5 to 10 times on tuned code. Keeps exact `int` with a [tagged pointer](https://mypyc.readthedocs.io/en/latest/int_operations.html). Checks annotations [at run time](https://mypyc.readthedocs.io/en/latest/differences_from_python.html) |
| [Nuitka](https://github.com/Nuitka/Nuitka) | Full language to C, uses `libpython` | Full compatibility is possible AOT when CPython stays underneath |
| [Pylir](https://github.com/zero9178/Pylir) | Own runtime, MLIR and LLVM, aims at conformance | The closest design to this one. It parses Python 3.9 and calls itself very much a work in progress. Shows how long the runtime takes |
| [SPy](https://github.com/spylang/spy) | Static variant of Python, interpreter and compiler | A separate, explicitly different language is the honest form of level A |
| [PyPy](https://pypy.org/performance.html) | Tracing JIT, own object model | Its own documentation warns about long warm-up and about C extensions. [`cpyext`](https://pypy.org/posts/2018/09/inside-cpyext-why-emulating-cpython-c-8083064623681286567.html) explains why emulating the C API is slow |
| [CinderX](https://github.com/facebookincubator/cinderx) | Method JIT as a CPython extension, plus Static Python | A method JIT for Python runs in production at Meta. [Static Python](https://arxiv.org/abs/2206.13831) raised Instagram's requests per second by 3.7% at maximum load |
| [Unladen Swallow](https://qinsb.blogspot.com/2011/03/unladen-swallow-retrospective.html) | LLVM JIT for CPython, abandoned | See below |

### 3.1 Two warnings

**Unladen Swallow used LLVM as its JIT.** The retrospective says LLVM is designed as a static compiler, that its code
generation is good but expensive, and that the important Python optimizations need knowledge of earlier executions,
which LLVM did not help with. It also lacked back-patching for guard exits. This design answers each point: zjit for
the first tier, specialization done in ZPIR before LLVM sees the code, and guard exits that are ordinary calls.

**CPython is dropping its own JIT.** [PEP 836](https://peps.python.org/pep-0836/), the proposal to make it a supported
feature, was withdrawn on 2026-10-19. [LWN reports](https://lwn.net/Articles/1102137/) that the code will likely be
removed from the main branch early in the 3.16 cycle. Python 3.15 still ships it as an experiment, with a
[documented gain](https://docs.python.org/3/whatsnew/3.15.html) of 11 to 12% on AArch64 macOS. Two lessons follow:

- A JIT that keeps CPython's object model gains little. The gain has to come from unboxed values and removed counts.
- According to LWN's account, support for debuggers, profilers and the way performance is judged counted against it.
  They belong in the plan from the start.

## 4. What makes Python hard to compile

| Feature | Why it is hard | Plan |
|---|---|---|
| Unbounded `int` | Every `+` may leave the machine word | Checked `i64` or a tagged word, with a cold path to big integers (section 6) |
| Any name can be rebound | `len` or a module's function may change at any time | One version word per namespace. Code compiled on an assumption checks it, or is invalidated (JIT) |
| Operators are method calls | `a + b` may call `__add__` or `__radd__` | Specialize on the exact types seen, with a generic path behind a guard |
| Attributes live in a dictionary | `obj.x` is a hash lookup | Shapes (hidden classes) with inline caches. `__slots__` and inferred classes get fixed offsets |
| Classes are mutable objects | Methods, bases and `__class__` can change | A version per class, bumped on change |
| Frames are visible | `sys._getframe`, `locals()`, tracebacks | Build frame objects on demand from side tables |
| Generators and `async` | A function suspends in the middle | Rewrite to state machines in ZPIR. It needs no second stack and works in both backends |
| `eval`, `exec`, dynamic import | New code at run time | Needs a compiler in the process (section 4.2) |

### 4.1 How dynamic is real code?

*Measured* on the library of CPython 3.14.11, 571 modules without tests
([`stdlib-survey`](../spikes/stdlib-survey/survey.py)):

| Construct | Modules using it |
|---|---|
| `globals()`, `locals()` or `vars()` | 40 (7.0%) |
| `__del__` | 35 (6.1%) |
| `setattr` or `delattr` with a computed name | 34 (6.0%) |
| `eval` or `exec` | 29 (5.1%) |
| `__getattr__` or `__getattribute__` | 26 (4.6%) |
| `sys._getframe` | 19 (3.3%) |
| `__import__` | 19 (3.3%) |
| Explicit metaclass | 14 (2.5%) |

Each construct is rare, so most code can be specialized. They sit in central places, though: `collections.namedtuple`
calls `eval` and `dataclasses` calls `exec`. A compiler that only refuses them cannot run ordinary programs. The count
is syntactic, so it misses indirect uses and says nothing about third-party packages.

### 4.2 `eval` and `exec` in an AOT binary

1. **Replace known uses.** Library overlays generate `namedtuple` and `dataclass` methods natively. No compiler is
   needed in the binary.
2. **Link the JIT in when asked**, for example `--eval=jit`. The binary then carries the frontend and zjit.
3. **Otherwise raise a clear error** at the call, and warn at compile time.

Option 2 needs a parser inside the process, which decides the frontend question in section 5.1.

## 5. Proposed architecture

```
            Python source
                 │
        ┌────────▼─────────┐
        │ Frontend          │  AST + symbol tables (pinned Python version)
        └────────┬─────────┘
        ┌────────▼─────────┐
        │ ZPIR, generic     │  Python-level operations, evaluation order fixed
        │  inference        │  types from flow, stubs, annotations, feedback
        │  specialization   │  unboxed values, guards, generic fallbacks
        │  ownership pass   │  explicit retain/release, then removal
        └───┬──────────┬───┘
   AOT      │          │      JIT
 ┌──────────▼──┐   ┌───▼──────────────┐
 │ LLVM -O2    │   │ Tier 1: zjit      │ all code, records types seen
 │ object file │   │ Tier 2: LLVM ORC  │ hot code, background thread
 └──────┬──────┘   └───┬──────────────┘
        └──────┬───────┘
      ┌────────▼────────────────────────┐
      │ Runtime (Zig): objects, dict,    │
      │ str, int, exceptions, imports    │
      ├─────────────────────────────────┤
      │ zgc: rc │ perceus │ epoch        │
      └─────────────────────────────────┘
```

Compiler and runtime are written in Zig 0.17.1 with LLVM 22, as in zrust and zgo.

### 5.1 Frontend

| Option | For | Against |
|---|---|---|
| **CPython's `ast` and `symtable` in a helper process** | Exact grammar and scoping at once | Needs CPython at build time. Cannot serve `eval` in a binary |
| CPython bytecode | Evaluation order already decided | Changes every release, loses structure, stack machine |
| Parser written in Zig | Self-contained, works at run time | Work before the first result |

**Recommendation:** start with the helper process, as zgo does with `go/types` and zrust with rustc. Write the Zig
parser once ZPIR is stable, and test it by comparing its tree with CPython's on the whole library. The binary that
supports `eval` waits for that parser.

### 5.2 ZPIR

ZPIR must hold what is specific to Python, so that the backends stay simple:

- **Representation of every value:** `i64`, `f64`, `bool`, tagged word, or object pointer with a known or unknown type.
- **Guards:** a condition, and an exit that lists the values needed to continue in generic code.
- **Ownership:** owned or borrowed references, with explicit `retain` and `release`.
- **Error edges:** every operation that can raise names the block that handles it.

A verifier checks types, ownership and error edges after every pass.

**Why not use zjit's IR for both?** zjit can already emit LLVM IR from its own IR, but that path accepts only `i64`
values and direct calls to absolute addresses. It rejects floats, indirect calls and symbols
([source](https://github.com/pyrlyn/zjit/blob/main/src/core/llvm_ir_emit.zig)). It is also too low-level to remove
reference counts or guards. zrust lowers one IR of its own to both backends, and ZPython should do the same.

### 5.3 Types

In order of trust:

1. **Inference** over the closed module graph. Facts need no check.
2. **Run-time feedback** (JIT), or a recorded profile (AOT). Guarded.
3. **Annotations.** Python does not enforce them, so they are guarded at function entry. mypyc raises `TypeError` there.
   **ZPython should fall back to the generic version instead**, because the program is valid Python.

### 5.4 Exceptions

*Measured* ([`exception-cost`](../spikes/exception-cost/exc.cpp)), nanoseconds per call, one counted reference per frame:

| Frames between raise and handler | Raise, unwinding | Raise, error return | No raise, unwinding | No raise, error return |
|---|---|---|---|---|
| 1 | 7,852 | 5.4 | 4.5 | 5.3 |
| 5 | 16,119 | 6.6 | 6.7 | 6.9 |
| 20 | 47,697 | 19.2 | 18.5 | 18.9 |

Python raises in normal operation: `StopIteration`, `KeyError`, `AttributeError` in `hasattr`. **Use error returns**: a
reserved result value, with the exception in thread state. It also avoids landing pads in both backends. zjit
does not allow a register to be live into a landing pad, which forces values into memory.

## 6. Value representation

*Measured* ([`value-cost`](../spikes/value-cost)), median milliseconds, smaller is better. `fib` is `fib(35)`. `loop`
adds `i * i % 7` ten million times.

| Version | `fib` | vs CPython 3.14 | `loop` | vs CPython 3.14 |
|---|---|---|---|---|
| CPython 3.14.11 | 474 | 1 | 373 | 1 |
| CPython 3.15.2 | 479 | 1.0 | 416 | 0.9 |
| CPython 3.15.2, JIT on | 495 | 1.0 | 376 | 1.0 |
| Boxed objects, native code | 65.6 | 7 | 42.3 | 9 |
| Tagged word, type and overflow checks | 31.7 | 15 | 9.8 | 38 |
| `i64`, overflow checks | 32.7 | 15 | 7.8 | 48 |
| `i64`, wrapping (wrong for Python) | 25.4 | 19 | 6.3 | 59 |

**These are upper bounds, not a forecast.** The native versions are written by hand. They skip checks a compiler must
keep, such as whether `fib` was rebound, the recursion limit and pending signals. Real programs spend their time in
dictionaries, strings and attribute access, which these kernels do not touch.

What the numbers support:

- **Unknown types: tagged word.** Small integers of 63 bits sit in the word, everything else is a pointer.
- **Known types: unboxed `i64` or `f64`**, with a cold path to big integers.
- **Not NaN boxing.** Stator uses it because every JavaScript number is a double. It would leave Python fewer integer
  bits and make the most common type the slower one. *Judgment:* the price is that floats of unknown type are
  allocated, which matters for numeric code that cannot be inferred.

## 7. Memory management: GC or ARC

### 7.1 What zgc is

All five zgc collectors use the same C interface ([`zgc.h`](https://github.com/pyrlyn/zgc/blob/main/zgc.h)) and
are built on reference counting. None is a tracing collector.

| Collector | Cycles | Generated code | Use in ZPython |
|---|---|---|---|
| `rc` | Leak | Inline counts | **ARC mode** |
| `perceus` | Collected, program pauses | Same as `rc` | **GC mode, first** |
| `incremental` | Collected in time slices | Same as `rc` | GC mode with shorter pauses |
| `compact` | Collected, minimal | Same as `rc` | Small binaries |
| `epoch` | Collected on a background thread | **Different**: counts of possibly cyclic objects go to a log | GC mode, later |

So `--mm=arc` and `--mm=gc` can share one compiler pipeline, and the choice is which archive to link.

This has a second benefit. Counting needs no map of live pointers on the stack. LLVM marks its stack map intrinsics as
[experimental](https://llvm.org/docs/StackMaps.html), and zjit has none, so a tracing collector would need new work in
both backends.

### 7.2 What a count costs

*Measured* ([`value-cost`](../spikes/value-cost)), ten million objects reached through an array, one retain and one
release each:

| Counting | ms | Extra per object |
|---|---|---|
| None (removed by the compiler) | 3.1 | |
| Plain | 4.5 | 0.15 ns |
| Biased (owner thread fast path, as in [PEP 703](https://peps.python.org/pep-0703/)) | 7.1 | 0.40 ns |
| Atomic, no contention | 14.0 | 1.09 ns |

On a linked list the differences almost vanish (12.2 ms without counts, 12.9 plain, 14.0 atomic), because waiting for
the next pointer dominates. Biased counting even came out faster there, at 8.9 ms. That was repeatable and is
unexplained, so the list numbers should not be used to choose a scheme.

Conclusions: count without atomics while one thread runs Python at a time, and spend effort on removing counts.

### 7.3 ARC and GC compared for Python

| | ARC (`rc`) | GC (`perceus`, later `epoch`) |
|---|---|---|
| Objects without cycles | Freed at once, as in CPython | `perceus`: the same. `epoch`: the same for types that cannot form cycles, later for the rest |
| Cycles | **Leak** | Collected |
| `with`-less `open(p).read()` | File closed at once | Same with `perceus`, delayed with `epoch` |
| Pauses | Only when a large structure is released | Also cycle collection |
| Fits | Short programs, command-line tools | Servers and unmodified code |

Python does not promise when an object is destroyed: the
[reference](https://docs.python.org/3/reference/datamodel.html) allows an implementation to postpone collection or omit
it altogether. Both modes are therefore valid Python, but programs rely on what CPython does.

**Cycles are normal in Python.** A caught exception refers to its traceback, which refers to the frame, which may refer
to the exception. Classes refer to themselves through `__mro__`. ARC mode therefore needs:

- cycles in the runtime's own objects broken by design;
- a leak report with allocation sites, as zgo plans with `-cycles=detect`;
- documentation that points to `weakref`.

**Recommendation (owner): default to `--mm=gc` with `perceus`.** It keeps CPython's prompt destruction and also
collects cycles.

### 7.4 What zgc lacks for Python

| Need | Today | Change |
|---|---|---|
| `__del__` and weak reference callbacks on objects in a garbage cycle | No hook. `zgc.h` has no notion of a finalizer | A callback before a cycle is freed, then a second check, since `__del__` may bring an object back ([PEP 442](https://peps.python.org/pep-0442/)) |
| Immortal objects (`None`, small integers, constants) | Not in the interface | Generated code can skip them. The collector must leave them alone as well |
| `gc.get_objects`, `gc.get_referrers` | No way to list objects | A heap walk, or document as unsupported |
| Several threads running Python | One mutator. Collector state is global | Keep one running thread at first (section 9) |
| Skipping objects that cannot form cycles | Flag per class | Works for `int`, `str`, `bytes`. Most containers and instances can form cycles, so expect less benefit than in Kotlin |

The first row blocks correct `--mm=gc` and belongs upstream in zgc.

## 8. The JIT

### 8.1 Compile time

*Measured* with zjit's own benchmark (`zig build bench-lljit`, zjit 6ace677, LLVM 22.1.8 with `default<O2>`), the same
IR through both backends:

| Function | zjit compile | LLVM compile | Ratio | zjit code, per call | LLVM code, per call |
|---|---|---|---|---|---|
| `fib` | 0.8 µs | 1,159 µs | about 1,400 | 7 ns | 7 ns |
| 200 operations | 9.0 µs | 7,244 µs | about 800 | 44 ns | 36 ns |
| 2,000 operations | 83 µs | 52,536 µs | about 630 | 690 ns | 611 ns |
| 20,000 operations | 813 µs | 538,367 µs | about 660 | 7,166 ns | 6,265 ns |

For the 2,000-operation function, LLVM's code saves 79 ns per call and takes 52 ms to compile. It pays off after about
660,000 calls. This is integer code with no guards, so it shows the worst case for LLVM. Its advantage should grow where
inlining and loop optimizations apply. LLVM at `-O0` was not measured. The
[TPDE paper](https://arxiv.org/abs/2505.22610) reports compiling 8 to 24 times faster than `-O0`, so `-O0` is not a fast tier
either.

### 8.2 Tiers

**Tier 1, zjit.** Every function is compiled on its first call. There is no interpreter: at these speeds compiling is
cheap even for code that runs once, and one fewer implementation of Python has to be correct. Operations go through
inline caches, which are data words that the code reads, so no machine code is patched. The caches double as the type
record for tier 2.

**Tier 2, LLVM ORC.** Functions that stay hot are specialized in ZPIR from the recorded types, then compiled at `-O2` on
a background thread.

**Going back.** When a guard fails, optimized code must continue in tier 1. The guard's cold block passes the live
values to a runtime function, which enters a tier 1 version at that point. This is ordinary code for both backends and
needs no stack maps. Its cost is code size, because every guard lists its live values.

**Long loops.** A function called once may loop for minutes. Tier 1 counts loop iterations and can enter an optimized
version at the loop header, using the same mechanism in the other direction.

### 8.3 What zjit lacks

Read in zjit 0.4.0 at commit 6ace677:

| Gap | Effect on Python | Suggested change |
|---|---|---|
| No overflow-checked `add`, `sub`, `mul` | Every integer operation needs one. zrust builds checks from several instructions | **First priority:** an operation that branches on overflow |
| No deoptimization, and code is replaced only at calls | No speculation in its engine | ZPython owns the tiers and uses zjit only to generate code |
| `JitPool` is not thread-safe and does not reuse holes | Background compilation, long-running servers | A lock and freeing by epoch |
| No atomic operations | Free threading | Call helpers, as zrust does |
| Typed signatures unsupported on Windows x86-64 | Floats on Windows | Leave Windows out of the first targets |

## 9. Threads

CPython's default build runs one thread at a time. Its free-threaded build costs
[about 1% on macOS AArch64 to 8% on x86-64 Linux](https://docs.python.org/3/howto/free-threading-python.html).

**Recommendation:** one running thread at first, with the lock released around blocking calls. This matches CPython's
default, allows plain counts and fits zgc's single mutator. Free threading would need biased counts, a lock per object
and a different zgc contract, so it is a separate project. Nothing in ZPIR should assume that it will never happen.

## 10. Library and C extensions

### 10.1 Standard library

*Measured*: importing twenty common modules (among them `json`, `re`, `asyncio`, `ssl` and `sqlite3`) loads 48 native
modules of CPython. The plan follows zgo: compile the library's Python source, and overlay only what depends on
CPython.

- **First:** `builtins`, `sys`, `_io`, `posix`, `time`, `math`, `_collections`, `_functools`, `itertools`, `_operator`,
  `_weakref`, `_thread`, `_sre`, `_struct`.
- **Try the pure Python version where the library has one**, for example `datetime`, `decimal`, `heapq`, `json`. Compiled,
  it may be fast enough. This is untested.
- **Wrap C libraries:** OpenSSL, SQLite, zlib.

CPython's source carries its own [license](https://docs.python.org/3/license.html), and derived files must keep its
notices.

### 10.2 C extensions

NumPy and much of PyPI depend on CPython's C API. Options:

1. **Match CPython's object layout.** Not possible with zgc as it is. Both put a 32-bit count in the low half of the
   first word and the type in the second, but CPython 3.14 uses the upper half for overflow and flags, where zgc keeps
   its color and buffer bits.
2. **Emulate the API with proxy objects**, as PyPy does. Works, and is slow at the boundary.
3. **Support only the new stable interface.** [PEP 803](https://peps.python.org/pep-0803/) (final) adds `abi3t` in
   Python 3.15 and makes `PyObject` opaque. An extension built for it cannot read object fields directly.
   *Judgment:* this is the first stable interface that a different object layout could implement without proxies. The
   PEP does not promise that, and adoption by major packages was not checked.

**Recommendation (owner):** no C extensions in the first release. Then test option 3 with one real package. Until then,
ZPython is for programs that use Python and its standard library.

## 11. Order of work

Sizes are relative (S < M < L < XL).

| # | Step | Done when | Size |
|---|---|---|---|
| 0 | Build, CI, pinned tools, differential test runner against CPython | One program runs under both and is compared | S |
| 1 | Frontend helper, ZPIR with verifier and printer | The whole library converts to ZPIR and verifies | M |
| 2 | AOT core: `int`, `float`, `bool`, `str`, functions, control flow, exceptions | `fib` and `loop` give exact results, including past 64 bits | L |
| 3 | Objects: `list`, `dict`, `tuple`, classes, closures, with `rc` and `perceus` | Tests leak nothing under `perceus`, and only marked cycles under `rc` | XL |
| 4 | Specialization and removal of counts | **Gate 1** | L |
| 5 | JIT tier 1 on zjit | Same tests pass, start-up no slower than CPython's | L |
| 6 | Generators, `async`, imports, library overlays | `json`, `re`, `dataclasses`, `argparse` pass CPython's tests, with listed exceptions | XL |
| 7 | JIT tier 2 on LLVM ORC, with guards and fallback | **Gate 2** | XL |
| 8 | Finalizers in cycles, weak references, `epoch` | Finalizer and `weakref` tests pass | L |
| 9 | Parser in Zig, `eval`, `exec` | Tree equals CPython's on the whole library | L |

**Gate 1.** On unannotated programs that use classes, dictionaries and strings, AOT must be at least 2 times faster than
CPython. If it is not, the design has no advantage over Nuitka, and the work should stop for a review.

**Gate 2.** Tier 2 must beat tier 1 by at least 1.5 times on long-running programs. If it does not, ship the JIT with
zjit alone. The thresholds are proposals **(owner)**.

### 11.1 Testing

- **CPython is the reference.** Every test compares output, exit status and exception type with the pinned CPython.
- **CPython's own tests**, with a checked-in list of expected failures that may only shrink.
- **All modes agree.** Each program runs as AOT, tier 1 and tier 2, with both memory modes. A stress mode makes every
  guard fail, so the fallback paths run.
- **Performance** is judged with the `pyperformance` programs, not with the kernels in this document.

### 11.2 Main risks

| Risk | Answer |
|---|---|
| The runtime and library take far longer than the compiler | Compile the library's own source, and add modules in order of use |
| Real programs gain much less than small kernels | Gate 1 comes before the JIT |
| Many guards and fallbacks produce large code | Measure size at step 4. Share generic versions |
| Subtle differences from CPython | Refuse instead of approximating. Compare every mode |
| Without C extensions few people can use it | Say so plainly. Test `abi3t` after the first release |
| zjit and zgc change under the project | Pin exact commits, as zrust does |

## 12. Open questions

The default is what this document assumes until the owner decides.

1. **Scope:** full Python in stages, or a declared static subset? *Default: full Python, refusing what is missing.*
2. **Default memory mode:** *GC with `perceus`. ARC through `--mm=arc`.*
3. **Python version:** 3.14 or 3.15? *Default: 3.15, the newest release and the first with `abi3t`.*
4. **C extensions:** *none in the first release.*
5. **First mode:** AOT or JIT? *Default: AOT. It is easier to test and needs no fallback machinery.*
6. **Upstream changes:** may this project propose overflow operations to zjit and a finalizer hook to zgc? *Default:
   yes, as separate pull requests.*
7. **First targets:** *macOS arm64 and Linux x86-64.*
8. **Name:** "Python" is a PSF trademark. The [policy](https://www.python.org/psf/trademarks/) addresses its use in product
   names, and commercial use needs permission. *Default: keep the name, and state that the project is independent.*

## 13. Limits of this research

- All timings come from one Apple M3 Max with macOS 27.0.1 that was running other work (load average 7 to 22). Repeated
  medians mostly agreed within a few percent. Nothing was measured on x86-64 or Linux.
- The kernels are small and hand-written. No part of ZPython exists yet. In `loop`, the tagged and boxed versions compute
  Python's floor modulo and the `i64` versions a plain remainder, so part of that gap is not the tag.
- Codon, mypyc, Nuitka, PyPy and CinderX were not run. Their speeds are their own claims.
- The exception test uses Apple's C++ runtime. Unwinding on Linux will have different costs.
- zjit and zgc were judged by their documentation and source at the commits named here. Both change quickly: zjit is at
  0.4.0 (6ace677) and zgc at 0.1.0 (2506484). zgc describes its Zig port as not performance-ready.

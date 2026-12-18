---
title: "Code generation backends: LLVM AOT, LLVM JIT and ZJIT"
aliases:
  - Backends
tags:
  - zpython
  - research
---

# Code generation backends: LLVM AOT, LLVM JIT and ZJIT

Status: research, 2026-12-17. It covers how zpython should turn typed and untyped Python into machine code.
The owner has since decided the questions it raised; [section 8](#8-what-the-owner-decided) lists the answers, and
`PLAN.md` ([pull request 2](https://github.com/pyrlyn/zpython/pull/2)) is the current design. Where the two
differ, the plan wins. Language scope, object model and standard library are the subject of [[RESEARCH]]
([pull request 1](https://github.com/pyrlyn/zpython/pull/1)).

## 1. Summary

**Recommendation**

1. **LLVM ahead of time is the main backend.** It gives the fastest code in every `int` model we would
   ship, and its output needs no compiler at run time.
2. **ZJIT is the second backend, for `zpython run` and unoptimized builds.** It compiles 10 to 17 times
   faster than LLVM's JIT, and its optimized code is 1.2 to 1.8 times slower than LLVM's.
   It needs the changes in [section 6](#6-what-zjit-is-missing) before it can run real Python code.
3. **LLVM's JIT (LLJIT) comes last.** It produces the same code as AOT, so it only pays as a
   top tier for long-running programs whose types are known only at run time. The owner decided to build it,
   after the ZJIT tier.
4. **Type knowledge matters more than the backend.** Python compiled by LLVM to plain C API calls ran at
   0.8 times the speed of CPython 3.14. The same kernels with known types ran 16 to 18 times faster than
   CPython on LLVM, and 9 to 15 times faster on optimized ZJIT. Annotations are where zpython gets that
   knowledge.
5. **Keep exact Python integers.** A tagged `int` costs about 9% over a wrapping `i64` on LLVM. There is
   no reason to give up `2**70`.

The first step should be one typed IR with two emitters, LLVM and ZJIT, tested against each other and
against CPython.

### What "ZJIT" means here

ZJIT is [pyrlyn/zjit](https://github.com/pyrlyn/zjit), a code generator library in Zig. It has its own
repository. [pyrlyn/zrust](https://github.com/pyrlyn/zrust) uses it as a pinned Zig package to compile
unoptimized builds without LLVM, and does not contain its source. It is unrelated to
[Ruby's ZJIT](https://docs.ruby-lang.org/en/master/jit/zjit_md.html), a method JIT inside CRuby.

## 2. The three backends

| | LLVM AOT | LLVM JIT (ORC LLJIT) | ZJIT |
|---|---|---|---|
| When code is generated | build | run | run, or build (object files) |
| Optimizer | full `-O2` | the same | SSA, SCCP, GVN, LICM, inlining, rotation, 128-bit vectorizer |
| What the user's machine needs | nothing | libLLVM (162 MiB shared library from Homebrew) | about 1 MB or less in the binary |
| Targets | all of LLVM's | most of LLVM's | x86-64 and AArch64; integers only on x86 and RV64 |
| Run-time types | only with a profile from an earlier run | yes | yes |
| Executable memory | not needed | needed | needed |
| Exceptions | all forms | all forms | landing pads in object code only |
| Deoptimization, OSR | not applicable | stack maps and patch points; the rest is ours to write | none |

The libLLVM size comes from
[zjit's LLJIT report](https://github.com/pyrlyn/zjit/blob/main/docs/perf/2026-12-lljit-vs-native.md);
a static link with only the needed parts would be smaller and was not measured. The ZJIT figure is the
size of its benchmark binary in the same report (790,504 bytes).

A JIT also limits where programs can run. A hardened macOS app needs the `allow-jit` entitlement, and
iOS does not permit it for ordinary apps. AOT has to stay complete on its own.

## 3. Experiment

[`spikes/backends`](../spikes/backends) compiles four annotated Python functions through one small
frontend (Python's `ast`) into LLVM IR and into ZJIT IR. The kernels are recursive `fib(30)`, `collatz`,
a double loop of `gcd`, and `mandel` (floats). CPython runs the same file.

The variable is what `int` means:

| Model | Representation | On overflow |
|---|---|---|
| raw | `i64` | wraps silently; this is not Python |
| checked | `i64` with an overflow test | leaves the function, like a speculative guard |
| tagged | value shifted left by one; low bit set means a bigint pointer | calls a helper and continues |
| boxed | every `int` and `float` is a `PyObject*` | exact; each operation calls the CPython C API |

mypyc uses the [tagged layout](https://github.com/python/mypy/blob/master/mypyc/doc/dev-intro.md).
Codon's `int` [is a 64-bit integer](https://docs.exaloop.io/language/overview/).

Setup: Apple M3 Max, macOS 27, Zig 0.17.1, LLVM 23.1.5, zjit `6ace677`, CPython 3.14.7 and 3.15.2.
Each number is the median of 5 alternating rounds. The machine was busy (load average 7 to 16), so
differences of a few percent mean nothing. Minimum and maximum are in
[`results.json`](../spikes/backends/results.json). All configurations returned CPython's results.

### 3.1 Speed of the generated code

Milliseconds, lower is better. The last column is the geometric mean speedup over CPython 3.14.

| Configuration | fib | collatz | gcdsum | mandel | vs 3.14 |
|---|--:|--:|--:|--:|--:|
| CPython 3.14 | 59.57 | 460.59 | 63.40 | 59.49 | 1.0x |
| CPython 3.15 | 44.40 | 475.01 | 60.90 | 47.74 | 1.1x |
| CPython 3.15, JIT on | 41.79 | 218.67 | 42.77 | 22.64 | 1.8x |
| **LLVM AOT** boxed | 59.22 | 564.71 | 81.03 | 101.11 | **0.8x** |
| LLVM AOT raw | 2.36 | 24.37 | 9.45 | 1.81 | 18.0x |
| LLVM AOT checked | 3.33 | 21.36 | 9.14 | 1.85 | 17.1x |
| **LLVM AOT tagged** | 2.84 | 25.94 | 10.10 | 1.87 | **16.5x** |
| LLJIT O2 raw | 2.32 | 24.43 | 9.33 | 1.81 | 18.1x |
| LLJIT O2 checked | 3.42 | 21.39 | 9.19 | 1.77 | 17.2x |
| LLJIT O2 tagged | 2.92 | 25.69 | 9.84 | 1.79 | 16.7x |
| LLJIT O0 raw | 3.28 | 52.13 | 13.06 | 4.62 | 10.0x |
| LLJIT O0 checked | 4.52 | 59.68 | 16.55 | 4.70 | 8.4x |
| LLJIT O0 tagged | 7.65 | 108.02 | 25.88 | 5.14 | 5.5x |
| ZJIT o2 raw | 3.20 | 31.27 | 10.51 | 1.99 | 14.9x |
| ZJIT o2 checked | 5.07 | 31.41 | 11.16 | 1.93 | 13.2x |
| **ZJIT o2 tagged** | 6.01 | 41.14 | 11.90 | 4.32 | **9.5x** |
| ZJIT o0 raw | 3.45 | 46.55 | 10.71 | 2.52 | 12.4x |
| ZJIT o0 checked | 3.30 | 47.07 | 11.20 | 2.49 | 12.4x |
| ZJIT o0 tagged | 6.43 | 59.73 | 13.30 | 4.53 | 8.2x |

### 3.2 Cost of compiling

Microseconds to compile one module of five small functions in a running process, median. It excludes
parsing the IR text, which a real compiler would not do.

| Model | LLJIT O2 | LLJIT O0 | ZJIT o2 | ZJIT o0 |
|---|--:|--:|--:|--:|
| raw | 6,478 | 836 | 433 | 70 |
| checked | 7,176 | 989 | 689 | 82 |
| tagged | 10,672 | 1,384 | 626 | 118 |
| Peak memory of the process, one compile | 43 MB | 28–29 MB | 3–4 MB | 2 MB |

Ahead of time, `clang -O2 -c` took 57 to 62 ms per module and linking 111 to 116 ms, including process
start.

### 3.3 What overflow does

`grow(70)` doubles 1 seventy times and returns the result modulo 1000003.

| CPython | raw | checked | tagged | boxed |
|---|---|---|---|---|
| 443902 | **0, no error** | guard fires | asks for a bigint | 443902 |

### 3.4 What the results say

- **Removing the interpreter loop is not enough.** The boxed model has no interpreter, no bytecode and
  direct calls between functions, yet it loses to CPython. CPython's specializing interpreter has fast
  paths for small integers and floats that a generic `PyNumber_Add` call lacks. A generic tier in
  zpython needs inline fast paths, or untyped code will get slower when compiled.
- **Exact integers are cheap with LLVM.** Tagged costs 9% over raw. Checked costs 5%.
- **LLJIT and AOT produce equally fast code,** as expected from one optimizer.
- **ZJIT's tagged code has the largest gap,** 1.8 times behind LLVM, against 1.2 for raw. `mandel` shows
  it best: 4.32 ms tagged, 1.93 ms checked. The likely cause is in the register allocator
  ([section 6](#6-what-zjit-is-missing)).
- **ZJIT o0 beats LLJIT O0 both ways:** about 12 times faster to compile and 1.2 to 1.5 times faster to
  run. LLVM at O0 has no role as a baseline tier here.
- **ZJIT's optimizer does not always help.** In `fib` checked, o2 is slower than o0 (5.07 against
  3.30 ms). We did not look for the cause.

### 3.5 Limits

Four scalar kernels are not a Python workload. The spike has no strings, lists, attributes, allocation,
reference counts or exceptions, and those dominate most programs. Treat the 16x as a ceiling for typed
arithmetic, not as a forecast. The boxed model calls the generic C API with no fast paths; Nuitka and
Cython do better than that on some operations. x86-64 and Linux were not measured.

## 4. Evidence from other projects

| Project | Relevant point |
|---|---|
| [CinderX](https://facebookincubator.github.io/cinderx/) | Its own numbers for nbody: 2.89 s without JIT, 2.15 s with JIT, 0.23 s with static types and primitives. Types bring more than the JIT. |
| [CPython JIT](https://peps.python.org/pep-0836/) | Copy-and-patch, with LLVM at build time only. 4 to 12% faster than the interpreter on pyperformance. PEP 836, which would have made it a supported feature, was withdrawn in October 2026. |
| [mypyc](https://mypyc.readthedocs.io/en/latest/introduction.html) | AOT on CPython's runtime, with annotations checked at run time. It claims 1.5 to 5 times on existing annotated code. |
| [Codon](https://github.com/exaloop/codon) | LLVM AOT with inferred static types, plus a JIT decorator. It claims 10 to 100 times, with 64-bit integers. Now Apache 2.0. |
| [Ruby's ZJIT](https://docs.ruby-lang.org/en/master/jit/zjit_md.html) | A JIT for a similar language: profile in the interpreter, compile a method, leave through side exits back to the interpreter. |

Both CPython and Ruby have an interpreter to fall back to when a guess is wrong. An ahead-of-time
zpython has none, which shapes the next section.

## 5. Proposed design

```
Python source
   │  frontend: types from annotations and `typing`, checked; inference for locals
   ▼
typed IR ──── explicit: int model, reference counts, error checks, slow paths
   │
   ├── LLVM emitter ── object file ──────── zpython build        (M1)
   ├── ZJIT emitter ── object file ──────── zpython build -O0    (M2)
   │              └── executable memory ─── zpython run          (M2)
   └── LLVM emitter ── LLJIT ────────────── top tier             (last)
```

### 5.1 Types come from annotations

Owner's decision, 2026-12-17: the compiler takes types from annotations, and code that uses them is
compiled to typed machine code. Both spellings count: built-in forms (`int`, `list[int]`, `int | None`)
and the `typing` module (`List[int]`, `Optional[int]`). CPython treats the last pair as equal, and so
should the compiler.

The frontend reads annotations from the syntax tree and resolves names through imports without running
them. Evaluating them with `typing.get_type_hints` is not enough: it fails on names imported under
`if TYPE_CHECKING:`, and CPython does not record annotations of local variables.

| Annotation | Compiled as |
|---|---|
| `int` | tagged word; plain `i64` where the range is proven |
| `float` | `f64` (see below) |
| `bool`, `None` | one bit, nothing |
| `str`, `bytes`, `list[T]`, `dict[K, V]`, a class | pointer of known type, with direct access to its fields and methods where the class allows it |
| `tuple[A, B]` | separate values |
| `Optional[T]`, `T \| None` | pointer that may be null, or a value with a flag |
| `Union[A, B]` | boxed value with a type test before use |
| `TypeVar`, `def f[T]` | one copy of the function per concrete type, up to a limit; boxed beyond it |
| `Final`, `Literal` | constant where the value is known |
| `NewType`, `Annotated[T, ...]`, `type X = ...` | same as the underlying type |
| `Protocol`, `Callable` | boxed value with an indirect call at first |
| `Any`, `object`, no annotation | boxed value |

Locals inside an annotated function need no annotations of their own: their types follow from the
parameters, literals and called functions. The spike's kernels already work this way.

**Annotations must be checked, because CPython does not enforce them.** We confirmed these cases on
CPython 3.14:

- `f("no")` runs when `f` takes `n: int`. A typed function therefore has two entries: typed callers use a
  direct one, and all others go through one that checks the arguments and raises `TypeError`. mypyc does
  the same. A program with wrong annotations that happens to work in CPython will fail in zpython.
- A `list[int]` can receive a `str` through an unannotated reference to the same list. Elements need a
  check when they are read, unless the compiler proves that the list never leaves typed code.
- `int` is accepted where `float` is annotated, and CPython keeps it an `int`. Converting to `f64` at the
  entry is fast, but `print(x)` then shows `3.0` instead of `3`. We recommend converting and documenting
  the difference.
- `bool` is accepted where `int` is annotated. Converting it to an integer turns `True` into `1` when
  printed.

**Code without annotations has two modes** (owner's decision, 2026-12-17):

| Mode | Code without annotations | Suits |
|---|---|---|
| permissive | compiled to boxed values: correct, with no promise of speed | existing programs and third-party packages |
| strict | refused with an error that names the place and the missing annotation | code that must be fast throughout |

Permissive is the default. Strict is chosen with a flag and applies only to the user's own modules (both decided by
the owner); it would reject most existing packages otherwise. Details to settle with the implementation, with the
suggested name `--strict`:

- **What strict requires.** We suggest annotated parameters and results for every function, with locals
  still inferred. An explicit `Any` or `object` is a deliberate choice and should be accepted.
- **What counts as an own module.** Imported packages and the standard library stay permissive. Otherwise one
  unannotated dependency makes the mode unusable. The exact boundary still needs a rule.
- **Same results.** The mode decides only whether code is accepted. A program that compiles in both modes
  must behave the same in both, so they share one typed IR and one set of tests.

Permissive mode should report which functions stay boxed and why, so that users know where an annotation
would help. Both modes need the boxed tier: strict code still meets `Any` and permissive packages.

### 5.2 Rules for all backends

**Put Python semantics in the typed IR, not in a backend.** Overflow handling, reference counts and
error checks must be lowered before the emitters. Then each emitter stays small, and the two can check
each other. In the spike, the ZJIT emitter is a subclass of the LLVM one that overrides 19 short
methods.

**Integers.** Use the tagged word wherever an `int` is stored or passed. Use a plain `i64` where range
analysis proves that a value fits, such as a loop index below a length.

**Slow paths rejoin; they do not deoptimize.** A wrong guess in the middle of a function normally
requires rebuilding the interpreter's frame. With no interpreter, zpython should avoid needing that:

- an integer overflow calls a helper and continues with a tagged result;
- a type guess is checked at function entry or before a loop, and a failure selects the generic version
  of that function or loop, which is compiled too.

This gives up some speed against a fully speculative JIT. It also works the same way in all three
backends and needs no stack maps. Reference counting helps here: without a moving collector, the JIT
does not have to report which registers hold pointers.

**Errors are return values.** Reserve one word as "exception set", as CPython does with `NULL`. A
single-register result works in all three backends today. A value plus a flag would need ZJIT's pair
results, which turn its optimizer off.

**When a top tier pays.** For the checked model, LLJIT O2 costs about 6.5 ms more than ZJIT o2 for this
module and saves about 23% of run time. It breaks even after roughly 28 ms spent in that module's code.
Short scripts never get there; servers do. That is a reason to leave LLJIT until zpython runs servers.

zjit also has an optional LLJIT path of its own
([zjit#124](https://github.com/pyrlyn/zjit/pull/124)), but it takes only integer functions. zpython's own
LLVM emitter, needed for AOT anyway, would be the better input for LLJIT.

## 6. What ZJIT is missing

Read from the source of zjit `6ace677`. Ordered by how much zpython would lose.

| # | Gap | Effect on zpython |
|---|---|---|
| 1 | **The optimizer skips any function that uses "object code" features**: calls by symbol, frame slots, results or parameters other than `i64`, pair results, loads and stores narrower than 64 bits, source positions (`needsObject` in `src/core/ir.zig`) | One byte read from a `str`, or one `float` parameter, leaves the whole function at o0. This blocks useful optimized code. |
| 2 | **Floats never stay in registers across calls.** `v8`–`v15` are not used (`src/aarch64/compiler.zig`), and spill choices ignore loop depth (listed in zjit's roadmap) | A slow-path call that never runs still forces saves in a float loop. This probably explains `mandel` tagged; we did not confirm it in the machine code. |
| 3 | **The tiered engine accepts only `i64` signatures** and never frees old code | Floats must be passed as bits. Long-running programs that recompile grow without limit. |
| 4 | **No overflow result for `add`, `sub`, `mul`, and no high half of a multiply** | `add` and `sub` can be spelled with three extra operations, at little cost in loops. `mul` of two unknown values cannot: the spike sends anything above 32 bits to a helper. |
| 5 | **No integer select or compare-to-value** | Python's `//` and `%` need a sign correction, which has to be built from shifts. |
| 6 | **No deoptimization, OSR or patchable call sites** | Acceptable with the design in section 5. A hot loop in a function called once stays in its first tier. |

Gaps 1, 2 and 4 are ordinary compiler work in a sibling project, and zrust would benefit from the first
two as well. What already works in our favour: W^X memory on Apple silicon, object files for ELF and
Mach-O, DWARF lines, and zrust's in-memory linker as an example of running ZJIT objects directly.

## 7. Suggested steps

The plan has its own order of tasks, which replaces this one: generic code first, typed code on top of it. The steps
remain here for the measurements they ask for.

1. **Annotations, typed IR and LLVM AOT** for functions on `int`, `float`, `bool` and `Optional` of them,
   in both spellings, with real bigints behind the slow paths and checked entries. Done when a set of
   fixtures matches CPython, overflow included, and a wrong argument raises `TypeError`. Until the boxed
   tier exists, only strict mode works.
2. **Annotated objects.** Repeat the experiment with `str`, `list[int]`, `dict[str, int]` and annotated
   classes, with reference counts and element checks. The measurement that matters is how much of the
   16x survives. This is now the largest open risk of the project. Measure the same code without
   annotations too, against CPython 3.15 with its JIT: permissive mode must at least not be slower than
   CPython to be worth using.
3. **ZJIT emitter** for `-O0` and `zpython run`, tested against the LLVM one on the same fixtures. Raise
   gaps 1, 2 and 4 in zjit first.
4. **LLJIT tier**, tuned with numbers from step 2 on long-running programs.

## 8. What the owner decided

Answers of 2026-12-17 to the questions this document raised:

1. **A JIT in the first release?** Yes, with at least the ZJIT tier. AOT is built first and the LLVM tier of the JIT
   last.
2. **Changes to zjit?** Possible, as separate pull requests in zjit, each made only after the owner says yes to it.
   Gaps 1, 2 and 4 in section 6 are the candidates.
3. **A run-time dependency on libLLVM?** Only in JIT mode. Programs built ahead of time do not depend on it.
4. **Code without annotations?** Permissive by default. Strict is a flag, for the user's own modules only.

Still open: what happens when an annotation is wrong. Section 5.1 assumes a `TypeError`, and so does the plan by
default. The alternative is to run the generic version of the function.

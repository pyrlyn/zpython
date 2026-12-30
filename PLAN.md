# zpython: Plan

zpython compiles Python to native code. It has two compilation modes and two memory modes, and one frontend, one intermediate representation and one runtime behind all of them.

| | `--memory=gc` (default) | `--memory=arc` |
|---|---|---|
| **`zpython build`**: ahead of time, through LLVM | standalone executable, cycles collected | standalone executable, cycles leak and can be reported |
| **`zpython run`**: JIT, zjit first and LLVM for hot code | runs in place, cycles collected | runs in place, cycles leak and can be reported |

The reasons behind this design, with sources, are in [RESEARCH.md](RESEARCH.md). First measurements are in [`spikes/`](spikes/README.md), and a comparison of the code generators is in [pull request 4](https://github.com/pyrlyn/zpython/pull/4). Instructions for a coding agent are in [AGENT_PROMPT.md](AGENT_PROMPT.md). Each task has its own file in [`plan/`](plan/).

**Status:** the build, the command line and CI exist (T1). The compiler does not exist yet.

**Names.** `zjit` is [pyrlyn/zjit](https://github.com/pyrlyn/zjit), the code generator that [zrust](https://github.com/pyrlyn/zrust) uses, not Ruby's ZJIT. `zgc` is [pyrlyn/zgc](https://github.com/pyrlyn/zgc), not the Java ZGC.

## Contents

1. [Goals](#1-goals)
2. [Decisions](#2-decisions)
3. [Architecture](#3-architecture)
4. [MIR](#4-mir)
5. [Runtime and values](#5-runtime-and-values)
6. [JIT mode](#6-jit-mode)
7. [AOT mode](#7-aot-mode)
8. [Memory modes](#8-memory-modes)
9. [Testing](#9-testing)
10. [Repository layout](#10-repository-layout)
11. [Risks](#11-risks)
12. [Open questions](#12-open-questions)
13. [Milestones](#13-milestones)
14. [Tasks](#14-tasks)

---

## 1. Goals

- **Real Python.** Run unmodified source of Python 3.15. Typed code gets faster; untyped code still works.
- **Same output everywhere.** All four configurations agree with each other and with CPython, apart from a short list of documented differences.
- **Fast where types are known.** Unboxed numbers, direct attribute access and few reference counts.
- **Fast start.** `zpython run` must not wait for LLVM. An AOT program starts like any native program.
- **Exact integers.** Overflow moves to big integers and never wraps.
- **AOT programs stand alone.** They need neither Python nor libLLVM on the user's machine.

Not goals before the first release: Windows, running C extensions, removing the global runtime lock, GPU code, and a new dialect of Python.

## 2. Decisions

"Owner" marks a decision that is made, as of 2026-12-17. "Default" marks an assumption of this plan that the owner can still change; see [§12](#12-open-questions).

| # | Decision | By |
|---|---|---|
| D1 | Two compilation modes: AOT through LLVM, and a JIT through LLVM IR plus zjit. | Owner |
| D2 | Two memory modes: GC through zgc, or ARC. | Owner |
| D3 | All project files are in English. | Owner |
| D4 | In the JIT, zjit compiles everything fast and LLVM recompiles hot code. Both are fed from one shared IR (MIR); LLVM IR is not translated to zjit. | Owner |
| D5 | The frontend starts from CPython's `ast`: a script run by the pinned CPython parses the source and hands the tree to zpython (T8). A tokenizer and parser in Zig come later (T49), before `eval` (T36) and the first release, because `eval` needs a parser in the process and an installed zpython must not need Python. Until T49, building or running a program needs the pinned CPython on that machine; the programs that `zpython build` makes never do. Changed on 2026-12-23: the Zig parser no longer comes first. | Owner |
| D6 | Full Python with a generic path, not a static subset. | Owner, follows from D14 |
| D7 | Exceptions are error results, not stack unwinding. | Owner |
| D8 | Optimised code leaves through ordinary exit blocks, not LLVM stack maps. | Default, tested by T7 |
| D9 | A small int is tagged in the low bit of a 64-bit word. | Default. T6 confirms it for ints and proposes to store most floats in the word too ([values.md](docs/spikes/values.md)): owner |
| D10 | One global runtime lock at first. | Default |
| D11 | GC mode uses zgc's `perceus`: reference counting plus cycle collection. | Owner |
| D12 | The language version is Python 3.15. Later support for C extensions aims at its `abi3t` stable ABI. | Owner |
| D13 | Types come from annotations, including the `typing` module, and annotated code gets typed code generation. | Owner |
| D14 | Code without annotations has two modes. Permissive, the default, compiles it to generic code. Strict, chosen with a flag, refuses it, and applies only to the user's own modules. | Owner |
| D15 | Order of work: AOT first, then the zjit tier, the LLVM tier last. The first release includes the JIT with at least the zjit tier. | Owner |
| D16 | libLLVM is needed at run time only in JIT mode. Programs built ahead of time do not depend on it. | Owner |
| D17 | Improvements to zjit and zgc are separate pull requests in those repositories, each started only after the owner says yes to it. | Owner |
| D18 | No code is shared with zgo at the start. T3 checks whether a shared LLVM package makes sense. | Owner |
| D19 | Integers are exact: overflow moves to big integers and never wraps. | Owner |
| D20 | Tool versions: Zig 0.17.1 and LLVM 22.1.8, the same as zrust and zgo. | Owner |
| D21 | The name is decided before the first release, because "Python" is a trademark of the Python Software Foundation. | Owner |

## 3. Architecture

```
 source ─► AST ────► scopes ─► MIR ─► ownership, counts, generators
                                │
              ┌─────────────────┴──────────────────┐
              ▼                                    ▼
      zpython build                          zpython run
      types, fewer counts                    tier 1: MIR ─► zjit IR ─► code
      MIR ─► LLVM IR ─► object               tier 2: MIR + feedback ─► LLVM IR ─► ORC
              │                                    │
              └─────────────────┬──────────────────┘
                                ▼
                    runtime library (Zig)
                                │
                     zgc: perceus │ rc
```

Rules that keep four configurations manageable:

- **Meaning lives in MIR and the runtime.** A code generator never decides what Python means. If both generators need the same trick, it belongs in a MIR pass.
- **The memory mode is a link-time choice.** Generated code is the same in both modes.
- **Refuse, never approximate.** Something unsupported is an error that names the construct and its position.
- **The generic path is always there.** Typed code is an addition to it and can be turned off to find a bug.

## 4. MIR

MIR is a typed SSA form with block parameters. T10 specifies it in `docs/mir.md`.

- **Types:** `value` (a tagged Python value), `i64`, `f64`, `bool`, pointers to known object layouts, and small tuples of these.
- **Generic operations** work on `value` and call the runtime: binary operation, compare, get attribute, call, get iterator, next.
- **Typed operations** work on unboxed types: checked integer arithmetic with an overflow edge, float arithmetic, loads of fields.
- **Error edges:** an operation that can raise names the block that handles it.
- **Ownership:** each value is owned, borrowed or uncounted. One pass inserts counts, and the verifier checks them.
- **Frame states:** points where optimised code may leave record which value each Python local has.

A reference interpreter for tests runs MIR directly, so a wrong pass and a wrong code generator can be told apart.

## 5. Runtime and values

### 5.1 Values

In generic code a value is one 64-bit word. The low bit marks an integer of 63 bits; otherwise the word is a pointer to an object. Larger integers and floats are objects. In typed code an `int` is an `i64` with an overflow check, and a `float` is a double.

Low-bit tagging is the default because integers are more common than floats in generic code, and typed code keeps floats unboxed anyway. T6 measured this against NaN-boxing and against a layout that keeps most floats in the word, and proposes the last one ([values.md](docs/spikes/values.md)). In two hand-written integer kernels, tagged and overflow-checked code ran 15 to 48 times faster than CPython 3.14 ([`spikes/`](spikes/README.md)). That is an upper bound for small kernels, not a forecast.

### 5.2 Objects

The header is the one zgc requires: a word with the count and the collector's bits, then a pointer to a function table. That table is the first part of the Python type object, so one pointer serves both. An object that never dies (small constants, classes in ARC mode) is immortal: counts skip it and the collector never visits it.

Classes and module dictionaries carry versions. Code that assumed something about them compares the version or is discarded when it changes.

### 5.3 Exceptions

A generic function returns the word 0 when it raises; a typed function returns its value and a flag. The exception itself is in the thread state. Tracebacks are built from static tables of positions and do not keep frames alive, which also avoids a common source of cycles. In a C++ spike, a raise caught one frame up took 5 ns with error results and 7.9 µs with unwinding.

### 5.4 Lifetimes

A local variable lives until it is rebound, deleted or the function returns, as in CPython. The compiler may release a value earlier only when its destruction cannot run user code. This is stricter than zkotlin, which releases at the last use.

### 5.5 Types and annotations

The compiler takes types from annotations. `list[int]` and `List[int]`, or `int | None` and `Optional[int]`, mean the same. It reads them from the syntax tree and does not run them. Annotated code gets typed code generation, in AOT mode and in the JIT's LLVM tier. The types of local variables are inferred.

| Mode | Code without annotations | Applies to |
|---|---|---|
| permissive (default) | compiled to generic code: correct, with no promise of speed | everything |
| strict (`--strict`) | refused, with an error that names the place and the missing annotation | the user's own modules; the standard library and installed packages stay permissive |

The mode decides only what is accepted. A program that compiles in both behaves the same in both. Permissive mode can list the functions that stayed generic and why.

Annotations alone do not carry most programs: only 3.9% of the functions in CPython 3.14's library are fully annotated. Inference (T29) and, in the JIT, observed types (T33) do the rest.

Annotations are checked, and CPython does not check them. With the default of [§12](#12-open-questions), a wrong annotation is a `TypeError` where a value enters typed code. T29 documents the rule and the switch that turns it off. [Pull request 4](https://github.com/pyrlyn/zpython/pull/4) describes how each kind of annotation can be compiled.

## 6. JIT mode

### 6.1 Tiers

| Tier | Generator | When | Purpose |
|---|---|---|---|
| 1, baseline | zjit | first call | start at once, record types |
| 2, optimised | LLVM through ORC | hot function or loop, in the background | unboxed values, inlining |

There is no interpreter in the product. The zjit tier comes first and is complete on its own: the first release may ship with it alone. libLLVM is loaded only when a function reaches tier 2, and `--jit=baseline` never loads it.

zjit has its own IR and does not read LLVM IR. Each tier has its own lowering from MIR, as in zrust. The baseline lowering is mostly calls into the runtime plus short fast paths, so it stays small.

### 6.2 Frames, guards and exits

Baseline code keeps Python locals and temporaries in a canonical frame in memory. Optimised code keeps them in registers. When a guard fails, the optimised code:

1. jumps to a cold exit block;
2. stores each live value into its place in the frame, boxing it where needed;
3. jumps to the baseline code's entry for that point.

Every step is ordinary IR, so it does not depend on LLVM's stack maps or statepoints, which LLVM documents as experimental. Entering an optimised loop is the same process in reverse. T7 measured it: go ([exits.md](docs/spikes/exits.md)). There, step 3 returns the number of the place to its caller, which goes on in the baseline code, so that no stack grows.

### 6.3 Caches and stale code

Each attribute, call and global site owns a data record that the code reads. Nothing patches machine code. A stub in front of each function makes changing tiers one pointer store. When an assumption breaks, code that relied on it is marked stale, left at its next guard and freed once no thread runs it.

### 6.4 What zjit lacks

Seen in zjit at commit `6ace677`: no arithmetic that reports overflow, no atomic operations, no deoptimisation, code memory that is either not thread-safe (`JitPool`) or at least 16 KiB for each function (`JitRuntime`), and an engine that frees old code only when it is destroyed. T4 confirms the list and proposes what to fix in zjit, starting with overflow checks. Each change is a separate pull request in zjit, made only after the owner says yes (D17). zpython does not fork it.

## 7. AOT mode

`zpython build` sees the whole program, so it can do what the JIT learns by watching:

- types from inference and annotations, with checks where generic code enters typed code;
- a typed version beside the generic version of a function, chosen at each call;
- one link step with the runtime as bitcode.

There is no compiler in the executable, so `eval`, `exec` and `compile` raise an error that names the call. Modules imported by a computed name must be added with `--include`. CPython's `dataclasses` and `namedtuple` use `exec` and `eval` themselves, so T37 supplies versions that do not.

The executable does not depend on libLLVM, Python or Zig. LLVM runs only on the machine that builds it, and so does CPython until the parser in Zig exists (D5, T49).

## 8. Memory modes

Both modes count references. They use the same header, the same counting pass and the same generated code, and they link a different zgc library.

| | GC mode | ARC mode |
|---|---|---|
| zgc library | `perceus`; `incremental` with `--gc=incremental` | `rc` |
| Object without cycles | freed at the last release | freed at the last release |
| Cycle | collected | leaks; `--arc-cycles=report` shows it |
| Pauses | while looking for cycles | none from a collector |
| `gc` module | works | documented subset |

Points to know:

- **zgc has no tracing collector in the classic sense.** All of its collectors are reference counting with cycle detection. This matches Python, whose programs expect objects to die at once.
- **`epoch` is not offered at first.** It counts on a background thread, so `__del__` would run late and files would close late.
- **zgc has no hook for finalizers.** Python runs `__del__` and weak reference callbacks before it destroys a cycle, and objects may come back to life. T26 proposes the change to zgc, as a separate pull request there once the owner says yes (D17).
- **zgc supports one thread that changes objects.** This is why D10 keeps a global lock.
- **ARC mode must not leak by itself.** Classes refer to themselves, so they are immortal, and tracebacks do not hold frames.

## 9. Testing

- **CPython is the reference.** Each program in `test/run` runs under CPython and every configuration, and the results must match.
- **Four configurations always.** A test that passes in only some of them has failed.
- **Forced trouble.** Test modes make every guard fail, every allocation collect and every runtime call raise once.
- **Debug runtime.** Finds double release, use after free and leaks.
- **CPython's own tests** give the compatibility score (T44).
- **Fuzzing** compares generated programs across configurations (T45).
- **Performance numbers** come with the method, the hardware and raw samples. Nobody writes a number that was not measured.

## 10. Repository layout

```
src/
  main.zig         command line
  frontend/        reader of CPython's `ast`, tokenizer and parser (T49), scopes, lowering to MIR
  mir/             data structures, verifier, interpreter, passes
  types/           inference
  codegen/llvm/    LLVM bindings and lowering
  codegen/zjit/    lowering to zjit
  jit/             tiers, stubs, caches, code memory
  link/            AOT driver
runtime/           objects, builtins, native modules, memory interface
lib/               Python library from CPython, plus overlays
test/run/          programs compared with CPython
test/              other tests and fuzzing
docs/              mir.md, abi.md, memory.md, zjit.md, zgc.md, spikes/
spikes/            experiments behind the numbers, not product code
plan/              one folder for each task
```

## 11. Risks

| Risk | What the plan does |
|---|---|
| Python and its library are huge | CPython's own Python code is reused; a score shows what works |
| Four configurations multiply bugs | one MIR and one runtime; every test runs in all of them |
| LLVM makes the JIT slow and heavy, as it did for Unladen Swallow | baseline through zjit; LLVM loads only for hot code, in the background |
| Exit blocks cost too much code | T7 measures them before T10 fixes MIR |
| zjit or zgc cannot do something zpython needs | T4 and T5 list the gaps first; fixes go upstream |
| Generic code is no faster than CPython | expected for code without types; caches (T33) and removed counts (T28) help |
| Users expect ARC mode to free cycles | GC mode is the default; leaks can be reported |
| Users need NumPy | T43 measures the options; the limit is documented until then |

## 12. Open questions

For the owner. Work goes on with the default until there is an answer; tasks that cannot start without one say so. Earlier questions that are answered moved to [§2](#2-decisions).

1. **A wrong annotation.** CPython ignores it. Default: a `TypeError` where the value enters typed code, as mypyc does. The alternative, proposed in [pull request 3](https://github.com/pyrlyn/zpython/pull/3), is to run the generic version of the function instead, which keeps such programs working but hides the mistake.
2. **Details of strict mode.** Default: the flag is `--strict`; it requires annotated parameters and results on every function, infers local variables, and accepts an explicit `Any` or `object`. "Own modules" are those under the directory of the program's entry file, without the standard library and installed packages.
3. **What comes first after the language works:** libraries for tools and services, or speed for numeric code? Default: both phases in parallel, as the dependencies allow.
4. **The name itself.** D21 sets when it is decided, not what it is (T48).
5. **Floats in the word (D9).** T6 proposes to keep the 63-bit tagged int and to store most floats in the word, as Ruby does; in generic code that halved the time of a float loop ([values.md](docs/spikes/values.md)). Default: floats on the heap. T10 needs the answer.

## 13. Milestones

Phases describe what becomes possible. Dependencies, not phase numbers, decide the order of work.

The modes arrive in the order of D15: AOT (T18), the zjit tier (T19, T33), then the LLVM tier (T34, T35). The first release (T48) does not wait for T34 and T35.

| Phase | Tasks | Reached when |
|---|---|---|
| 0. Foundations | T1–T7 | the tools work together, and the risky ideas are measured |
| 1. Frontend and MIR | T8–T12 | Python source becomes checked MIR |
| 2. A running language | T13–T25 | the complete language runs in all four configurations |
| 3. Memory modes | T26–T28 | both memory modes are correct and cheap |
| 4. Types and AOT speed | T29–T32 | typed programs run much faster than CPython in AOT mode |
| 5. JIT tiers | T33–T36, T49 | the zjit tier is fast and complete and has its own parser; with T34 and T35, hot programs reach AOT speed |
| 6. Standard library and threads | T37–T43 | real scripts and services run |
| 7. Hardening and release | T44–T48 | the first release |

First visible results: T18 builds an executable from a Python file, and T19 runs the same file through the JIT.

## 14. Tasks

Each task file holds the reason, the work, the conditions for done and the check. A task is closed when its folder has a `done.md`. Priority runs from P0 (first) to P3, complexity from 1 to 5.

### Phase 0: Foundations

| Task | Priority | Complexity | Depends on |
|---|---|---|---|
| [T1](plan/T1/task.md) Scaffold the build, the CLI and CI | P0 | 2 | – |
| [T2](plan/T2/task.md) Differential test harness against CPython | P0 | 2 | T1 |
| [T3](plan/T3/task.md) Bind the LLVM C API: objects and ORC | P0 | 3 | T1 |
| [T4](plan/T4/task.md) Bring up zjit and list its gaps | P0 | 3 | T1 |
| [T5](plan/T5/task.md) Bring up zgc in both memory modes | P0 | 3 | T1 |
| [T6](plan/T6/task.md) Spike: value representation and the cost of counting | P0 | 3 | T5 |
| [T7](plan/T7/task.md) Spike: leaving optimised code through exit blocks | P0 | 4 | T3, T4 |

### Phase 1: Frontend and MIR

| Task | Priority | Complexity | Depends on |
|---|---|---|---|
| [T8](plan/T8/task.md) Syntax trees from CPython's `ast` | P0 | 2 | T2 |
| [T9](plan/T9/task.md) Scopes and symbol tables | P0 | 2 | T8 |
| [T10](plan/T10/task.md) Specify MIR | P0 | 4 | T6, T7 |
| [T11](plan/T11/task.md) MIR data structures, verifier, printer and interpreter | P0 | 3 | T10 |
| [T12](plan/T12/task.md) Insert and check reference counts | P0 | 3 | T11 |

### Phase 2: A running language

| Task | Priority | Complexity | Depends on |
|---|---|---|---|
| [T13](plan/T13/task.md) Object model: types, attributes and descriptors | P0 | 4 | T11 |
| [T14](plan/T14/task.md) Numbers | P0 | 3 | T13 |
| [T15](plan/T15/task.md) Strings and bytes | P0 | 3 | T13 |
| [T16](plan/T16/task.md) Containers and iteration | P0 | 3 | T13 |
| [T17](plan/T17/task.md) Lower Python to generic MIR | P0 | 4 | T9, T12, T14, T15, T16 |
| [T18](plan/T18/task.md) AOT mode: MIR to LLVM to an executable | P0 | 4 | T3, T17 |
| [T19](plan/T19/task.md) JIT mode: MIR to zjit in memory | P0 | 4 | T4, T18 |
| [T20](plan/T20/task.md) Exceptions, `try`, `with` and tracebacks | P0 | 3 | T18, T19 |
| [T21](plan/T21/task.md) Functions, closures and calls | P0 | 3 | T18, T19 |
| [T22](plan/T22/task.md) Classes and metaclasses | P0 | 4 | T20, T21 |
| [T23](plan/T23/task.md) Generators, comprehensions and coroutines | P0 | 4 | T20, T21 |
| [T24](plan/T24/task.md) The remaining syntax | P1 | 3 | T22, T23 |
| [T25](plan/T25/task.md) Modules and imports | P0 | 3 | T22 |

### Phase 3: Memory modes

| Task | Priority | Complexity | Depends on |
|---|---|---|---|
| [T26](plan/T26/task.md) GC mode: cycles, finalizers and weak references | P0 | 4 | T22, T23 |
| [T27](plan/T27/task.md) ARC mode: find and report leaked cycles | P0 | 3 | T22, T23 |
| [T28](plan/T28/task.md) Remove redundant counts | P1 | 4 | T26, T27 |

### Phase 4: Types and AOT speed

| Task | Priority | Complexity | Depends on |
|---|---|---|---|
| [T29](plan/T29/task.md) Infer types | P1 | 4 | T24, T25 |
| [T30](plan/T30/task.md) Typed functions with unboxed values | P1 | 4 | T28, T29 |
| [T31](plan/T31/task.md) Direct attribute access and method calls | P1 | 4 | T29 |
| [T32](plan/T32/task.md) Optimise across the runtime boundary | P2 | 3 | T30, T31 |

### Phase 5: JIT tiers

| Task | Priority | Complexity | Depends on |
|---|---|---|---|
| [T33](plan/T33/task.md) Inline caches and type feedback | P1 | 3 | T24, T25 |
| [T34](plan/T34/task.md) The optimising tier through LLVM | P2 | 5 | T30, T33, T40 |
| [T35](plan/T35/task.md) Enter optimised loops and drop stale code | P2 | 4 | T34 |
| [T36](plan/T36/task.md) `eval`, `exec` and `compile` | P2 | 3 | T33, T37, T49 |
| [T49](plan/T49/task.md) Tokenizer and parser in Zig | P1 | 4 | T8 |

### Phase 6: Standard library and threads

| Task | Priority | Complexity | Depends on |
|---|---|---|---|
| [T37](plan/T37/task.md) Core modules and the pure Python library | P0 | 3 | T25 |
| [T38](plan/T38/task.md) Text, data and time modules | P1 | 4 | T37 |
| [T39](plan/T39/task.md) Operating system modules | P1 | 3 | T37 |
| [T40](plan/T40/task.md) Threads | P1 | 4 | T33, T39 |
| [T41](plan/T41/task.md) `asyncio` and TLS | P2 | 3 | T40 |
| [T42](plan/T42/task.md) Run module top levels at build time | P3 | 4 | T36, T38 |
| [T43](plan/T43/task.md) Decide how to support C extensions | P3 | 4 | T40 |

### Phase 7: Hardening and release

| Task | Priority | Complexity | Depends on |
|---|---|---|---|
| [T44](plan/T44/task.md) Compatibility score from CPython's test suite | P1 | 3 | T37 |
| [T45](plan/T45/task.md) Differential fuzzing | P1 | 3 | T33 |
| [T46](plan/T46/task.md) Benchmarks | P1 | 3 | T32, T40 |
| [T47](plan/T47/task.md) Debugging and profiling | P2 | 3 | T32, T33 |
| [T48](plan/T48/task.md) Documentation and the first release | P2 | 3 | T41, T44, T45, T46, T47, T49 |

---
title: Architecture
tags:
  - zpython
  - architecture
---

# Architecture

This note has two parts: what the repository builds today, and the pipeline that
[PLAN.md](../PLAN.md) describes. PLAN.md is the source of truth for the design; this note is a
summary of it and does not add to it.

## What is built today

One executable, `zpython`: a command line and the first parts of the frontend, which get syntax trees
from CPython ([[ast-format]]) and decide what their names mean ([[scopes]]). The build passes three version strings into it
through a generated module named `versions`.

```mermaid
flowchart LR
    zon["build.zig.zon<br/>version, minimum_zig_version"] --> build["build.zig"]
    llvm["llvm-config --version"] --> build
    py["python_version constant<br/>in build.zig"] --> build
    build --> versions["versions module<br/>zpython, llvm, python"]
    versions --> main["src/main.zig"]
    frontend["src/frontend/<br/>syntax trees, scopes"] --> main
    main --> exe["zig-out/bin/zpython"]
```

- [build.zig](../build.zig) refuses, at compile time, any Zig other than the one named by
  `minimum_zig_version` in [build.zig.zon](../build.zig.zon).
- The LLVM version is the output of `llvm-config --version`, read from `PATH` when the build is
  configured. Because the build system cannot track a tool on `PATH`, `build.zig` marks the
  configuration as not cacheable.
- The build has no `-Dtarget` option: it always builds for the host, where LLVM is found.
- [src/main.zig](../src/main.zig) parses the command line in `run`, which takes the arguments and
  two writers and returns the exit code. `main` only sets up stdout and stderr and flushes them.
  This is what lets the unit tests call `run` directly with in-memory writers.

The binding to LLVM ([[LLVM]]) exists with its tests, but the compiler does not use it yet, and
nothing links libLLVM. zjit and zgc are dependencies of the tests only ([[zjit]], [[zgc]]).
See [[Modules]] for every directory and [[Build]] for the steps.

## Planned pipeline

> [!note] Planned, not implemented
> Everything in this section comes from PLAN.md §3 to §8. Of it, only the syntax tree from CPython's
> `ast` and the scopes exist in code.

```mermaid
flowchart TD
    src["Python source"] --> parser["syntax tree<br/>CPython's ast first, Zig parser later"] --> scopes["scopes"] --> mir["MIR"]
    mir --> passes["ownership, counts, generators"]
    passes --> aot["zpython build<br/>types, fewer counts<br/>MIR to LLVM IR to object"]
    passes --> jit["zpython run<br/>tier 1: MIR to zjit IR to code<br/>tier 2: MIR + feedback to LLVM IR to ORC"]
    aot --> rt["runtime library (Zig)"]
    jit --> rt
    rt --> mem["zgc: perceus or rc"]
```

The components, as the plan names them:

| Component | Role in the plan | Planned location |
|---|---|---|
| Frontend | Reader of CPython's `ast`, then a tokenizer and parser in Zig (T49) before `eval` needs one at run time; scopes and lowering to MIR (D5) | `src/frontend/` |
| MIR | A typed SSA form with block parameters; holds the meaning of Python, ownership and error edges | `src/mir/` |
| Type inference | Types from annotations and inference; typed code is an addition to the generic path | `src/types/` |
| LLVM lowering | MIR to LLVM IR, for ahead-of-time builds and the JIT's second tier | `src/codegen/llvm/` |
| zjit lowering | MIR to zjit IR, for the JIT's first tier | `src/codegen/zjit/` |
| JIT | Tiers, stubs, caches and code memory | `src/jit/` |
| AOT driver | Links the object code with the runtime | `src/link/` |
| Runtime | Objects, builtins, native modules and the memory interface | `runtime/` |
| Library | The Python library from CPython, plus overlays | `lib/` |

### Rules that hold the four configurations together

From PLAN.md §3:

- **Meaning lives in MIR and the runtime.** A code generator never decides what Python means. If
  both generators need the same trick, it belongs in a MIR pass.
- **The memory mode is a link-time choice.** Generated code is the same in both modes.
- **Refuse, never approximate.** Something unsupported is an error that names the construct and
  its position.
- **The generic path is always there.** Typed code is an addition to it and can be turned off to
  find a bug.

### Key decisions and their reasons

Each line cites the decision in PLAN.md §2. Where the plan gives a reason, it is repeated here.

- **Two code generators fed from one MIR** (D1, D4). In the JIT, zjit compiles everything fast
  and LLVM recompiles hot code. LLVM IR is not translated to zjit: zjit has its own IR, and a
  baseline that went through LLVM would pay for LLVM on every compile. [[BACKENDS]] holds the
  measurements behind this.
- **No interpreter in the product** (PLAN.md §6.1). The zjit tier is complete on its own, and
  libLLVM is loaded only when a function reaches the second tier (D16).
- **Exceptions are error results, not stack unwinding** (D7). In a C++ spike, a raise caught one
  frame up took 5 ns with error results and 7.9 µs with unwinding
  ([spikes/README.md](../spikes/README.md)).
- **Optimised code leaves through ordinary exit blocks, not LLVM stack maps** (D8, a default that
  task T7 tests). LLVM documents stack maps and statepoints as experimental.
- **A small integer is tagged in the low bit of a 64-bit word** (D9, a default that task T6
  tests). Integers are exact and never wrap (D19).
- **Both memory modes count references** (D2, D11). They share the header, the counting pass and
  the generated code, and link a different zgc library: `perceus` for GC mode, `rc` for ARC mode.
- **One global runtime lock at first** (D10, a default). zgc supports one thread that changes
  objects.
- **Types come from annotations** (D13), and code without them compiles to generic code unless
  strict mode is chosen (D14).
- **Order of work** (D15): ahead-of-time first, then the zjit tier, the LLVM tier last.

Some of these are defaults, not decisions, and four questions are still open; see
[[Overview#Decisions and open questions]].

### Testing design

PLAN.md §9 makes CPython the reference: each program in `test/run` is to run under CPython and
under every configuration, and the results must match. A test that passes in only some of the
four configurations has failed. Today the test step checks only the command line and the version
of the reference CPython ([[Build#Test]]).

## Where the reasoning is

- [[RESEARCH]]: prior art, why Python is hard to compile, the design space and the recommended
  architecture. Where it differs from PLAN.md §2, the plan wins.
- [[BACKENDS]]: the three code generators compared, with an experiment on four typed kernels.
  Where it differs from the plan, the plan wins.

---
title: Overview
tags:
  - zpython
  - overview
---

# Overview

zpython is a compiler from Python to native code, written in Zig. The target language is
Python 3.15. The design is in [PLAN.md](../PLAN.md); the reasons for it are in [[RESEARCH]] and
[[BACKENDS]].

## Current state

> [!warning] The compiler does not exist yet
> The executable has three commands, `ast`, `help` and `version`. It cannot compile or run Python.

What exists today:

- a build with pinned tools ([[Build]]);
- the `zpython` executable with `ast`, `help` and `version` ([[Usage]]);
- a parser for all of Python 3.15, with CPython's syntax trees and error messages ([[parser]]);
- CI on macOS arm64 and Linux x86-64;
- the directory layout of the plan, mostly as empty placeholders ([[Modules]]);
- research documents and the experiments behind their numbers
  ([spikes/README.md](../spikes/README.md)).

Everything below this point describes the plan, not working software.

## What is planned

The plan has two compilation modes and two memory modes, with one frontend, one intermediate
representation (MIR) and one runtime behind all four combinations.

| | `--memory=gc` (default) | `--memory=arc` |
|---|---|---|
| `zpython build`: ahead of time, through LLVM | standalone executable, cycles collected | standalone executable, cycles leak and can be reported |
| `zpython run`: JIT, zjit first and LLVM for hot code | runs in place, cycles collected | runs in place, cycles leak and can be reported |

The goals stated in PLAN.md §1:

- run unmodified Python 3.15 source; typed code gets faster, untyped code still works;
- all four configurations agree with each other and with CPython, apart from a short list of
  documented differences;
- unboxed numbers, direct attribute access and few reference counts where types are known;
- `zpython run` does not wait for LLVM, and a built program starts like any native program;
- integers are exact: overflow moves to big integers and never wraps;
- built programs need neither Python nor libLLVM on the user's machine.

Not goals before the first release: Windows, running C extensions, removing the global runtime
lock, GPU code, and a new dialect of Python.

The plan is divided into 48 tasks in eight phases (PLAN.md §13 and §14). A task is closed when
its folder in [plan/](../plan/) has a `done.md`. [[Architecture#Planned pipeline]] summarizes
the design.

## Decisions and open questions

PLAN.md §2 lists the decisions (D1 to D21) and marks each as made by the owner or as a default
that the owner can still change. PLAN.md §12 lists the questions that are still open, each with
the default that work assumes until there is an answer:

1. What a wrong annotation does. Default: a `TypeError` where the value enters typed code. The
   alternative is to run the generic version of the function instead.
2. The details of strict mode. Default: the flag is `--strict`; it requires annotated parameters
   and results on every function, infers local variables, and accepts an explicit `Any` or
   `object`; "own modules" are those under the directory of the program's entry file.
3. What comes first after the language works: libraries for tools and services, or speed for
   numeric code. Default: both in parallel, as the dependencies allow.
4. The name itself. D21 says it is decided before the first release, because "Python" is a
   trademark of the Python Software Foundation.

These questions belong to the owner. [AGENTS.md](../AGENTS.md) forbids deciding them or changing
a decision of §2 in a pull request.

## Related projects

| Project | Relation |
|---|---|
| [pyrlyn/zjit](https://github.com/pyrlyn/zjit) | Planned code generator for the first JIT tier. Not Ruby's ZJIT. `build.zig.zon` pins it, and only tests use it today ([[zjit]]). |
| [pyrlyn/zgc](https://github.com/pyrlyn/zgc) | Planned memory library for both memory modes. Not the Java ZGC. `build.zig.zon` pins it, and only tests use it today ([[zgc]]). |
| LLVM | Planned code generator for `zpython build` and for hot code in `zpython run`. It is installed by mise and its version is printed by `zpython version`. The binding exists ([[LLVM]]); the compiler does not use it yet. |
| [pyrlyn/zgo](https://github.com/pyrlyn/zgo), [pyrlyn/zrust](https://github.com/pyrlyn/zrust) | Sibling compilers that use the same Zig and LLVM versions (D20). The build files follow the structure of zgo's. No code is shared (D18). |
| [pyrlyn/zjar](https://github.com/pyrlyn/zjar) | Sibling project named in the README. |

The spike in [spikes/backends](../spikes/backends) fetches an older zjit, pinned in its own
`zjit_host/build.zig.zon`. It is not part of the product build.

## License

Apache License 2.0 ([LICENSE](../LICENSE)). zpython is an independent project and is not
affiliated with or endorsed by the Python Software Foundation.

---
title: Modules
tags:
  - zpython
  - module
---

# Modules

What each part of the repository holds today. Most product directories are placeholders: a
directory that holds only `.gitkeep` is waiting for its task, and the placeholder is deleted with
the first real file ([AGENTS.md](../AGENTS.md)). PLAN.md §10 says what belongs in each.

## Command line: `src/main.zig`

[src/main.zig](../src/main.zig) builds into the `zpython`
executable.

- `main` reads the arguments, sets up buffered writers for stdout and stderr, calls `run` and
  returns its exit code.
- `run` takes the arguments without the program name and two writers. It knows two commands,
  `help` and `version`, and returns exit code 2 for a missing command, an unknown command or an
  extra argument. See [[Usage]].
- Three unit tests in the same file call `run` with in-memory writers.

Depends on: Zig's standard library, and the generated `versions` module that
[build.zig](../build.zig) provides (`zpython`, `llvm` and `python` strings).

## LLVM: `src/codegen/llvm/`

The binding to the LLVM 22 C API: objects for `zpython build` and LLJIT for the second tier of
`zpython run`. Only its tests use it today. See [[LLVM]].

Depends on: Zig's standard library, libc for `dlopen`, and the generated `llvm_options` module that
[build.zig](../build.zig) provides (the path and version of libLLVM, and the path of Zig for a test).

## Build: `build.zig`, `build.zig.zon`, `mise.toml`

- [build.zig](../build.zig) defines the executable and the steps `test`, `test-llvm`, `fmt`, `fmt-check` and
  `ci`. It also holds `python_version`, the version of the Python language that zpython compiles.
- [build.zig.zon](../build.zig.zon) holds the package version (`0.1.0-dev`), the pinned Zig
  version and an empty dependency list.
- [mise.toml](../mise.toml) pins Zig, LLVM and CPython and maps `mise run build`, `test`, `fmt`
  and `ci` to the steps of `build.zig`.

See [[Build]].

## zjit: `src/codegen/zjit/`

The tests of what the first tier of `zpython run` needs from zjit, and a measurement of its compile
time and memory. The lowering from MIR comes with T19. See [[zjit]].

Depends on: Zig's standard library and the `pyrlyn_jit` module of zjit, fetched at the commit in
[build.zig.zon](../build.zig.zon).

## Placeholder directories

Each of these holds only `.gitkeep`. The right column is what PLAN.md §10 plans for it.

| Directory | Planned content |
|---|---|
| `src/frontend/` | reader of CPython's `ast`, tokenizer and parser (T49), scopes, lowering to MIR |
| `src/mir/` | data structures, verifier, interpreter, passes |
| `src/types/` | inference |
| `src/jit/` | tiers, stubs, caches, code memory |
| `src/link/` | AOT driver |
| `runtime/` | objects, builtins, native modules, memory interface |
| `lib/` | Python library from CPython, plus overlays |
| `test/run/` | programs compared with CPython |

`zig build fmt` and `fmt-check` already cover `src`, `runtime` and `test`, so Zig files added
there are checked without a change to the build.

## Spikes: `spikes/`

Experiments behind the numbers in the plan and the research. They are not product code, are not
built by `build.zig` and are not run by CI. [spikes/README.md](../spikes/README.md) holds the
commands and the results.

| Folder | Question | Files |
|---|---|---|
| [spikes/value-cost](../spikes/value-cost) | What boxed, tagged and unboxed integers cost, and plain, biased and atomic counts | `costs.zig`, `costs.py`, `run.sh` |
| [spikes/exception-cost](../spikes/exception-cost) | Unwinding or error returns | `exc.cpp` |
| [spikes/stdlib-survey](../spikes/stdlib-survey) | How dynamic and how annotated the standard library is | `survey.py` |
| [spikes/backends](../spikes/backends) | LLVM ahead of time, LLVM's JIT and zjit on four typed kernels | see below |

`spikes/backends` is the experiment behind [[BACKENDS]]. Its own
[README](../spikes/backends/README.md) lists the files: `emit.py` turns Python's `ast` into LLVM
IR or zjit IR with four models of `int`; `rt.c` holds the slow-path helpers and the C API calls
of the boxed model; `aot_main.c`, `lljit_host.c` and `zjit_host/` are the three runners;
`kernels.py` holds the measured functions; `bench.py` drives the run; `results.json` is the run
the document quotes. `zjit_host/` is a separate Zig package that fetches zjit at a pinned commit.

## Plan: `plan/`

One folder for each of the 48 tasks. `task.md` holds the reason, the work, the conditions for
done and the check, with frontmatter for status, priority, complexity, readiness and the agent
that claimed it. A task is closed when its folder has a `done.md` with the evidence. Today only
[plan/T1](../plan/T1) has one. The task list with dependencies is in PLAN.md §14.

## Documentation: `docs/`

The notes of this vault, starting from [[Home]]. PLAN.md §10 also places future design documents
here (`mir.md`, `abi.md`, `memory.md`, `zgc.md` and `spikes/`); they do not exist yet.

## CI: `.github/workflows/`

Two workflows: `ci.yml` lints, then tests on Linux, then on macOS; `ci-command.yml` starts it from a
`/ci` comment on a pull request. See [[Build#CI]].

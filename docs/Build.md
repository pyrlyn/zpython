---
title: Build and test
aliases:
  - Build
tags:
  - zpython
  - guide
---

# Build and test

## Toolchain

[mise](https://mise.jdx.dev) installs every tool at the version pinned in
[mise.toml](../mise.toml). `mise install` is the only setup step.

| Tool | Version | Used for |
|---|---|---|
| Zig | 0.17.1 | compiles zpython and runs the build |
| LLVM | 22.1.8, as the conda-forge package `llvmdev` | planned code generator; [[LLVM]] binds it, and only the tests use it today |
| CPython | 3.15.3 | the reference that tests compare with |

[toolchain.md](../toolchain.md) is the reference for the versions: where each one is written and
how to change it. Changing Zig or LLVM changes decision D20 of [PLAN.md](../PLAN.md), which is
the owner's decision.

> [!warning] The build checks its tools
> `build.zig` fails at compile time with any Zig other than the pinned one. It also runs
> `llvm-config` when it is configured, for the version and the path of libLLVM, so `llvm-config` must be on `PATH`; mise puts it
> there.

## Commands

```sh
mise install     # the pinned tools
mise run build   # zig-out/bin/zpython
mise run test    # all tests
mise run fmt     # format Zig sources in place
mise run ci      # what CI runs: formatting check, build, tests
```

Each mise task calls a step of [build.zig](../build.zig), so `mise run ci` and `zig build ci` are
the same.

| mise task | Zig step | What it does |
|---|---|---|
| `build` | `zig build` | builds and installs `zig-out/bin/zpython` |
| `test` | `zig build test` | runs all tests |
| – | `zig build test-llvm` | runs the tests of the [[LLVM]] binding alone |
| – | `zig build test-zjit` | runs the tests of what zpython needs from [[zjit]] |
| – | `zig build bench-zjit` | measures 10,000 small functions in [[zjit]] |
| `fmt` | `zig build fmt` | formats Zig sources in place |
| – | `zig build fmt-check` | fails if a Zig source is not formatted |
| `ci` | `zig build ci` | `fmt-check`, then the build, then `test` |

Formatting covers `build.zig`, `build.zig.zon`, `src`, `runtime` and `test`.

The build always targets the host; there is no `-Dtarget` option. The built executable is
described in [[Usage]].

## Test

`zig build test` runs these checks:

- the unit tests in [src/main.zig](../src/main.zig): help, a missing command, the version output,
  an unknown command and an extra argument;
- `zpython version`, run from the built executable, with its output compared to the versions the
  build knows;
- `zpython frob`, run from the built executable, which must print the unknown-command message to
  stderr and exit with code 2;
- `python3` from `PATH`, which must report the language version `3.15`. CPython is the reference
  for later tests, so the build fails when another version is first on `PATH`;
- `zig build test-llvm`, the tests of the [[LLVM]] binding;
- `zig build test-zjit`, the tests of what zpython needs from [[zjit]].

The differential tests against CPython that PLAN.md §9 describes do not exist yet; `test/run/` is
an empty placeholder.

## CI

[.github/workflows/ci.yml](../.github/workflows/ci.yml) runs on pushes to `main` and once per pull
request, when it is opened or marked ready for review. Drafts and later pushes start nothing;
comment `/ci` or `run ci` on the pull request to run it for the last commit. The jobs run one
after another, and a failed one stops the rest:

| Name | Runner | Command |
|---|---|---|
| Lint | `ubuntu-24.04` | `zig build fmt-check` |
| Linux x86_64 | `ubuntu-24.04` | `mise run ci` |
| macOS arm64 | `macos-15` | `mise run ci` |

Each job checks out the repository, installs mise 2026.12.1 with the pinned tools, and runs its
command, so its result is the exit code of that command. Windows is not a goal before the first
release (PLAN.md §1).

## Spikes

The experiments in `spikes/` are outside the build and CI. Their commands, which need tools
beyond the pinned ones (other CPython releases, a C++ compiler, and LLVM 23 for the backend
spike), are in [spikes/README.md](../spikes/README.md) and
[spikes/backends/README.md](../spikes/backends/README.md).

## Before a pull request

[AGENTS.md](../AGENTS.md) asks to run `mise run ci` before pushing. The repository has no commit
hooks and no linter beyond the Zig formatting check.

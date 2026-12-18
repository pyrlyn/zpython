---
status: in progress
priority: P0
complexity: 2
readiness: 100%
agent: anthropic / claude-fable-5-2
---

# T1. Scaffold the build, the CLI and CI

Everything else needs one reproducible way to build and test.

Phase: 0, Foundations. Depends on: none.

## Work

- `mise.toml` pins Zig, LLVM and CPython to the versions in PLAN.md §2 (Zig 0.17.1, LLVM 22.1.8, CPython 3.15); `build.zig` and `build.zig.zon`.
- A `zpython` executable with `version` and `help`, and the directory layout of PLAN.md §10.
- `mise run build`, `test`, `fmt` and `ci`. GitHub Actions runs `mise run ci` on macOS arm64 and Linux x86-64.
- `AGENTS.md` with the repository rules and `toolchain.md` with the pinned tools.

## Done when

- A fresh clone builds with `mise install && mise run build`.
- `zpython version` prints the zpython, Zig, LLVM and Python language versions.
- CI fails on unformatted code and on a failing test.

Check: `mise run ci` passes on both hosts from a clean clone.

## Execution plan

1. Pin the tools in `mise.toml`: Zig 0.17.1, LLVM 22.1.8 as `conda:llvmdev` (the way zgo pins it) and CPython 3.15. LLVM is only installed and recorded here; T3 binds it.
2. `build.zig.zon` and `build.zig`: refuse any other Zig, build `zpython` from `src/main.zig`, and define the steps `test`, `fmt`, `fmt-check` and `ci`. `mise run build|test|fmt|ci` call them, so `zig build ci` and `mise run ci` are the same.
3. `src/main.zig`: the commands `help` and `version`. Tests come first: unit tests for the exit codes and the messages (an unknown command or an extra argument is an error), then a test that runs the built executable and compares the output of `zpython version` with the pinned versions.
4. The directories of PLAN.md §10 that do not exist yet, each with a placeholder so that git keeps it.
5. `.github/workflows/ci.yml`: `mise run ci` on macOS arm64 and Linux x86-64, the same shape as zgo's workflow.
6. `AGENTS.md` with the repository rules and `toolchain.md` with the pinned tools and how to change them.
7. Verify: `mise install && mise run build` in a fresh clone; `mise run ci` passes; `mise run ci` exits non-zero with an unformatted file and with a failing test (shown locally, not pushed); CI is green on both hosts.

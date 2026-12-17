---
status: todo
priority: P0
complexity: 2
readiness: 0%
agent:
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

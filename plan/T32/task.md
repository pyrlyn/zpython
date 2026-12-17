---
status: todo
priority: P2
complexity: 3
readiness: 0%
agent:
---

# T32. Optimise across the runtime boundary

Generic code is mostly calls into the runtime, and LLVM cannot see through them in a separate object.

Phase: 4, Types and AOT speed. Depends on: [T30](../T30/task.md), [T31](../T31/task.md).

## Work

- Build the runtime as bitcode too, and link it with the program before optimisation.
- Tell LLVM what Python guarantees, each attribute with a comment that says why it holds.
- Remove runtime parts that a program cannot reach.

## Done when

- The full test suite passes with this on and off.
- Run time, build time and executable size are recorded for both.

Check: `mise run test` with `--lto`, and the committed numbers.

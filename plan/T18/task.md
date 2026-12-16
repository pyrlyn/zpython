---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T18. AOT mode: MIR to LLVM to an executable

This delivers `zpython build`, the first of the two modes.

Phase: 2, A running language. Depends on: [T3](../T3/task.md), [T17](../T17/task.md).

## Work

- Lower generic MIR to LLVM IR; call the runtime through a fixed C ABI.
- Link the object with the runtime library and the memory library that `--memory` selects.
- `zpython build app.py -o app`, with `--emit=mir`, `--emit=llvm-ir` and `-O0` to `-O3`.

## Done when

- The test programs of T17 match CPython at `-O0` and `-O2` in both memory modes.
- The executable runs on a machine without Python, LLVM or Zig.
- Start-up time and size of a hello-world program are recorded.

Check: `mise run test` with the two AOT configurations.

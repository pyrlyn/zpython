---
status: todo
priority: P2
complexity: 3
readiness: 0%
agent:
---

# T47. Debugging and profiling

People cannot adopt a compiler whose crashes and slow spots they cannot read.

Phase: 7, Hardening and release. Depends on: [T32](../T32/task.md), [T33](../T33/task.md).

## Work

- Line tables for AOT code and registration of JIT code with GDB and LLDB.
- Names of Python functions in `perf` and Instruments.
- `cProfile` and `sys.monitoring`, or a documented replacement.
- A crash report with the Python stack, the configuration and the compiler version.

## Done when

- LLDB on macOS and GDB on Linux show a Python file and line in both modes.
- A sampling profiler shows Python function names in both modes.

Check: `mise run test-debug` on both hosts.

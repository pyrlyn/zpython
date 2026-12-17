---
status: todo
priority: P2
complexity: 5
readiness: 0%
agent:
---

# T34. The optimising tier through LLVM

This completes the JIT: zjit for start-up, LLVM for hot code. It comes last, and the first release does not wait for it.

Phase: 5, JIT tiers. Depends on: [T30](../T30/task.md), [T33](../T33/task.md), [T40](../T40/task.md).

## Work

- Build typed MIR from the feedback of T33, with guards where the types are only likely.
- Compile hot functions through ORC on a background thread; install the result by redirecting the stub. That thread works on a copy of the feedback and never touches a reference count.
- Leave through the exit blocks of T7 into the baseline code.
- After repeated exits, compile again with weaker assumptions, and stop after a fixed number of attempts.
- `--jit=auto|baseline|optimize` and a limit on code memory.

## Done when

- A test mode that makes every guard fail once gives the same output on the full test suite.
- The main thread never waits for LLVM, shown by a trace.
- The stress test of T40 passes with both tiers.
- Peak memory and the time to the first output are recorded beside CPython and baseline alone.

Check: `mise run test` with `--jit=optimize` and with forced guard failures.

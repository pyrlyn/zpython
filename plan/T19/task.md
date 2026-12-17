---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T19. JIT mode: MIR to zjit in memory

This delivers `zpython run`, the second mode, with its baseline tier. AOT mode comes first, so its results are there to compare with.

Phase: 2, A running language. Depends on: [T4](../T4/task.md), [T18](../T18/task.md).

## Work

- Lower the same generic MIR to zjit's IR; keep Python locals in the canonical frame of PLAN.md §6.2.
- Compile each function on its first call, through a stub that later tiers can redirect.
- Pack code into shared executable memory. Memory is never writable and executable at once.
- `zpython run app.py` with arguments, and `-c`.

## Done when

- Every program that passes in AOT mode passes here too, in both memory modes.
- The process does not load libLLVM.
- Start-up of a hello-world program is recorded beside CPython's.

Check: `mise run test` with all four configurations.

---
status: todo
priority: P1
complexity: 4
readiness: 0%
agent:
---

# T35. Enter optimised loops and drop stale code

A program that is one long loop never calls a function twice, and patched classes make code wrong.

Phase: 5, JIT tiers. Depends on: [T34](../T34/task.md).

## Work

- Enter optimised code from a loop in the baseline code.
- When a class, a global or a function changes, discard the code that assumed it, also while it is on the stack.
- Free discarded code once no thread runs it.

## Done when

- A single loop at module level reaches the second tier.
- Patching a class from inside a method that optimised code has inlined matches CPython.
- A program that redefines functions for ten minutes keeps a steady amount of code memory.

Check: `mise run test -- jit` with forced invalidation, and the long run.

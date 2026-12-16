---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T17. Lower Python to generic MIR

This makes the first complete path from source text to something that runs.

Phase: 2, A running language. Depends on: [T9](../T9/task.md), [T12](../T12/task.md), [T14](../T14/task.md), [T15](../T15/task.md), [T16](../T16/task.md).

## Work

- Expressions, assignment in all its forms, `if`, `while`, `for`, `assert`, `del` and module top levels.
- Evaluation order exactly as the language reference states it.
- Calls to plain functions with positional arguments; the rest follows in T21.
- An error that names the construct and its position for everything not supported yet.

## Done when

- The test programs run in the MIR interpreter with the output of CPython.
- A test with side effects in every operand position confirms the evaluation order.
- An unsupported construct never produces MIR that silently does something else.

Check: `mise run test` with the MIR interpreter as the configuration.

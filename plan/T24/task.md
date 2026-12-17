---
status: todo
priority: P1
complexity: 3
readiness: 0%
agent:
---

# T24. The remaining syntax

After this task the language is complete, and only libraries are missing.

Phase: 2, A running language. Depends on: [T22](../T22/task.md), [T23](../T23/task.md).

## Work

- `match` with every pattern kind, the walrus operator, starred assignment, `global` at module level, type aliases, template strings, and the syntax new in Python 3.15: explicit lazy imports (the loading itself is in T25) and unpacking in comprehensions.
- Warnings that the compiler gives, and `__debug__`.
- A list of every AST node with a test for each.

## Done when

- Every AST node of the pinned grammar has at least one test in all configurations.
- No `unsupported` marker for syntax remains in `test/run`.

Check: a script that compares the node list of CPython's `ast` with the tests.

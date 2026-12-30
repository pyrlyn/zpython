---
status: in progress
priority: P0
complexity: 2
readiness: 100%
agent: anthropic / claude-opus-5-6
---

# T9. Scopes and symbol tables

Whether a name is local, a closure cell, global or a class variable decides how every access is compiled.

Phase: 1, Frontend and MIR. Depends on: [T8](../T8/task.md).

## Work

- Resolve scopes for functions, classes, comprehensions, lambdas, type parameters and annotation scopes, with `global`, `nonlocal` and name mangling.
- Mark variables captured by inner functions and variables that can be read before assignment.
- Report the errors CPython reports at this stage.

## Done when

- For every function and class in `Lib/`, the classification of each name equals that of CPython's `symtable` module.
- `nonlocal` without a binding, and similar errors, are reported on the right line.

Check: `mise run test-scopes`, which compares with `symtable` over `Lib/`.

## Execution plan

- `src/frontend/scopes.zig`: two passes over the tree, as in CPython. The first collects per scope which names are bound, used or declared, the second decides from the outermost scope inwards what each name is.
- The same scopes as CPython 3.15, the ones for annotations and type parameters included, and the same merging of comprehensions into their function.
- `zpython scopes <file>` prints them, for work on zpython.
- `test/scopes.py` compares that with `symtable` over `Lib/`, and the errors with CPython's for one file per error.

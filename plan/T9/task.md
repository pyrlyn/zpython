---
status: todo
priority: P0
complexity: 2
readiness: 0%
agent:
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

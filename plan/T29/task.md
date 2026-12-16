---
status: todo
priority: P1
complexity: 4
readiness: 0%
agent:
---

# T29. Infer types

Unboxed code needs proof of types. Python gives hints, but no guarantees.

Phase: 4, Types and AOT speed. Depends on: [T24](../T24/task.md), [T25](../T25/task.md).

## Work

- Flow-sensitive inference inside a function from literals, operators, `isinstance` and `is None`.
- Inference across the functions of a program, with a limit on the work for each function.
- Annotations as contracts: trusted inside typed code, checked where a value comes from generic code.
- `zpython check --explain` shows the type of each variable and why it fell back to generic.

## Done when

- For every test program, the inferred type of each variable includes the types observed at run time.
- A wrong annotation gives a `TypeError` at the boundary, never wrong machine code. The rule and the way to turn it off are documented, because CPython ignores annotations.
- Compile time grows no more than linearly on the pinned `Lib/`.

Check: `mise run test-types`, which checks inferred types against observed ones.

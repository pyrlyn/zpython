---
status: todo
priority: P1
complexity: 4
readiness: 0%
agent:
---

# T31. Direct attribute access and method calls

Attribute access and method calls dominate object-oriented Python.

Phase: 4, Types and AOT speed. Depends on: [T29](../T29/task.md).

## Work

- Direct access to fields where inference knows the class, checked through the version of the class and the shape of T13.
- Direct method calls and inlining of small methods.
- `--sealed-classes` forbids changes to classes after definition and removes the checks.

## Done when

- Adding, deleting and reordering attributes, and patching classes in a running loop, match CPython.
- The attribute benchmark of T6 is recorded before and after.

Check: `mise run test -- shapes` in all configurations.

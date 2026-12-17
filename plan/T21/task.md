---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T21. Functions, closures and calls

The call convention decides the speed of everything and is hard to change later.

Phase: 2, A running language. Depends on: [T18](../T18/task.md), [T19](../T19/task.md).

## Work

- Defaults, keyword-only and positional-only parameters, `*args`, `**kwargs` and unpacking in calls.
- Closures through cells, lambdas, decorators, bound methods and `functools.partial`-like callables.
- One fast convention for known signatures and one general convention, described in `docs/abi.md`.
- Function attributes: `__defaults__`, `__code__` with the fields programs read, `__annotations__` evaluated on demand.

## Done when

- The messages of `TypeError` for wrong arguments match CPython.
- A direct call with positional arguments allocates no tuple or dictionary, shown by an allocation counter.

Check: `mise run test -- calls` in all configurations.

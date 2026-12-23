---
status: todo
priority: P2
complexity: 3
readiness: 0%
agent:
---

# T36. `eval`, `exec` and `compile`

JIT mode has the compiler in the process, so it can support what an AOT build cannot.

Phase: 5, JIT tiers. Depends on: [T33](../T33/task.md), [T37](../T37/task.md), [T49](../T49/task.md).

## Work

- `compile`, `eval` and `exec` with explicit namespaces, and the code object they return.
- The rules of PEP 667 for `locals()`.
- An interactive prompt, if it needs no more than this.
- In AOT mode, an error at run time that names the call and suggests `zpython run`.

## Done when

- CPython's unchanged `dataclasses`, `namedtuple` and `timeit` work in JIT mode, without the overlays of T37.
- Code compiled by a loop of `exec` calls is freed.

Check: `mise run test -- eval` in JIT mode, and the error test in AOT mode.

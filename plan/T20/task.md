---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T20. Exceptions, `try`, `with` and tracebacks

Python uses exceptions for ordinary control flow, so they must be right and cheap.

Phase: 2, A running language. Depends on: [T18](../T18/task.md), [T19](../T19/task.md).

## Work

- Raise, catch and re-raise through error results, not stack unwinding.
- `try`/`except`/`else`/`finally`, `except*`, `with`, chaining through `__cause__` and `__context__`.
- Tracebacks from static position tables, without keeping frames alive; the text format of CPython.
- `RecursionError` before the native stack runs out.

## Done when

- `return`, `break` and `continue` inside nested `finally` blocks match CPython.
- Uncaught exceptions print the same traceback, including the source line markers.
- Every error path passes the leak check, shown by making each runtime call fail once.
- The cost of a raised and caught exception is measured beside CPython's.

Check: `mise run test -- exceptions` in all configurations, with the leak check.

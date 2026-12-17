---
status: todo
priority: P1
complexity: 4
readiness: 0%
agent:
---

# T40. Threads

Programs use threads today, and zgc supports only one thread that changes objects.

Phase: 6, Standard library and threads. Depends on: [T33](../T33/task.md), [T39](../T39/task.md).

## Work

- One global runtime lock, released around blocking calls and passed on at fixed points in loops and calls.
- `_thread`, `threading`, `queue`, thread-local storage and `concurrent.futures`.
- Safe installation and release of JIT code while other threads run.
- `docs/threads.md`: what it would take to remove the lock, in zgc and here. Removing it is not part of this task.

## Done when

- The CPython tests for `threading` and `queue` pass, or each failure is listed with a reason.
- A stress test with threads, collections and functions being compiled and released runs for an hour without a failure.
- The cost for a program with one thread is recorded.

Check: `mise run test-stdlib -- threads`, and the stress run.

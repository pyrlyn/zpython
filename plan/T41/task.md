---
status: todo
priority: P2
complexity: 3
readiness: 0%
agent:
---

# T41. `asyncio` and TLS

Network services are a main use of a compiled Python.

Phase: 6, Standard library and threads. Depends on: [T40](../T40/task.md).

## Work

- `asyncio` from `Lib/` on top of `select`, `epoll` and `kqueue`.
- `_ssl` through a library the owner approves.
- `http`, `urllib` and `socketserver` on top.

## Done when

- The CPython tests for `asyncio` pass, or each failure is listed with a reason.
- A small HTTP server runs under load in all configurations without growing in memory.

Check: `mise run test-stdlib -- async`, and the load test.

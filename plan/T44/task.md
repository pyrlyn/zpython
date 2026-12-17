---
status: todo
priority: P1
complexity: 3
readiness: 0%
agent:
---

# T44. Compatibility score from CPython's test suite

A published number shows progress and catches regressions better than a promise.

Phase: 7, Hardening and release. Depends on: [T37](../T37/task.md).

## Work

- Run `Lib/test` in all four configurations, each test file in its own process with a time limit.
- Compare with a checked-in list of expected results. An unexpected pass is an error as well.
- Sort failures into bug, missing feature, CPython detail and difference by design.

## Done when

- One command produces the score for each module and configuration.
- CI fails when a test that passed starts to fail.
- The README shows the score with the commit and the Python version.

Check: `mise run test-cpython`.

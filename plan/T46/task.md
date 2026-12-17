---
status: todo
priority: P1
complexity: 3
readiness: 0%
agent:
---

# T46. Benchmarks

The project claims speed, so the numbers must be public and repeatable.

Phase: 7, Hardening and release. Depends on: [T32](../T32/task.md), [T40](../T40/task.md).

## Work

- pyperformance programs that run, the numeric set, start-up, build time, executable size, peak memory and pauses.
- Compare all configurations with CPython, PyPy, Nuitka and Codon, with versions and flags.
- Use pyrlyn/zbmk to run and pyrlyn/benchcharts to draw.
- Publish losses as well as wins.

## Done when

- One command repeats the whole set and writes raw samples.
- Every number in the README links to its raw data, hardware and method.

Check: `mise run bench-smoke` in CI, and the committed report.

---
status: todo
priority: P1
complexity: 3
readiness: 0%
agent:
---

# T45. Differential fuzzing

Four configurations of one program are four chances to find a wrong optimisation.

Phase: 7, Hardening and release. Depends on: [T33](../T33/task.md).

## Work

- Generate valid programs: numbers near limits, containers, classes, exceptions and generators.
- Compare CPython with every configuration, with forced collections, and with forced guard failures once T34 exists.
- Reduce a failing program automatically and add it to `test/run`.

## Done when

- A bug planted in a pass is found and reduced.
- A run of eight hours finds no unexplained difference.
- A short run with a fixed seed is part of CI.

Check: `mise run fuzz -- --seed 1 --count 1000`.

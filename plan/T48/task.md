---
status: todo
priority: P2
complexity: 3
readiness: 0%
agent:
---

# T48. Documentation and the first release

A release is a promise about what works.

Phase: 7, Hardening and release. Depends on: [T41](../T41/task.md), [T44](../T44/task.md), [T45](../T45/task.md), [T46](../T46/task.md), [T47](../T47/task.md).

## Work

- A user guide: install, build, run, memory modes, types and limits.
- Every known difference from CPython in one list, each with a test.
- Release builds for macOS arm64 and Linux x86-64 and arm64, with checksums and license notices.
- Ask the owner about the name and the use of the Python trademark before anything is published.

## Done when

- A person who follows the guide on a clean machine builds and runs a program in both modes.
- The owner has approved the release.

Check: the guide is followed on clean machines for both systems.

---
status: todo
priority: P2
complexity: 3
readiness: 0%
agent:
---

# T48. Documentation and the first release

A release is a promise about what works.

Phase: 7, Hardening and release. Depends on: [T41](../T41/task.md), [T44](../T44/task.md), [T45](../T45/task.md), [T46](../T46/task.md), [T47](../T47/task.md), [T49](../T49/task.md).

## Work

- A user guide: install, build, run, memory modes, types, permissive and strict mode, and limits.
- Every known difference from CPython in one list, each with a test.
- Release builds for macOS arm64 and Linux x86-64 and arm64, with checksums and license notices.
- The release includes the JIT with at least the zjit tier. If the LLVM tier is not finished, the guide says so.
- Get the owner's decision on the name before anything is published: "Python" is a trademark of the Python Software Foundation.

## Done when

- A person who follows the guide on a clean machine builds and runs a program in both modes.
- The owner has decided the name and approved the release.

Check: the guide is followed on clean machines for both systems.

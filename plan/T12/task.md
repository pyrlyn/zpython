---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T12. Insert and check reference counts

Counting is a compiler pass, not something each code generator does its own way.

Phase: 1, Frontend and MIR. Depends on: [T11](../T11/task.md).

## Work

- A pass that inserts retain and release from the ownership of each value, on normal and error paths.
- Python's lifetimes: a local lives until it is rebound, deleted or the function returns. Release earlier only a value whose destruction cannot run user code.
- A debug runtime that finds double release, use after free and leaks, and names the allocation site.

## Done when

- The verifier accepts the output for every example and rejects it when one retain or release is removed.
- A test object with a destructor dies exactly where PLAN.md §5.4 says, on normal and error paths.
- A run with the debug runtime ends with no live objects except immortal ones.

Check: `zig build test-rc`, which includes the mutation test.

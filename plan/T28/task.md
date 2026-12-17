---
status: todo
priority: P1
complexity: 4
readiness: 0%
agent:
---

# T28. Remove redundant counts

Counting is the main cost that both modes share.

Phase: 3, Memory modes. Depends on: [T26](../T26/task.md), [T27](../T27/task.md).

## Work

- Remove retain and release pairs, borrow arguments, and move values at their last use where the lifetime rule of T12 allows it.
- Find objects that do not escape and place them in the frame.
- Reuse the memory of a dying object for the next one of the same size, where no weak reference can see it.
- `--rc-report` prints how many operations each pass removed.

## Done when

- The full test suite passes in all configurations with the debug runtime, with each pass on its own and with all of them.
- The workloads of T6 show the number of counts and the time before and after.

Check: `mise run test` with the debug runtime, and the committed numbers.

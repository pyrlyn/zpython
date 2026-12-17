---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T7. Spike: leaving optimised code through exit blocks

The JIT design avoids LLVM's experimental stack maps. If exit blocks are too costly, the plan has to change early.

Phase: 0, Foundations. Depends on: [T3](../T3/task.md), [T4](../T4/task.md).

## Work

- Write one loop by hand twice: baseline code through zjit that keeps its locals in a frame in memory, and optimised code through LLVM that keeps them in registers.
- Give the optimised code guards whose cold exits store the live values into the frame and continue in the baseline code at the matching point.
- Also enter the optimised loop from the baseline code in the middle of the run.
- Measure the code size and the time that 0, 5 and 20 guards per iteration cost.

## Done when

- A guard that fails in the middle of the loop gives the same result as baseline code alone, on both hosts.
- `docs/spikes/exits.md` reports the numbers and says go or no-go. If no-go, it names the replacement.

Check: `zig build test-spike-exits`, and the document is committed.

---
status: in progress
priority: P0
complexity: 4
readiness: 100%
agent: anthropic / claude-opus-5-6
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

## Plan

- `spikes/exits/exits.zig`: one loop, built through zjit as baseline code with its locals in a frame, and written as LLVM IR with its locals in registers. The binding gets a function that parses IR text, so the optimised code can be read in the source.
- An exit stores the locals, boxes the float, and returns the number of the place where the baseline code goes on. The baseline code has an entry that jumps to a place by its number. The same way back serves a call and an entry in the middle of the loop, and no stack grows.
- `zig build test-spike-exits` tries every guard at every iteration, and an entry at every iteration, against the baseline code alone. `zig build bench-exits` measures.

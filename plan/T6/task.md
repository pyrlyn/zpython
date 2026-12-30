---
status: in progress
priority: P0
complexity: 3
readiness: 100%
agent: anthropic / claude-opus-5-6
---

# T6. Spike: value representation and the cost of counting

The shape of a Python value reaches every part of the compiler and cannot change cheaply later.

Phase: 0, Foundations. Depends on: [T5](../T5/task.md).

[`spikes/value-cost`](../../spikes/README.md) already measured an integer loop and the cost of counts, by hand and on one machine. It did not measure floats, lists, attributes or NaN-boxing.

## Work

- Write four workloads by hand in Zig: an integer loop, a float loop, list building and sorting, and attribute access on small objects.
- Compare low-bit tagging (63-bit ints, floats on the heap) with NaN-boxing (floats inline, shorter ints).
- Measure the share of time spent on counts in both memory modes, and compare with the pinned CPython.

## Done when

- `docs/spikes/values.md` holds the method, raw numbers, hardware and a recommendation.
- It confirms PLAN.md §5.1 or proposes a change with data, for the owner to decide.

Check: the document and the benchmark sources are committed, and the numbers can be reproduced with one command.

## Plan

- `spikes/values`: one Zig program with the workloads written once, as the compiler would emit them for generic code, and compiled for both representations. It uses `runtime/memory.zig` and both archives of zgc, so counting, allocation and the collector are the real ones.
- The share of counts is the difference to the same program without the counts that a perfect compiler would leave out.
- `values.py` holds the same workloads in Python. It runs everything in turns, compares the results and prints the tables. `zig build bench-values` is the one command.
- Besides the four workloads, integers between 49 and 63 bits, which only tagging keeps out of the heap.

# T6. Spike: value representation and the cost of counting: done

Pull request: [#21](https://github.com/pyrlyn/zpython/pull/21).

## What was done

- `spikes/values/values.zig` has the four workloads, and a fifth with integers of up to 62 bits. Each is written once and compiled for three layouts of a value, with and without the counts that a perfect compiler would leave out. It uses `runtime/memory.zig` and zgc's `perceus` and `rc`.
- `spikes/values/workloads.py` has the same workloads in Python, and `compare.py` runs all of it, compares the results and prints the tables.
- [docs/spikes/values.md](../../docs/spikes/values.md) has the method, the numbers and the recommendation.

A layout that the task did not name was added, because floats on the heap were no faster than CPython: Ruby's, which keeps 63-bit integers and stores most floats in the word.

Looked at first: `spikes/value-cost` (T6 of the plan names it; it has integers and counts only, and its own objects instead of zgc's), and `runtime/memory.zig`, which is used as it is.

## Evidence for "Done when"

### `docs/spikes/values.md` holds the method, raw numbers, hardware and a recommendation

It does; every single time is in [results.tsv](../../spikes/values/results.tsv).

### It confirms PLAN.md §5.1 or proposes a change with data, for the owner to decide

It confirms the tagged 63-bit integer and proposes to store most floats in the word as well. PLAN.md §12 has the question. D9 itself is unchanged.

### Check: the numbers can be reproduced with one command

`mise exec -- zig build bench-values`, about a minute. The full run was repeated, and its medians in the float and integer loops were within 6% of the published ones.

`zig build test`, and so CI, compiles the program and tests that every layout keeps every integer and float.

## Open

- The owner decides on floats in the word before T10.
- zgc's pool is off in the tests of T5. Whoever builds the runtime for real programs turns it on.
- No measurement on Linux or x86-64.

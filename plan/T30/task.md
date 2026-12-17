---
status: todo
priority: P1
complexity: 4
readiness: 0%
agent:
---

# T30. Typed functions with unboxed values

This is where the large gains over CPython are.

Phase: 4, Types and AOT speed. Depends on: [T28](../T28/task.md), [T29](../T29/task.md).

## Work

- Compile a typed version of a function beside the generic one, for a limited number of argument types.
- `int` as a 64-bit value that moves to the heap form on overflow, `float` as a double, small tuples in registers.
- Lists that store ints or floats directly until another type arrives.
- Conversions between typed and generic code, on calls in both directions.

## Done when

- Integer overflow gives exact results in every position: arithmetic, loop counters, indexes and list elements.
- The numeric benchmarks are recorded beside CPython and Codon, with Codon's integer rule stated.
- Programs without annotations produce the same output with typed code on and off.

Check: `mise run test` with typed code on and off, and the committed numbers.

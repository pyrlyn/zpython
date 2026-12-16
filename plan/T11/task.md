---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T11. MIR data structures, verifier, printer and interpreter

Bugs in passes are cheapest to find when MIR can be checked and run without a code generator.

Phase: 1, Frontend and MIR. Depends on: [T10](../T10/task.md).

## Work

- Compact data structures in Zig, with a printer and a parser of the textual form.
- A verifier for types, dominance, error edges and ownership.
- A small reference interpreter, used only by tests, that calls the runtime through the same interface as compiled code. A small stand-in serves until T13.

## Done when

- Print, parse, print gives the same text for every example.
- A test shows that the verifier rejects each kind of mistake it claims to find.
- The interpreter runs the examples of `docs/mir.md`.

Check: `zig build test-mir`.

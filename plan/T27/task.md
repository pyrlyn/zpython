---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T27. ARC mode: find and report leaked cycles

ARC mode frees no cycles, so it must at least show where they are and cause none itself.

Phase: 3, Memory modes. Depends on: [T22](../T22/task.md), [T23](../T23/task.md).

## Work

- Make classes, modules and top-level functions immortal, and check that the runtime itself creates no cycles.
- `--arc-cycles=off|report|error`: at exit, report the leaked cycles with types, allocation sites and the attribute path.
- Decide and document what the `gc` module does in this mode.
- `docs/memory.md`: how the modes differ, common cycles and how to break them with `weakref`.

## Done when

- Raising and catching exceptions, recursive closures and class definitions leak nothing in a loop of one million rounds.
- The report names the right path for a parent and child, a closure and a generator cycle.
- Programs without cycles behave the same in both modes.

Check: `mise run test -- arc`, and a steady memory size in the loop test.

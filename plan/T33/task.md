---
status: todo
priority: P1
complexity: 3
readiness: 0%
agent:
---

# T33. Inline caches and type feedback

The baseline tier gets fast attribute access from this, and the second tier learns what to assume.

Phase: 5, JIT tiers. Depends on: [T24](../T24/task.md), [T25](../T25/task.md).

## Work

- A data record for each attribute, global, call and operator site. The code reads it; nothing patches code.
- Record the types and targets seen at each site, and how often loops and functions run.
- Versions on module dictionaries, so that a global or built-in name is a check and a load.

## Done when

- Attribute, global and method benchmarks are recorded before and after.
- Programs that rebind a built-in or patch a class in a loop match CPython.
- `--jit-stats` prints hit rates and the sites that see many types.

Check: `mise run test` with caches on and off, and the committed numbers.

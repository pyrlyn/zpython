---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T5. Bring up zgc in both memory modes

GC and ARC are one object contract with two linked libraries. This proves that before the object model depends on it.

Phase: 0, Foundations. Depends on: [T1](../T1/task.md).

## Work

- Pin zgc. Provide its host callbacks, and wrap `zgc.h` in a Zig interface for the runtime.
- Define two test types, one that cannot be in a cycle and one that can. Link the `perceus` collector for GC mode and `rc` for ARC mode.
- Write `docs/zgc.md`: the header bits, who may change them, immortal objects, and the missing hooks (finalizers, weak references, several threads, object lists).

## Done when

- Objects without cycles are freed at the last release in both modes.
- A garbage cycle is freed in GC mode and reported as leaked in ARC mode.
- Tests pass with zgc's leak check on, and a check at compile time rejects another `ZGC_API_VERSION`.

Check: `zig build test-gc -Dmemory=gc` and `-Dmemory=arc`.

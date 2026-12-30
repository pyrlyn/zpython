---
status: in progress
priority: P0
complexity: 3
readiness: 100%
agent: anthropic / claude-opus-5-6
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

## Execution plan

1. `build.zig.zon`: pin zgc by commit. `build.zig`: an option `-Dmemory=gc|arc` and a step `test-gc`, which links zgc's archive of `perceus` for `gc` and of `rc` for `arc`, with the leak check on. Without the option it runs both modes, and `test` includes it.
2. `runtime/memory.zig`: the host callbacks that zgc asks for, the parts of `zgc.h` that the runtime needs, and on top of them `retain`, `release`, immortal objects and the rule that keeps the collector away from immortal objects. A compile-time check of `ZGC_API_VERSION`.
3. `runtime/memory_test.zig`, written first: one type that cannot be in a cycle and one that can. Release without a cycle, a garbage cycle in each mode, a live cycle, immortal objects, collection without an explicit call, and a random graph compared with reachability.
4. A build step that compiles `runtime/memory.zig` against a zgc with another version and expects the error.
5. `docs/zgc.md`: the header bits, who may change them, immortal objects, the missing hooks and what each one blocks.

Check on macOS arm64 locally, on Linux x86-64 in CI.

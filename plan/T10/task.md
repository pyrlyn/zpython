---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T10. Specify MIR

MIR is the contract between the frontend, the passes and both code generators.

Phase: 1, Frontend and MIR. Depends on: [T6](../T6/task.md), [T7](../T7/task.md).

## Work

- Write `docs/mir.md`: types, blocks with parameters, operations, and the textual form.
- Specify the generic operations (binary operation, attribute, call, iteration), the typed ones (checked int, float) and the conversions between them.
- Specify ownership (owned, borrowed, uncounted), the error path of every operation that can raise, frame states and guards.
- For each operation, state how zjit and LLVM will lower it.

## Done when

- Six hand-written examples cover a loop, a call that raises, `try`/`finally`, a closure, a generator and a guarded typed loop.
- No operation depends on one code generator or on the memory mode.
- The owner has approved the document.

Check: review by the owner, and the examples become test inputs in T11.

---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T23. Generators, comprehensions and coroutines

Suspended functions need their own frames, and those frames must be visible to the collector.

Phase: 2, A running language. Depends on: [T20](../T20/task.md), [T21](../T21/task.md).

## Work

- A MIR pass that turns a generator into a state machine with a heap frame.
- `send`, `throw`, `close`, `yield from`, generator expressions and comprehensions.
- `async def`, `await`, `async for`, `async with` and asynchronous generators, without an event loop.
- Comprehensions compiled in place, without a hidden function call.

## Done when

- A generator dropped half-way runs its `finally` blocks when CPython would.
- A cycle through a suspended generator is collected in GC mode.
- Both code generators run the same state machine; neither uses LLVM's coroutine support.

Check: `mise run test -- generators` in all configurations.

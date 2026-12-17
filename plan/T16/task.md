---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T16. Containers and iteration

Lists and dictionaries carry most Python data, and their order and error behaviour are observable.

Phase: 2, A running language. Depends on: [T13](../T13/task.md).

## Work

- `list`, `tuple`, `dict` (compact and ordered), `set`, `frozenset`, `frozendict`, `range` and `slice`, with their iterators.
- The iteration protocol with a fast path for built-in iterators that creates no `StopIteration`.
- Errors for changes during iteration; safety when a comparison or hash method changes the container.
- A stable sort with the guarantees of CPython's.

## Done when

- Random sequences of operations match CPython, including iteration order and raised exceptions.
- Tests in which `__eq__` and `__hash__` mutate the container neither crash nor corrupt memory.
- A cycle through each container is found by the collector in GC mode.

Check: `mise run test-containers` in both memory modes.

---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T15. Strings and bytes

Strings are in every program, and their indexing rule is a trap for a UTF-8 runtime.

Phase: 2, A running language. Depends on: [T13](../T13/task.md).

## Work

- `str` as UTF-8 with an index built on first use and a fast path for ASCII; lone surrogates have to survive.
- `bytes`, `bytearray` and `memoryview`.
- The methods, slicing, formatting, f-strings, `%` formatting and codecs for UTF-8, ASCII, Latin-1 and UTF-16.
- Unicode tables of the version the pinned CPython uses.

## Done when

- Every method matches CPython on random text that mixes ASCII, two-byte, four-byte and surrogate code points.
- A loop over `s[i]` on a non-ASCII string takes linear time overall.

Check: `mise run test-strings`, a random comparison with CPython.

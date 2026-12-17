---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T14. Numbers

Exact integers and correct float text are visible in the output of almost every program.

Phase: 2, A running language. Depends on: [T13](../T13/task.md).

## Work

- `int` with a small form and a heap form of any size, `float`, `bool`, `complex` and `None`.
- Arithmetic, comparison, conversion, rounding and hashing as CPython does them.
- Text conversion and `format` specifications, with the limit on the length of int text.

## Done when

- Random operations on operands around 2**62, 2**63 and 2**64, and on numbers of thousands of digits, match CPython.
- `repr(float)` matches on one million random doubles.
- The big integer code reuses `std.math.big` unless a measurement in the PR shows why not.

Check: `mise run test-numbers`, a random comparison with CPython.

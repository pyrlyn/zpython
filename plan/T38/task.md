---
status: todo
priority: P1
complexity: 4
readiness: 0%
agent:
---

# T38. Text, data and time modules

Scripts and services depend on regular expressions, JSON and dates.

Phase: 6, Standard library and threads. Depends on: [T37](../T37/task.md).

## Work

- `_sre`, `_json`, `_struct`, `binascii`, `_datetime`, `_random`, `_bisect`, `_heapq`, `_csv`, `unicodedata`, `zlib` and `_hashlib`.
- Use the Python fallback in `Lib/` where one exists, until a measurement asks for a native version.
- Take third-party code only with the owner's approval.

## Done when

- The CPython tests for each module pass, or each failure is listed with a reason.
- `random` gives the same sequence as CPython for the same seed.

Check: `mise run test-stdlib -- text`.

---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T26. GC mode: cycles, finalizers and weak references

Python promises more about dying objects than zgc provides today.

Phase: 3, Memory modes. Depends on: [T22](../T22/task.md), [T23](../T23/task.md).

## Work

- Write down the order Python requires: weak reference callbacks, finalizers, a check for objects that came back to life, then destruction.
- Propose to zgc a hook between finding garbage and freeing it. Once the owner says yes, make it as a separate pull request in pyrlyn/zgc, and pin the result.
- `weakref` in full, `__del__`, and the `gc` module: `collect`, `enable`, `disable`, `callbacks`, `get_objects`, `freeze`.
- Collect on allocation thresholds, and at exit as CPython does.

## Done when

- Tests in which finalizers revive objects, raise, create new cycles and run a collection match CPython.
- A program that creates cycles for ten minutes keeps a steady memory size.
- Pause times and peak memory are recorded for `perceus` and `incremental`.

Check: `mise run test -- gc`, and the long run under the leak check.

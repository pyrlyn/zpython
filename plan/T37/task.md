---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T37. Core modules and the pure Python library

Most of the standard library is Python code that only needs a few native modules underneath.

Phase: 6, Standard library and threads. Depends on: [T25](../T25/task.md).

## Work

- Take `Lib/` from the pinned CPython release, unchanged, with its license and notices. Keep changes as separate overlay files with a reason for each.
- Overlays for `dataclasses` and `collections.namedtuple`: CPython's versions create code with `exec` and `eval`, which an AOT build does not have.
- Native `builtins`, `sys`, `_io`, `_codecs`, `_abc`, `_weakref`, `errno`, `time`, `math`, `_operator`, `_functools`, `_collections` and `itertools`.
- A table of every module: works, partly works or missing, produced by a script.

## Done when

- `import` works for every pure Python module whose native parts exist.
- Programs that use `dataclasses`, `enum`, `abc` and `namedtuple` match CPython in all configurations.
- The CPython tests of the modules in the list run, and their results are recorded.
- Text files, standard streams and buffering match CPython.

Check: `mise run test-stdlib`, which writes the table.

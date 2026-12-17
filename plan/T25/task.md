---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T25. Modules and imports

A program is more than one file, and importing runs code.

Phase: 2, A running language. Depends on: [T22](../T22/task.md).

## Work

- Packages, relative imports, `__init__.py`, `__main__.py`, circular imports, `sys.modules` and `sys.path`.
- In AOT mode, find all imports at build time and compile every module in; `--include` adds modules imported by a computed name.
- In JIT mode, load and compile from the file system; support `zpython run -m`.
- Explicit lazy imports of Python 3.15: the module loads at the first use of the name.
- `importlib.import_module`, and an error that names the missing module.

## Done when

- Module top levels run in the same order as in CPython, including in circular imports.
- Importing a module that was not built in gives `ModuleNotFoundError` with a hint to use `--include`.

Check: `mise run test -- imports` in all configurations.

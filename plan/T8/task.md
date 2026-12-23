---
status: todo
priority: P0
complexity: 2
readiness: 0%
agent:
---

# T8. Syntax trees from CPython's `ast`

The rest of the frontend needs exact syntax trees early. CPython's own parser gives them for the complete grammar at once, so the parser in Zig can wait until `eval` needs it (D5, T49).

Phase: 1, Frontend and MIR. Depends on: [T2](../T2/task.md).

## Work

- `src/frontend/ast_export.py`, a script run by the pinned CPython (AGENTS.md allows Python in scripts). It parses one file with `ast.parse` and writes the tree with every source position in a compact format that this task documents in `docs/ast-format.md`. It refuses any CPython other than the pinned language version.
- A reader in Zig that builds an AST with the same nodes as CPython's `ast`. The parser in Zig (T49) produces the same AST later, so nothing after this task depends on where the tree came from.
- An AST dump in the format of `ast.dump(include_attributes=True)`.
- Syntax errors from CPython with file, line, column and message, reported as zpython errors.
- The reader treats the script's output as untrusted input: bounds, nesting limits and errors instead of crashes.

## Done when

- The dump equals CPython's for every file in the pinned `Lib/`, apart from files that are meant to be invalid.
- Each file that CPython rejects is rejected too, on the same line, with CPython's message.
- Fuzzing the reader with damaged and truncated input for ten minutes finds no crash or hang.
- `zpython` says clearly that it needs the pinned CPython when that is missing.

Check: `mise run test-parser`, which compares with CPython over `Lib/`.

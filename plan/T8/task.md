---
status: in progress
priority: P0
complexity: 2
readiness: 100%
agent: anthropic / claude-opus-5-6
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

## Execution plan

1. `docs/ast-format.md`: a binary preorder format. Every node starts with the number of its class, 0 stands for `None`, integers are LEB128, strings and lists carry their length.
2. `src/frontend/ast_export.py`: `ast.parse` and one writer that follows `_fields`, so a node cannot be forgotten. Embedded in `zpython` and run as `python3.15 -I -S -c`, so nothing is installed next to the executable and a file named `ast.py` in the current directory is not imported.
3. `src/frontend/ast.zig`: one Zig type for each class, with CPython's names and field order. `ast_reader.zig` and `ast_dump.zig` walk these types by reflection.
4. Untrusted input: every list pays for its elements from a budget of the input's length, so memory stays proportional to the input; a depth limit; strings are checked; lists that belong together have equal lengths.
5. `ast.dump` needs Python's `repr` of strings, bytes, integers, floats and complex numbers, and the table of printable characters.
6. A developer command, `zpython ast <file>`, prints the dump, the syntax errors and the message about the missing CPython.
7. `test/parser.py` compares with CPython over the pinned `Lib/`, a file with every node class, every character and random numbers, and files with syntax errors. `mise run test-parser` runs it, and it is part of `test`.
8. `mise run fuzz-parser` damages exported trees for a given time; `test` runs a short, fixed part of it.

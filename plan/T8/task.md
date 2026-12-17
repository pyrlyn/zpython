---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T8. Tokenizer and parser

zpython needs its own frontend: JIT mode compiles at run time, and `eval` needs a parser in the process.

Phase: 1, Frontend and MIR. Depends on: [T2](../T2/task.md).

## Work

- A tokenizer with indentation, f-strings, encodings and exact source positions.
- A parser in Zig for the complete grammar of the pinned Python version, producing an AST with the same nodes as CPython's `ast`.
- An AST dump in the format of `ast.dump(include_attributes=True)`.
- Syntax errors with file, line, column and a message; nesting limits instead of stack overflow.

## Done when

- The dump equals CPython's for every file in the pinned `Lib/`, apart from files that are meant to be invalid.
- Each file that CPython rejects is rejected too, on the same line.
- Fuzzing the parser for ten minutes finds no crash or hang.

Check: `mise run test-parser`, which compares with CPython over `Lib/`.

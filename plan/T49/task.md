---
status: in progress
priority: P1
complexity: 4
readiness: 100%
agent: anthropic / claude-opus-5-6
---

# T49. Tokenizer and parser in Zig

zpython starts with CPython's parser (T8). `eval` needs a parser in the process, and an installed zpython must not need Python, so the parser in Zig has to exist before T36 and the first release (D5).

Phase: 5, JIT tiers. Depends on: [T8](../T8/task.md).

## Work

- A tokenizer with indentation, f-strings, encodings and exact source positions.
- A parser in Zig for the complete grammar of the pinned Python version, producing the same AST as the reader of T8.
- The AST dump of T8 for its output.
- `zpython build` and `zpython run` use this parser; the script of T8 stays only as the test reference.
- Syntax errors with file, line, column and a message; nesting limits instead of stack overflow.

## Done when

- The dump equals CPython's for every file in the pinned `Lib/`, apart from files that are meant to be invalid.
- Each file that CPython rejects is rejected too, on the same line.
- Fuzzing the parser for ten minutes finds no crash or hang.
- With no Python on `PATH`, `zpython run` still runs a program and `eval` works in it.

Check: `mise run test-parser`, which compares with CPython over `Lib/`.

## Execution plan

1. `src/frontend/tokenizer.zig`: the whole file into tokens at once, with CPython's rules for indentation, brackets, numbers and f-strings, and its errors. An error here comes before any error of the parser, as in CPython.
2. `src/frontend/parser.zig`: recursive descent over the tokens, which builds the tree of `ast.zig`. When it fails, a second run with the checks for likely mistakes finds the message, as in CPython.
3. `src/frontend/literals.zig` and `src/frontend/unicode.zig`: numbers, strings with escapes and `\N{...}`, and names in NFKC. The tables come from the pinned CPython by a script, like `printable.zig`.
4. `test/parser.py`: the library, the invalid files, and programs with random mistakes, all compared with CPython. The parser gets a fuzzing run of its own.
5. `zpython ast` and `zpython scopes` use the parser. There is no `run` and no `eval` yet.

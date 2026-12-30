# T49. Tokenizer and parser in Zig: done

`zpython ast` and `zpython scopes` parse Python without CPython. How it works, its limits and where it differs from CPython
are in [`docs/parser.md`](../../docs/parser.md).

## The conditions

1. **The dump equals CPython's for every file in the pinned `Lib/`, apart from files that are meant to be invalid.**
   `mise run test-parser`: 3447 files compared with CPython 3.15.3, 694 of them its library, 0 problems. The library
   that mise installs has no `test` package. The other files have every one of the 109 node classes, every character of
   Unicode, every name for `\N{...}` that CPython lists, and 40,000 numbers.
2. **Each file that CPython rejects is rejected too, on the same line.** `test/parser/snippets.txt` has 521 short programs,
   most of them wrong: the exception, the message, the line and the column are CPython's. 120,000 random damaged programs
   gave the same result, and the same line for each error; 7 had another message or column.
3. **Fuzzing the parser for ten minutes finds no crash or hang.** `mise run fuzz-parser`: 19,856,456 damaged files in 600 s, no crash, no hang
   and no memory over the limit; the slowest took 251 ms.
4. **With no Python on `PATH`, `zpython run` still runs a program and `eval` works in it.** Not checked: `zpython` has no
   `run` (T19) and no `eval` (T36) yet. What exists is checked: `test/parser.py` runs `zpython ast` with an empty `PATH`, and
   nothing in `zpython` starts another program any more. T36 depends on this task and tests `eval`.

## Found on the way

- CPython refuses `(a).b: int` but accepts `(a + b).c: int`. The random programs found it, not the library.
- CPython does not look for likely mistakes where a rule without such a look has been before, because it remembers results.
  Its messages can only be matched by remembering the same ones.
- Reading the names for `\N{...}` anew for each string made a small file with many of them slow. The fuzzer found it.

## Decisions

- The error `invalid syntax` alone would have met the conditions. CPython's own messages are here as well, because
  programs print them and `eval` returns them to programs.
- Encodings besides UTF-8, ASCII and Latin-1 are refused with a message, and there are no `SyntaxWarning`s.
- `ast_export.py` and `ast_reader.zig` of T8 stay, as the task says. Only the fuzzer uses them now, so they can go when T10
  has tests of its own.

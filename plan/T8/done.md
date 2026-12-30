# T8. Syntax trees from CPython's `ast`: done

`zpython ast <file>` prints the tree that CPython's parser makes. The format between CPython and zpython is in
[`docs/ast-format.md`](../../docs/ast-format.md).

## The conditions

1. **The dump equals CPython's for every file in the pinned `Lib/`.** `mise run test-parser`: 723 files compared with
   CPython 3.15.3, 694 of them its library, 109 node classes, 0 problems. The other files are `test/parser/grammar.py`,
   which has every node class, and generated ones with all 1,114,112 characters and 40,000 numbers. The library that mise
   installs has no `test` package, so it has no intentionally invalid file either.
2. **Files that CPython rejects are rejected on the same line with CPython's message.** 19 files in
   `test/parser/invalid`: exit code 1, and the exception, the message, the line and the column are CPython's. They include
   a wrong encoding, a null byte, and a source too deep for CPython's own parser.
3. **Ten minutes of fuzzing.** `zig build fuzz-parser` for 600 seconds: 123,765,479 damaged trees and no crash. The
   reader accepted 6,637,724 as a tree and 3,638,644 as a syntax error, and refused the rest; the slowest took 103 ms.
   Seed 1798591362587793000.
4. **`zpython` says that it needs the pinned CPython.** Without `python3.15` on `PATH`:
   `zpython: needs CPython 3.15 to parse Python, and there is no "python3.15" on PATH; install it, ...`, exit code 2. The
   script refuses another version itself. `test/parser.py` checks both, and a CPython that crashes or writes something else.

## Found on the way

- The first fuzzing run stopped at once: `std.unicode.wtf8ValidateSlice` of Zig 0.17.1 accepts the 2048 overlong sequences
  from E0 80 80 to E0 9F BF, which `wtf8Decode` rejects. The reader checks strings by decoding them instead.
- The comparison notices mistakes: with two node classes swapped 373 files fail, with one wrong character in the table of
  printable characters 52, with a wrong threshold for exponents 2, and with a constant column 12.

## Decisions

- A tree may nest 1000 levels. CPython accepts more; the deepest file of its library has 34. zpython refuses deeper code
  with its place, and every later pass can recurse over the tree.
- `zpython ast` is a new command that the plan does not name. It is for work on zpython; it can become an option of
  `zpython build` when T18 adds `--emit`.
- Errors of `compile` that `ast.parse` does not report, such as `return` outside a function, belong to T9 and T10.

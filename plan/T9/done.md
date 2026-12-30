# T9. Scopes and symbol tables: done

`zpython scopes <file>` prints what each name of a file means. The rules and the output are in
[`docs/scopes.md`](../../docs/scopes.md).

## The conditions

1. **The classification of each name equals that of `symtable` for every function and class in `Lib/`.**
   `mise run test-scopes`: 1880 files compared with CPython 3.15.3, 694 of them its library, 0 problems. The
   comparison covers every scope and every name of a file with its flags, not only functions and classes. The other files
   are the programs of `test/scopes`, `test/parser/grammar.py` and 1000 random programs, the same ones each time. 40,000
   other random programs had no problem either. The library that mise installs has no `test` package.
2. **Errors are reported on the right line.** `test/scopes/invalid.txt` has 133 programs with at least one for each message
   in `scopes.zig`: the exception, the message, the line and the column are CPython's. Random programs compare errors too.

Variables that can be read before assignment are marked by `src/frontend/unbound.zig`. In the library it marks 911 variables,
and among them are all 310 that CPython's compiler checks.

## Found on the way

- CPython merges the names of a list, set or dict comprehension into the scope around it while it goes through the inner
  scopes, so a later annotation in a class sees them. The random programs found this and six other mistakes in zpython that
  the library did not show.
- CPython 3.15.3 crashes in `compile` on one of the first 8000 random programs, so `test/scopes.py` runs CPython's compiler
  in a process of its own for those.
- The comparison notices mistakes: each of six rules removed one at a time gave at least one problem. For two of them the
  programs did not cover the rule at first, and `test/scopes/valid.txt` now does.

## Decisions

- `zpython scopes` is a new command that the plan does not name, for work on zpython like `zpython ast`.
- `await` outside a function and asynchronous comprehensions are checked here, because CPython does it here. `return` and
  `yield` outside a function, and `break` and `continue` outside a loop, are for T10.
- The marks for variables without a value come from one walk over each function. It can mark a variable that always has a value,
  mostly where a loop or a handler follows a deletion. T10 can remove a check that its own analysis proves unnecessary.

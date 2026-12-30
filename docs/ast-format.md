---
title: Syntax tree format
aliases:
  - ast-format
tags:
  - zpython
  - spec
---

# Syntax tree format

How [ast_export.py](../src/frontend/ast_export.py), run by CPython, hands a syntax tree to zpython
([T8](../plan/T8/task.md), D5). It is a private format between two files of one zpython build:
nothing stores it, and both sides change together. The parser in Zig (T49) will make it a test tool.

## The call

`zpython` has the script inside and runs

```
python3.15 -I -S -c <script> <language version> <file>
```

- `python3.15`, the name with the pinned language version, is looked up on `PATH`. The script
  checks the version again and refuses anything but CPython of that version.
- `-I` keeps modules of the current directory and `PYTHON*` variables out: a file named `ast.py`
  next to the program must not replace CPython's.
- The tree goes to stdout. Warnings of CPython about the file go to stderr, and zpython passes them on.
- Exit code 0 means that stdout holds a result, which can be a syntax error. Exit code 2 means that
  the script has written the reason to stderr: another Python, or a file that cannot be read.

## Encoding

Preorder, without padding, without offsets, and without names of nodes or fields.

| Item | Encoding |
|---|---|
| number | unsigned LEB128, at most 32 bits |
| text | its length in bytes as a number, then UTF-8 |
| `None` in place of a node or a string | the byte 0 |
| string | its length in bytes plus 1 as a number, then UTF-8 |
| list | its length as a number, then the elements |
| node | the number of its class, one byte; the four numbers `lineno`, `col_offset`, `end_lineno` and `end_col_offset` if the class has them; then its fields in the order of `_fields` |
| `int` fields: `level`, `simple`, `is_async`, `is_lazy`, `conversion` | a number; `conversion` is 0 where CPython has -1 |
| literal: `value` of `Constant` and `MatchSingleton` | a byte for the kind and what follows it, see below |

A field `type_comment` and the field `type_ignores` are left out: `ast.parse` fills them only when it
is asked for type comments.

The number of a class is its place, from 1, in its group: the statements, the expressions, the
patterns, the type parameters, the contexts and the four kinds of operators in the order of CPython's
grammar of the tree, and 1 for a class alone in its group, such as `arguments`. The lists are `GROUPS`
in `ast_export.py` and, in the same order, the types of [ast.zig](../src/frontend/ast.zig).

| Kind | Literal | What follows |
|---|---|---|
| 1, 2, 3, 4 | `None`, `True`, `False`, `...` | nothing |
| 5 | `int` | the length as a number, then the magnitude, least significant byte first, no zero byte at the end |
| 6 | `float` | 8 bytes, IEEE 754, little-endian |
| 7 | `complex` | the imaginary part, like `float`; a literal has no real part |
| 8 | `str` | text, in which a surrogate is encoded like any other character |
| 9 | `bytes` | the length as a number, then the bytes |

A literal is never negative and never NaN: `-1` is an operator and a literal.

## The file

The bytes `ZPYAST`, the format version 1, then one of

| Byte | What follows |
|---|---|
| 1 | the node `Module` |
| 2 | why there is no tree: the name of the exception and its message as texts, then the line and the column as numbers, both from 1, the column in characters; 0 where CPython knows none |

and nothing after it.

## What the reader checks

[ast_reader.zig](../src/frontend/ast_reader.zig) does not trust its input. Anything that this note
does not allow is the error `InvalidTree`, and besides:

- **Memory** is proportional to the input. Every element of a list takes at least one byte, so all
  lists together may not claim more elements than the input has bytes. Without this, nested lists
  that each claim the rest of the input would ask for gigabytes.
- **Depth** is at most 1000 nodes. CPython accepts more, such as a sum of 2000 terms; zpython refuses
  it with the place of the first node that is too deep. Reading and dumping a tree of that depth
  takes between 512 KiB and 1 MiB of stack in a debug build (macOS, arm64). The deepest tree in the
  library of CPython 3.15.3 has 34 levels.
- **Lists that belong together** have the same length: `keys` and `values` of `Dict`, `ops` and
  `comparators` of `Compare`, and the like. Later code can index one by the other.

The reader does not check what only the grammar rules out, such as a function without a body or a
call as the target of an assignment.

`mise run fuzz-parser` damages trees and reads them for ten minutes; every test run does so 200,000
times ([[Build#Test]]).

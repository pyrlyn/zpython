---
title: Parser
aliases:
  - parser
tags:
  - zpython
  - spec
---

# Parser

How zpython turns the bytes of a Python file into a syntax tree ([T49](../plan/T49/task.md), D5). It
accepts what CPython 3.15 accepts, gives the same tree with the same positions, and reports a mistake
with CPython's words at CPython's place. `zpython ast <file>` shows the result ([[Usage]]).

## The way through

1. [source.zig](../src/frontend/source.zig) finds the encoding (a byte order mark, a comment such as
   `# coding: latin-1`, else UTF-8), decodes the file and makes every line end with `\n`.
2. [tokenizer.zig](../src/frontend/tokenizer.zig) reads all tokens at once, up to the end or the first
   mistake. The text and the expressions of an f-string are tokens too.
3. [parser.zig](../src/frontend/parser.zig) builds the types of [ast.zig](../src/frontend/ast.zig) by
   recursive descent. [literals.zig](../src/frontend/literals.zig) works out numbers and strings,
   [unicode.zig](../src/frontend/unicode.zig) normalizes names.

## Mistakes

As in CPython, a file is parsed again if it does not parse. Only this second run looks for likely
mistakes, such as a missing comma, so correct files pay nothing for the messages. If it finds none,
the error is `invalid syntax` at the furthest token of the first run.

The second run tries the rules in the order of CPython's grammar, because that order decides which of
several mistakes is reported. It also has to remember the same results: CPython does not look for a
mistake where a rule without such a look has been before.

A mistake that the tokenizer finds counts only when the parser gets there. Until then, the tokens in
front of it can have a mistake of their own.

## Limits

- **Depth** is at most 1000 nested nodes, instead of a stack overflow. CPython accepts more in some
  places; zpython reports the place that is too deep. Brackets, indentation and nested f-strings have
  CPython's own limits.
- **Memory** is proportional to the file: `ast_fuzz.zig` allows 1024 bytes for each byte of source
  and 8 MiB on top.

## Differences from CPython

- **Encodings**: UTF-8, ASCII and Latin-1, with their other names. CPython knows many more, such as
  `cp1252`; zpython reports `unknown encoding`.
- **Warnings**: zpython does not print a `SyntaxWarning`, such as the one for `"\d"`.
- **Messages**: with several mistakes in one place, zpython can report another one than CPython. In
  the last 120,000 random damaged programs, 7 had another message or column and none another result. A known one is a mistake in a dictionary inside a dictionary that follows an expression,
  `1 {a: {b: *c}}`.

## Tables

`unicode_tables.bin` and `unicode_names.bin` come from the pinned CPython, so that both know the same
version of Unicode. [unicode.py](../src/frontend/unicode.py) writes them.

## Tests

`mise run test-parser` compares with CPython and `mise run fuzz-parser` looks for crashes and hangs.
[[Build]] says over which files.

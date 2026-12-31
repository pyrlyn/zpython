---
title: Remaining work
tags:
  - zpython
  - plan
---

# Remaining work

What is left to do, as of 2026-12-31. [PLAN.md](../PLAN.md) and the cards in [plan/](../plan/) stay
the record of detail; this note groups them and says when each group is done.

The foundations are finished: the toolchain, the test harness against CPython, the bindings to LLVM,
zjit and zgc, the measurements of values and exits, name scopes, and a parser for Python 3.15 in
Zig. The compiler itself does not exist yet. There is no MIR, no code generation, and no `build` or
`run` command. Tasks T1 to T9 and T49 are closed; T10 to T48 are open.

## P1: a running language

- [ ] **Specify and build MIR (T10 to T12).** One form of a program for both code generators and
  both memory modes. Done when the owner has approved the document, a verifier and an interpreter
  run its examples, and reference counts are inserted and checked. Source:
  [T10](../plan/T10/task.md), [T11](../plan/T11/task.md), [T12](../plan/T12/task.md).
- [ ] **Build the object model and lower Python to MIR (T13 to T17).** Types, numbers, strings and
  containers that behave as in CPython. Done when the runtime tests pass in both memory modes and
  programs lower to generic MIR. Source: [T13](../plan/T13/task.md), [T17](../plan/T17/task.md).
- [ ] **Run the language ahead of time and in the JIT (T18 to T25).** Executables first, then the
  zjit tier, then exceptions, calls, classes, generators and imports. Done when the test programs
  match CPython in all four configurations. Source: [T18](../plan/T18/task.md),
  [T19](../plan/T19/task.md), [T25](../plan/T25/task.md).

## P2: planned scope

- [ ] **Make both memory modes correct and cheap (T26 to T28).** Done when finalizers and weak
  references match CPython in GC mode, ARC mode reports leaked cycles, and redundant counts are
  removed. Source: [T26](../plan/T26/task.md), [T27](../plan/T27/task.md),
  [T28](../plan/T28/task.md), gaps in [[zgc]].
- [ ] **Make typed code and the JIT fast (T29 to T36).** Done when typed functions work with unboxed
  values, and the JIT has inline caches, an optimizing tier and `eval`. Source:
  [T29](../plan/T29/task.md), [T33](../plan/T33/task.md), [T34](../plan/T34/task.md).
- [ ] **Cover the standard library and threads (T37 to T41).** Done when scripts that use text,
  time, files, threads and `asyncio` run. Source: [T37](../plan/T37/task.md),
  [T40](../plan/T40/task.md), [T41](../plan/T41/task.md).
- [ ] **Harden and release (T44 to T48).** Done when a score from CPython's own tests is public,
  fuzzing and benchmarks run, and the first release installs on a clean machine. Source:
  [T44](../plan/T44/task.md), [T48](../plan/T48/task.md).

## P3: later

- [ ] **Run module top levels at build time (T42).** Source: [T42](../plan/T42/task.md).
- [ ] **Decide how to support C extensions (T43).** Source: [T43](../plan/T43/task.md).

## Decisions that work waits for

[PLAN.md, section 12](../PLAN.md#12-open-questions) lists five open questions with their defaults.
The one about floats inside the word is needed first, by T10. The name is needed before T48. The
changes proposed for zjit ([[zjit#Changes to propose in zjit]]) and for zgc
([[zgc#Changes to propose to zgc]]) each need an approval before work on them starts.

## In progress

No plan task has an open pull request. [#9](https://github.com/pyrlyn/zpython/pull/9) is a backup of
a working copy with an experiment for CI.

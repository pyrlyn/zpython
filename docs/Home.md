---
title: zpython documentation
aliases:
  - Home
tags:
  - zpython
  - moc
---

# zpython documentation

zpython is a compiler from Python to native code, written in Zig. It is at an early stage: the
build, the command line and CI exist, the compiler does not yet. This note is the map of the
vault. The repository root is the vault; notes live in `docs/`.

## Start here

- [[Overview]]: what the project is, what exists today and what is planned.
- [[Usage]]: the commands the executable has today.
- [[Build]]: toolchain, build, test, formatting and CI.

## Design

- [[Architecture]]: what is built today and the planned pipeline.
- [[parser|Parser]]: how zpython reads a Python file, and where it differs from CPython.
- [[ast-format|Syntax tree format]]: how CPython hands a syntax tree to the tests.
- [[scopes|Scopes]]: how zpython decides what a name means.
- [[LLVM]]: the binding to LLVM, and whether to share it with zgo and zrust.
- [[zjit]]: what the first JIT tier needs from zjit, its gaps, and the changes to propose there.
- [[zgc]]: how the two memory modes use zgc, the object header, and what zgc lacks for Python.
- [[values|Values and counts]]: three layouts of a value and the cost of counting, measured (T6).
- [[exits|Exits from optimised code]]: how the JIT leaves a loop when a guard fails, and what guards cost, measured (T7).
- [[Modules]]: what each directory and file of the repository holds.
- [PLAN.md](../PLAN.md): the design, the decisions, the open questions, the phases and the list
  of tasks. It is the source of truth for the design.
- [[remaining-work|Remaining work]]: what is still open, by priority, with links to the task cards.
- [plan/](../plan/): one folder for each task (`task.md`, and `done.md` once it is closed).

## Research

- [[RESEARCH]]: prior art, why Python is hard to compile, and the reasons for the design.
- [[BACKENDS]]: comparison of LLVM ahead of time, LLVM's JIT and zjit as code generators, with
  measurements.
- [spikes/README.md](../spikes/README.md): the experiments behind the numbers, and their results.
- [spikes/backends/README.md](../spikes/backends/README.md): the experiment behind [[BACKENDS]].

## Repository files

- [README.md](../README.md): short introduction.
- [AGENTS.md](../AGENTS.md): the rules of the repository, including how documentation is kept.
- [AGENT_PROMPT.md](../AGENT_PROMPT.md): the workflow for working through the plan task by task.
- [toolchain.md](../toolchain.md): the pinned tools and where each version is written.
- [LICENSE](../LICENSE): Apache License 2.0.

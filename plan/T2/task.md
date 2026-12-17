---
status: todo
priority: P0
complexity: 2
readiness: 0%
agent:
---

# T2. Differential test harness against CPython

CPython is the reference for almost every task, so comparing with it has to be cheap.

Phase: 0, Foundations. Depends on: [T1](../T1/task.md).

## Work

- Run each `test/run/*.py` under the pinned CPython and under zpython. Compare stdout, exit code and the type of an uncaught exception; compare stderr where a test asks for it.
- A configuration matrix: `build` and `run`, each with `--memory=gc` and `--memory=arc`. Configurations that do not exist yet are listed as absent, not as passed.
- Directives in leading comments: `unsupported: <reason>`, `differs: <reason>`, expected exit code.
- Parallel runs, a time limit per test, a name filter and the failing command line in the summary.

## Done when

- Wrong output, wrong exit code, a crash and a hang are reported as different failures, shown by tests of the harness itself.
- A test marked `unsupported` fails when it starts to pass.
- `mise run test -- <filter>` runs one program in every available configuration.

Check: the harness's own tests, run by `mise run test`.

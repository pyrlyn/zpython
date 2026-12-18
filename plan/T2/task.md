---
status: in progress
priority: P0
complexity: 2
readiness: 100%
agent: anthropic / claude-fable-5-2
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

## Execution plan

The harness is a Python script without third-party modules, run by the pinned CPython (AGENTS.md allows Python for tests and scripts).

1. `test/differential_test.py`: the harness's own tests, written first. They run the harness on temporary programs with `test/fake_zpython.py`, a stand-in whose behaviour each test chooses: match CPython, wrong stdout, wrong exit code, crash, hang, refuse. They cover each kind of failure, the directives, absent configurations, the filter and the failing command line.
2. `test/differential.py`: the harness.
   - It reads the directives `# unsupported: <reason>`, `# differs: <reason>`, `# exit: <n>` and `# compare: stderr` from the leading comments. An unknown or malformed directive is a failure.
   - It runs the program under CPython, then under each available configuration, in parallel across programs. Each run has a time limit, is killed with its process group, and has a limit on the output that is kept.
   - It compares stdout, the exit code, the type of an uncaught exception, and stderr when asked.
   - The configurations and their command lines are two tables. A configuration is available when `zpython help` lists its command; the others are printed as absent.
   - The summary gives each failure with its kind and command line.
3. `test/run/`: the first programs, which CPython alone checks until `zpython build` and `zpython run` exist.
4. `build.zig` runs the harness's tests and the harness as parts of `zig build test`, and passes the arguments after `--` to the harness. `mise.toml` forwards them, so that `mise run test -- <filter>` works.
5. Verify with `mise run ci` locally and on both CI hosts, then write `done.md`.

The task text leaves several points open. The owner asked for the most conservative reading of each; the pull request and `done.md` list them as assumptions.

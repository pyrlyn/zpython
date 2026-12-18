# T2. Differential test harness against CPython: done

Pull request: [#6](https://github.com/pyrlyn/zpython/pull/6).

## What was done

- `test/differential.py`, the harness. It is a Python script without third-party modules and runs under the pinned CPython, which is also the reference. For each program of a directory it:
  - reads the directives from the leading comments: `# exit: <n>`, `# compare: stderr`, `# unsupported: <reason>`, `# differs: <reason>`;
  - runs the program under CPython, then under each available configuration, several programs at a time (`--jobs`);
  - compares stdout, the exit code and the type of an uncaught exception, and stderr when the program asks for it;
  - prints each failure with its kind and the command line that reproduces it, then the absent configurations and the counts.
- Every command has a time limit (`--timeout`, 10 seconds by default), runs in its own process group, which is killed afterwards, and has at most 1 MiB of each stream kept.
- The configurations are a table (`CONFIGURATIONS`), and so are their command lines (`COMMAND_LINES`).
- `test/differential_test.py`, the harness's own tests (26), and `test/fake_zpython.py`, the stand-in for zpython that they use.
- `test/run/hello.py`, `exit_code.py` and `uncaught_exception.py`, the first programs.
- `build.zig`: `zig build test` runs the harness's tests and then the harness on `test/run` with the zpython it has just built. The arguments after `--` go to the harness. `mise.toml` forwards them.
- `AGENTS.md` names the filter and points to the directives.

Reused: `subprocess`, `threading`, `concurrent.futures`, `argparse` and `unittest` from the pinned CPython. zgo and zrust have no harness of this kind to take; nothing was copied. No third-party dependency was added.

## Evidence for "Done when"

Local runs are on macOS 27 arm64. CI: see "Check" below.

The tests were written first. Before the harness existed they failed with `ModuleNotFoundError: No module named 'differential'`.

### Wrong output, wrong exit code, a crash and a hang are reported as different failures, shown by tests of the harness itself

The test `test_wrong_output_wrong_exit_code_crash_and_hang_are_different_failures` gives each of the four configurations a different fault and expects four different reports. The same run by hand, with the stand-in:

```
$ FAKE_ZPYTHON='{"commands":["build","run"],"build-gc":"stdout","build-arc":"exit","run-gc":"crash","run-arc":"hang","pid_file":"/dev/null"}' \
    python3 test/differential.py --timeout 2 --zpython test/fake_zpython.py test/run hello | grep -v command
FAIL hello [build-gc]: stdout: expected 'hello\n', got 'something else\n'
FAIL hello [build-arc]: exit code: expected 0, got 7
FAIL hello [run-gc]: crash: killed by SIGSEGV
FAIL hello [run-arc]: hang: no result within 2 s
programs: 1, comparisons with zpython: 4 (0 passed, 0 refused as unsupported, 4 failed)
```

Other kinds, each with a test: `exception` (another type of uncaught exception), `stderr` (only with `# compare: stderr`), `build` (the build command fails), `output limit`, `reference` (CPython itself does not behave as the test says), `directive`, `unexpected pass`, `disagreement` and `stale marker`. `test_a_failure_names_its_command_line` checks the command line, and `test_a_hang_is_killed_with_the_processes_it_started` checks that nothing survives a hang.

### A test marked `unsupported` fails when it starts to pass

`test_unsupported_fails_when_one_configuration_starts_to_pass`: three configurations refuse the program and one passes; the result is `FAIL later [build-arc]: unexpected pass: the program passes; remove `unsupported`` and exit code 1. When the rule is removed from the harness (an unexpected pass counted as a refusal), this test fails, and only this one: `FAILED (failures=1)`.

`test_unsupported_tolerates_a_refusal` and `test_unsupported_tolerates_neither_a_crash_nor_a_hang_nor_a_wrong_answer` cover the rest of the marker.

### `mise run test -- <filter>` runs one program in every available configuration

```
$ mise run test -- hello
[test] $ zig build test -- hello
...
ref  hello: CPython only
absent configurations, not tested: build-gc, build-arc, run-gc, run-arc
WARNING: no zpython configuration is available. Programs that ran under CPython only: 1. Comparisons with zpython: 0.
```

The filter selects `hello` out of three programs. zpython has neither `build` nor `run` yet, so no configuration is available and the harness says so; this is the part of the point that only a later task can show with the real zpython. With the stand-in, which has all four:

```
$ FAKE_ZPYTHON='{"commands":["build","run"]}' python3 test/differential.py --zpython test/fake_zpython.py test/run hello
ok   hello: build-gc, build-arc, run-gc, run-arc
programs: 1, comparisons with zpython: 4 (4 passed, 0 refused as unsupported, 0 failed)
```

`test_a_filter_runs_one_program_in_every_available_configuration` checks the same, and `test_a_filter_that_matches_nothing_is_an_error` that `mise run test -- nothing` fails (`no program matches "nothing"`, exit code 2).

### Check: the harness's own tests, run by `mise run test`

```
$ mise run test
[test] $ zig build test --
..........................
----------------------------------------------------------------------
Ran 26 tests in 28.599s

OK
ref  exit_code: CPython only
ref  hello: CPython only
ref  uncaught_exception: CPython only
absent configurations, not tested: build-gc, build-arc, run-gc, run-arc
WARNING: no zpython configuration is available. Programs that ran under CPython only: 3. Comparisons with zpython: 0.
```

`mise run ci` passes locally, on macOS arm64.

CI run [50308247587](https://github.com/pyrlyn/zpython/actions/runs/50308247587), on commit `e44fe60`: "Linux x86_64" passed in 2m0s. The "macOS arm64" job had waited 13 minutes for a runner when this file was written and had not started, so CI does not confirm macOS here. The pull request shows the state of the checks.

## Assumptions

The task text leaves these points open. The owner asked for the most conservative reading of each, recorded here. The first five are the owner's wording of the readings; the rest were met during the work and follow the same rule.

1. **`differs: <reason>`.** The output is not compared with CPython, but every available configuration must agree with every other one, and none may crash, hang or fail to build. If every available configuration matches CPython, the test fails as a stale marker. The reason is mandatory.
2. **Expected exit code.** The directive is `# exit: <n>`, 0 by default. CPython itself must exit with `<n>`; otherwise the test is broken and fails as `reference`, so an accidental exception cannot pass silently. A program that ends with an uncaught exception therefore needs `# exit: 1`.
3. **`unsupported: <reason>`.** The test fails as soon as it passes in any available configuration. The marker tolerates only a clean refusal: a non-zero exit code, no signal, within the time limit. A crash, a hang, or a wrong answer with exit code 0 still fails. The reason is mandatory.
4. **Availability.** A configuration is available when `zpython help` lists its command (`build`, `run`). A listed configuration that then fails is a failure, never a skip. With none available the harness prints a warning: the programs ran under CPython only and no comparison was made. Nothing is counted as passed.
5. **Command lines.** `zpython build` is not defined before T18, so the command lines are provisional and in one table: `zpython build --memory=<m> -o <exe> <program>` followed by `<exe>`, and `zpython run --memory=<m> <program>`. The list of configurations is a second table, not fixed at four, because T17 names the MIR interpreter as a configuration.
6. **Type of an uncaught exception.** It is read from stderr in CPython's format: the first unindented line after the last `Traceback (most recent call last):`, or the last line of a syntax error report. So zpython is assumed to print tracebacks in that shape. The type of an exception group is not recognized and compares as "none" on both sides; `# compare: stderr` covers such a program.
7. **Directive syntax.** A directive is a comment `# name: value` among the leading comments and blank lines. Any such comment with an unknown name is a failure, and so are a repeated directive, a missing reason, and `unsupported` together with `differs`. A leading comment that is only one word and a colon, such as `# Note: ...`, is therefore rejected and has to be worded differently.
8. **Stderr.** The directive is `# compare: stderr`; the comparison is exact.
9. **Time limit.** "Per test" is read as: per program in one configuration, so the build command and the built program share one limit. CPython's run has its own. The default of 10 seconds is a guess until real compilations exist.
10. **Output limit.** More than 1 MiB on stdout or stderr is a failure of its own kind, for zpython and for CPython.
11. **Filter.** A filter selects the programs whose file name, without `.py`, contains it. Several filters select the union. A filter that matches nothing, and a directory without programs, are errors (exit code 2).
12. **Refusal by exit code only.** The harness does not check the text of a refusal, because no task has defined it yet.
13. **Environment.** Programs run with the environment and the working directory of the harness and with an empty stdin. Nothing is set to make hashing or locale deterministic; a later task that needs it has to decide it for CPython and zpython together.

## Left open

- No configuration exists yet, so `mise run test` compares nothing with zpython. The first of T17 and T18 that adds `run` or `build` to `zpython help` switches the comparison on without a change to the harness, and has to correct `COMMAND_LINES` if the command line differs.
- The three programs in `test/run` use `print`, `raise`, `SystemExit` and `ValueError`. A task that makes a configuration available before these work marks the programs `unsupported` with a reason.
- The harness's own tests take about 30 seconds, most of it starting Python processes.
- macOS and Linux only: the harness uses process groups and `os.waitid`.

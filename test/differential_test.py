"""Tests of the differential harness, run by `zig build test`.

Each test runs the harness on programs in a temporary directory, with
fake_zpython.py in the place of zpython.
"""

import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time
import unittest

import differential

HERE = pathlib.Path(__file__).resolve().parent
HARNESS = HERE / "differential.py"
FAKE = HERE / "fake_zpython.py"

HELLO = "print('hello')\n"
RAISES = "# exit: 1\nprint('before')\nraise ValueError('no')\n"


class HarnessTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        # Resolved, because the harness prints resolved paths.
        self.programs = pathlib.Path(scratch.name, "run").resolve()
        self.programs.mkdir()
        self.pid_file = pathlib.Path(scratch.name, "pids")

    def program(self, name, text):
        (self.programs / f"{name}.py").write_text(text)

    def harness(self, *arguments, commands=("build", "run"), behaviour=None, limit="20", zpython=FAKE):
        fake = {"commands": commands, "pid_file": str(self.pid_file), **(behaviour or {})}
        result = subprocess.run(
            [sys.executable, HARNESS, "--zpython", zpython, "--timeout", limit, self.programs, *arguments],
            env={**os.environ, "FAKE_ZPYTHON": json.dumps(fake)},
            capture_output=True,
            text=True,
            timeout=120,
        )
        self.assertEqual("", result.stderr if result.returncode < 2 else "")
        return result.returncode, result.stdout + result.stderr

    def test_a_program_that_matches_passes_in_every_configuration(self):
        self.program("hello", HELLO)
        code, output = self.harness()
        self.assertIn("ok   hello: build-gc, build-arc, run-gc, run-arc\n", output)
        self.assertIn("programs: 1, comparisons with zpython: 4 (4 passed, 0 refused as unsupported, 0 failed)\n", output)
        self.assertEqual(0, code)

    def test_wrong_output_wrong_exit_code_crash_and_hang_are_different_failures(self):
        self.program("hello", HELLO)
        behaviour = {"build-gc": "stdout", "build-arc": "exit", "run-gc": "crash", "run-arc": "hang"}
        code, output = self.harness(behaviour=behaviour, limit="5")
        self.assertIn("FAIL hello [build-gc]: stdout: expected 'hello\\n', got 'something else\\n'\n", output)
        self.assertIn("FAIL hello [build-arc]: exit code: expected 0, got 7\n", output)
        self.assertIn("FAIL hello [run-gc]: crash: killed by SIGSEGV\n", output)
        self.assertIn("FAIL hello [run-arc]: hang: no result within 5 s\n", output)
        self.assertIn("comparisons with zpython: 4 (0 passed, 0 refused as unsupported, 4 failed)\n", output)
        self.assertEqual(1, code)

    def test_a_failure_names_its_command_line(self):
        self.program("hello", HELLO)
        _, output = self.harness(behaviour={"run-arc": "stdout", "build-gc": "exit"})
        program = self.programs / "hello.py"
        self.assertIn(f"  command: {FAKE} run --memory=arc {program}\n", output)
        self.assertRegex(output, rf"  command: {FAKE} build --memory=gc -o (\S+/hello-build-gc) {program} && \1\n")

    def test_a_hang_is_killed_with_the_processes_it_started(self):
        self.program("hello", HELLO)
        self.harness(commands=["run"], behaviour={"*": "hang"}, limit="1")
        pids = [int(line) for line in self.pid_file.read_text().split()]
        self.assertEqual(2, len(pids))
        deadline = time.monotonic() + 10
        while pids and time.monotonic() < deadline:
            pids = [pid for pid in pids if alive(pid)]
            time.sleep(0.05)
        self.assertEqual([], pids)

    def test_too_much_output_is_a_failure_of_its_own(self):
        self.program("hello", HELLO)
        code, output = self.harness(commands=["run"], behaviour={"run-gc": "flood"})
        self.assertIn("FAIL hello [run-gc]: output limit: more than 1048576 bytes on stdout\n", output)
        self.assertEqual(1, code)

    def test_the_type_of_an_uncaught_exception_is_compared(self):
        self.program("raises", RAISES)
        code, output = self.harness(behaviour={"run-gc": "exception"})
        self.assertIn("FAIL raises [run-gc]: exception: expected ValueError, got KeyError\n", output)
        self.assertIn("(3 passed, 0 refused as unsupported, 1 failed)\n", output)
        self.assertEqual(1, code)

    def test_stderr_is_compared_only_when_the_test_asks(self):
        self.program("quiet", HELLO)
        self.program("strict", "# compare: stderr\n" + HELLO)
        code, output = self.harness(commands=["run"], behaviour={"run-gc": "stderr"})
        self.assertIn("ok   quiet: run-gc, run-arc\n", output)
        self.assertIn("FAIL strict [run-gc]: stderr: expected '', got 'one more line\\n'\n", output)
        self.assertEqual(1, code)

    def test_cpython_must_exit_with_the_expected_code(self):
        self.program("accident", "raise ValueError('not meant')\n")
        self.program("meant", "# exit: 3\nimport sys\nsys.exit(3)\n")
        code, output = self.harness()
        self.assertIn("FAIL accident: reference: CPython exited with 1, the test expects 0 (`# exit: <n>`)\n", output)
        self.assertIn(f"  command: {sys.executable} {self.programs / 'accident.py'}\n", output)
        self.assertIn("ok   meant: build-gc, build-arc, run-gc, run-arc\n", output)
        self.assertIn("programs: 2, comparisons with zpython: 4 (4 passed", output)
        self.assertIn("programs that failed outside a comparison: 1\n", output)
        self.assertEqual(1, code)

    def test_a_hang_under_cpython_is_a_broken_test(self):
        self.program("forever", "while True: pass\n")
        code, output = self.harness(limit="1")
        self.assertIn("FAIL forever: reference: hang: no result within 1 s\n", output)
        self.assertEqual(1, code)

    def test_unsupported_tolerates_a_refusal(self):
        self.program("later", "# unsupported: needs classes (T22)\n" + HELLO)
        code, output = self.harness(behaviour={"*": "refuse"})
        self.assertIn("ok   later: build-gc, build-arc, run-gc, run-arc (unsupported: needs classes (T22))\n", output)
        self.assertIn("comparisons with zpython: 4 (0 passed, 4 refused as unsupported, 0 failed)\n", output)
        self.assertEqual(0, code)

    def test_unsupported_fails_when_one_configuration_starts_to_pass(self):
        self.program("later", "# unsupported: needs classes (T22)\n" + HELLO)
        code, output = self.harness(behaviour={"*": "refuse", "build-arc": "match"})
        self.assertIn("FAIL later [build-arc]: unexpected pass: the program passes; remove `unsupported`\n", output)
        self.assertIn("(0 passed, 3 refused as unsupported, 1 failed)\n", output)
        self.assertEqual(1, code)

    def test_unsupported_tolerates_neither_a_crash_nor_a_hang_nor_a_wrong_answer(self):
        self.program("later", "# unsupported: needs classes (T22)\n" + HELLO)
        behaviour = {"build-gc": "crash", "build-arc": "hang", "run-gc": "stdout", "run-arc": "refuse"}
        code, output = self.harness(behaviour=behaviour, limit="5")
        self.assertIn("FAIL later [build-gc]: crash: killed by SIGSEGV\n", output)
        self.assertIn("FAIL later [build-arc]: hang: no result within 5 s\n", output)
        self.assertIn("FAIL later [run-gc]: stdout: expected 'hello\\n', got 'something else\\n'\n", output)
        self.assertIn("(0 passed, 1 refused as unsupported, 3 failed)\n", output)
        self.assertEqual(1, code)

    def test_differs_needs_the_configurations_to_agree_with_each_other(self):
        self.program("known", "# differs: prints its own answer\n" + HELLO)
        code, output = self.harness(behaviour={"*": "other"})
        self.assertIn("ok   known: build-gc, build-arc, run-gc, run-arc (differs: prints its own answer)\n", output)
        self.assertIn("(4 passed, 0 refused as unsupported, 0 failed)\n", output)
        self.assertEqual(0, code)

        code, output = self.harness(behaviour={"*": "other", "run-arc": "stdout"})
        self.assertIn(
            "FAIL known [run-arc]: disagreement: stdout: build-gc gives \"zpython's own answer\\n\", "
            "this gives 'something else\\n'\n",
            output,
        )
        self.assertEqual(1, code)

        code, output = self.harness(behaviour={"*": "other", "run-gc": "crash"})
        self.assertIn("FAIL known [run-gc]: crash: killed by SIGSEGV\n", output)
        self.assertEqual(1, code)

    def test_differs_is_stale_when_every_configuration_matches_cpython(self):
        self.program("known", "# differs: prints its own answer\n" + HELLO)
        code, output = self.harness()
        self.assertIn("FAIL known: stale marker: every configuration matches CPython; remove `differs`\n", output)
        self.assertEqual(1, code)

    def test_a_configuration_is_absent_when_help_does_not_list_its_command(self):
        self.program("hello", HELLO)
        code, output = self.harness(commands=["run"])
        self.assertIn("ok   hello: run-gc, run-arc\n", output)
        self.assertIn("absent configurations, not tested: build-gc, build-arc\n", output)
        self.assertIn("comparisons with zpython: 2 (2 passed", output)
        self.assertEqual(0, code)

    def test_without_any_configuration_nothing_is_reported_as_passed(self):
        self.program("hello", HELLO)
        code, output = self.harness(commands=[])
        self.assertIn("ref  hello: CPython only\n", output)
        self.assertIn("absent configurations, not tested: build-gc, build-arc, run-gc, run-arc\n", output)
        self.assertIn(
            "WARNING: no zpython configuration is available. "
            "Programs that ran under CPython only: 1. Comparisons with zpython: 0.\n",
            output,
        )
        self.assertNotIn("passed", output)
        self.assertEqual(0, code)

    def test_a_listed_configuration_that_fails_is_a_failure(self):
        self.program("hello", HELLO)
        code, output = self.harness(behaviour={"build-gc": "refuse", "run-arc": "refuse"})
        self.assertRegex(output, r"FAIL hello \[build-gc\]: build: exit code 2: zpython: \S+:1:1: unsupported: everything\n")
        self.assertIn("FAIL hello [run-arc]: exit code: expected 0, got 2; stdout: expected 'hello\\n', got ''\n", output)
        self.assertEqual(1, code)

    def test_a_filter_runs_one_program_in_every_available_configuration(self):
        self.program("hello", HELLO)
        self.program("other", HELLO)
        code, output = self.harness("hel")
        self.assertIn("ok   hello: build-gc, build-arc, run-gc, run-arc\n", output)
        self.assertNotIn("other", output)
        self.assertIn("programs: 1, comparisons with zpython: 4 (4 passed", output)
        self.assertEqual(0, code)

    def test_a_filter_that_matches_nothing_is_an_error(self):
        self.program("hello", HELLO)
        code, output = self.harness("hello", "nothing")
        self.assertIn('no program matches "nothing"', output)
        self.assertEqual(2, code)

    def test_a_directory_without_programs_is_an_error(self):
        code, output = self.harness()
        self.assertIn("no programs in", output)
        self.assertEqual(2, code)

    def test_a_zpython_that_cannot_list_its_commands_is_an_error(self):
        self.program("hello", HELLO)
        code, output = self.harness(zpython=self.programs / "missing")
        self.assertIn("cannot run", output)
        self.assertEqual(2, code)

    def test_encoding_declarations_are_not_harness_directives(self):
        self.program("cookie", "#!/usr/bin/env python3\n# coding: utf-8\n# exit: 0\n" + HELLO)
        self.program("bom", "\ufeff# exit: 1\nraise ValueError('no')\n")
        code, output = self.harness()
        self.assertEqual(0, code, output)
        self.assertIn("2, comparisons with zpython: 8 (8 passed", output)

    def test_timeout_must_fit_the_platform_thread_wait(self):
        self.program("hello", HELLO)
        for limit in ("inf", "1e100"):
            with self.subTest(limit=limit):
                code, output = self.harness(limit=limit)
                self.assertEqual(2, code, output)
                self.assertIn("--timeout must be positive and at most", output)

    def test_wrong_directives_are_failures(self):
        cases = {
            "unknown": ("# frob: x\n", 'line 1: unknown directive "frob"'),
            "reason": ("# unsupported:\n", "line 1: `unsupported` needs a reason"),
            "number": ("# exit: one\n", "line 1: `exit` needs a code from 0 to 255"),
            "range": ("# exit: 256\n", "line 1: `exit` needs a code from 0 to 255"),
            "compare": ("# compare: stdout\n", "line 1: `compare` accepts only `stderr`"),
            "twice": ("# exit: 1\n# exit: 1\n", "line 2: `exit` is given twice"),
            "both": ("# differs: a\n# unsupported: b\n", "`unsupported` and `differs` exclude each other"),
        }
        for name, (head, _) in cases.items():
            self.program(name, head + HELLO)
        code, output = self.harness()
        for name, (_, message) in cases.items():
            self.assertIn(f"FAIL {name}: directive: {message}\n", output)
        self.assertIn("programs: 7, comparisons with zpython: 0 ", output)
        self.assertEqual(1, code)

    def test_directives_end_with_the_leading_comments(self):
        self.program("hello", "#!/usr/bin/env python3\n# A plain comment.\n\n# exit: 0\nprint('hello')\n# frob: x\n")
        code, _ = self.harness()
        self.assertEqual(0, code)


class ExceptionTypeTest(unittest.TestCase):
    def test_the_type_is_read_from_the_last_traceback(self):
        chained = (
            "Traceback (most recent call last):\n"
            '  File "a.py", line 2, in <module>\n'
            "    1 / 0\n"
            "ZeroDivisionError: division by zero\n"
            "\n"
            "During handling of the above exception, another exception occurred:\n"
            "\n"
            "Traceback (most recent call last):\n"
            '  File "a.py", line 4, in <module>\n'
            "    raise pkg.Error\n"
            "pkg.Error\n"
            "A note added to the exception\n"
        )
        self.assertEqual("pkg.Error", differential.exception_type(chained.encode()))

    def test_a_syntax_error_has_no_traceback_line(self):
        text = '  File "a.py", line 1\n    x =\n       ^\nSyntaxError: invalid syntax\n'
        self.assertEqual("SyntaxError", differential.exception_type(text.encode()))

    def test_other_text_is_not_an_exception(self):
        for text in ("", "warning: careful\n", "Traceback (most recent call last):\n", "Traceback (most recent call last):\n  x\n1 + 1\n"):
            self.assertIsNone(differential.exception_type(text.encode()))


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


if __name__ == "__main__":
    unittest.main()

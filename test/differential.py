"""The differential test harness (PLAN.md, section 9).

Runs each program of a directory under CPython, which is the interpreter
that runs this script, and under every available configuration of zpython,
and compares stdout, the exit code and the type of an uncaught exception.

Directives are comments of the form `# name: value` before the first
statement of a program:

    # exit: <n>               CPython exits with <n>; the default is 0
    # compare: stderr         compare stderr as well
    # unsupported: <reason>   zpython must refuse the program
    # differs: <reason>       zpython differs from CPython on purpose

Exit code: 0 without failures, 1 with failures, 2 when the harness cannot run.
"""

import argparse
import concurrent.futures
import dataclasses
import os
import pathlib
import re
import shlex
import signal
import subprocess
import sys
import tempfile
import threading
import time

# The command lines of a configuration, in order; a configuration is
# available when `zpython help` lists the key. Provisional: T18 defines
# `zpython build`, and this table is the only place that has to follow it.
COMMAND_LINES = {
    "build": (
        ("{zpython}", "build", "--memory={memory}", "-o", "{executable}", "{program}"),
        ("{executable}",),
    ),
    "run": (("{zpython}", "run", "--memory={memory}", "{program}"),),
}

# Command and memory mode. A table, so that a later task can add a row.
CONFIGURATIONS = (("build", "gc"), ("build", "arc"), ("run", "gc"), ("run", "arc"))

# Bytes kept of each stream of a command; a program that prints without end
# must not exhaust the memory of the harness.
OUTPUT_LIMIT = 1 << 20

DIRECTIVES = ("exit", "compare", "unsupported", "differs")


class HarnessError(Exception):
    """The harness cannot do its work; no program is to blame."""


class DirectiveError(Exception):
    pass


@dataclasses.dataclass
class Directives:
    exit: int = 0
    stderr: bool = False
    unsupported: str | None = None
    differs: str | None = None


@dataclasses.dataclass
class Outcome:
    """What a sequence of commands did; the output is that of the last one."""

    commands: list
    # A hang, a crash or another reason why there is no result to compare.
    trouble: str | None = None
    # False when a command before the last one exited with an error.
    finished: bool = True
    code: int | None = None
    stdout: bytes = b""
    stderr: bytes = b""

    def command_line(self):
        return " && ".join(shlex.join(command) for command in self.commands)


@dataclasses.dataclass
class Failure:
    configuration: str | None
    text: str
    command_line: str


@dataclasses.dataclass
class Report:
    name: str
    configurations: list = dataclasses.field(default_factory=list)
    note: str = ""
    failures: list = dataclasses.field(default_factory=list)
    passed: int = 0
    refused: int = 0


def read_directives(program):
    found = {}
    with open(program, encoding="utf-8-sig", errors="replace") as file:
        for number, line in enumerate(file, 1):
            line = line.strip()
            if line and not line.startswith("#"):
                break
            match = re.fullmatch(r"#\s*(\w+)\s*:(.*)", line)
            if not match:
                continue
            name, value = match.group(1), match.group(2).strip()
            # A Python encoding cookie can have the same form as a harness directive.
            if number <= 2 and re.match(r"#\s*coding:[ \t]*[-\w.]+", line):
                continue
            if name not in DIRECTIVES:
                raise DirectiveError(f'line {number}: unknown directive "{name}"')
            if name in found:
                raise DirectiveError(f"line {number}: `{name}` is given twice")
            if name == "exit":
                if not (value.isascii() and value.isdigit() and len(value) <= 3 and int(value) <= 255):
                    raise DirectiveError(f"line {number}: `exit` needs a code from 0 to 255")
            elif name == "compare":
                if value != "stderr":
                    raise DirectiveError(f"line {number}: `compare` accepts only `stderr`")
            elif not value:
                raise DirectiveError(f"line {number}: `{name}` needs a reason")
            found[name] = value
    if "unsupported" in found and "differs" in found:
        raise DirectiveError("`unsupported` and `differs` exclude each other")
    return Directives(
        exit=int(found.get("exit", 0)),
        stderr="compare" in found,
        unsupported=found.get("unsupported"),
        differs=found.get("differs"),
    )


class Capture:
    """Reads a pipe to its end on a thread and keeps the first OUTPUT_LIMIT bytes."""

    def __init__(self, stream):
        self.data = bytearray()
        self.overflow = False
        self.thread = threading.Thread(target=self.read, args=(stream,), daemon=True)
        self.thread.start()

    def read(self, stream):
        with stream:
            while chunk := stream.read1(1 << 16):
                if len(self.data) + len(chunk) > OUTPUT_LIMIT:
                    # Keep reading, so that the command does not block on a full pipe.
                    self.overflow = True
                else:
                    self.data += chunk


def run_command(command, deadline, limit):
    try:
        process = subprocess.Popen(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            # Its own process group, so that everything it starts dies with it.
            start_new_session=True,
        )
    except OSError as error:
        return Outcome([command], trouble=f"not started: {error}")
    stdout, stderr = Capture(process.stdout), Capture(process.stderr)
    for capture in (stdout, stderr):
        capture.thread.join(max(0.0, deadline - time.monotonic()))
    # WNOWAIT leaves the process unreaped, which keeps its process group id
    # from being reused before the group is killed.
    while not (exited := os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOWAIT | os.WNOHANG)):
        if time.monotonic() >= deadline:
            break
        time.sleep(0.005)
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except OSError:
        pass  # Nothing is left of the group but the unreaped process.
    code = process.wait()
    for capture in (stdout, stderr):
        capture.thread.join(5)

    outcome = Outcome([command], code=code, stdout=bytes(stdout.data), stderr=bytes(stderr.data))
    if not exited:
        outcome.trouble = f"hang: no result within {limit:g} s"
    elif code < 0:
        outcome.trouble = f"crash: killed by {signal_name(-code)}"
    elif stdout.overflow or stderr.overflow:
        stream = "stdout" if stdout.overflow else "stderr"
        outcome.trouble = f"output limit: more than {OUTPUT_LIMIT} bytes on {stream}"
    return outcome


def signal_name(number):
    try:
        return signal.Signals(number).name
    except ValueError:
        return f"signal {number}"


def run_commands(commands, limit):
    """Runs commands until one fails; they share one time limit."""
    deadline = time.monotonic() + limit
    done = []
    for command in commands:
        outcome = run_command(command, deadline, limit)
        done.append(command)
        if outcome.trouble or outcome.code != 0:
            break
    outcome.finished = len(done) == len(commands)
    outcome.commands = done
    return outcome


def exception_type(stderr):
    """The type named by the last traceback in CPython's format, or None."""
    lines = [line for line in stderr.decode(errors="replace").splitlines() if line.strip()]
    try:
        start = len(lines) - lines[::-1].index("Traceback (most recent call last):")
        candidates = [line for line in lines[start:] if not line[0].isspace()][:1]
    except ValueError:
        # CPython reports a syntax error without the traceback line.
        candidates = lines[-1:] if lines and lines[0].startswith('  File "') else []
    match = re.match(r"([A-Za-z_][\w.]*)(?::|$)", candidates[0]) if candidates else None
    return match.group(1) if match else None


def show(output):
    text = repr(output.decode(errors="backslashreplace"))
    return text if len(text) <= 200 else text[:200] + "..."


def differences(outcome, expected, directives):
    """Each point where an outcome differs: what, the expected and the actual."""
    points = [
        ("exit code", expected.code, outcome.code, str),
        ("stdout", expected.stdout, outcome.stdout, show),
        ("exception", exception_type(expected.stderr), exception_type(outcome.stderr), str),
    ]
    if directives.stderr:
        points.append(("stderr", expected.stderr, outcome.stderr, show))
    return [(what, text(a), text(b)) for what, a, b, text in points if a != b]


def no_result(outcome):
    """Why an outcome cannot be compared, or None."""
    if outcome.trouble:
        return outcome.trouble
    if not outcome.finished:
        last_line = outcome.stderr.decode(errors="backslashreplace").strip().rpartition("\n")[2]
        return f"build: exit code {outcome.code}: {last_line[:200]}"
    return None


def judge_plain(outcomes, reference, directives):
    """The failure of each configuration, by name; None for a pass."""
    return {
        name: no_result(outcome)
        or "; ".join(
            f"{what}: expected {expected}, got {actual}"
            for what, expected, actual in differences(outcome, reference, directives)
        )
        or None
        for name, outcome in outcomes.items()
    }


def judge_unsupported(outcomes, reference, directives):
    """As judge_plain, with "refused" for a refusal, which is what the marker allows."""
    verdicts = {}
    for name, outcome in outcomes.items():
        different = differences(outcome, reference, directives)
        if outcome.trouble:
            verdicts[name] = outcome.trouble
        elif not outcome.finished or (different and outcome.code != 0):
            verdicts[name] = "refused"
        elif not different:
            verdicts[name] = "unexpected pass: the program passes; remove `unsupported`"
        else:
            verdicts[name] = "; ".join(f"{what}: expected {a}, got {b}" for what, a, b in different)
    return verdicts


def judge_differs(outcomes, directives):
    """As judge_plain, but each configuration is compared with the first sound one."""
    verdicts = {name: no_result(outcome) for name, outcome in outcomes.items()}
    sound = [name for name, verdict in verdicts.items() if verdict is None]
    for name in sound[1:]:
        verdicts[name] = "; ".join(
            f"disagreement: {what}: {sound[0]} gives {a}, this gives {b}"
            for what, a, b in differences(outcomes[name], outcomes[sound[0]], directives)
        ) or None
    return verdicts


def check_program(program, available, zpython, limit, scratch):
    report = Report(program.stem, [name for name, _ in available])
    try:
        directives = read_directives(program)
    except DirectiveError as error:
        report.failures.append(Failure(None, f"directive: {error}", ""))
        return report

    reference = run_commands([[sys.executable, str(program)]], limit)
    broken = reference.trouble
    if not broken and reference.code != directives.exit:
        broken = f"CPython exited with {reference.code}, the test expects {directives.exit} (`# exit: <n>`)"
    if broken:
        report.failures.append(Failure(None, f"reference: {broken}", reference.command_line()))
        return report

    outcomes = {}
    for name, commands in available:
        fields = {"zpython": zpython, "program": program, "executable": scratch / f"{program.stem}-{name}"}
        outcomes[name] = run_commands([[part.format(**fields) for part in command] for command in commands], limit)

    if directives.unsupported:
        report.note = f" (unsupported: {directives.unsupported})"
        verdicts = judge_unsupported(outcomes, reference, directives)
    elif directives.differs:
        report.note = f" (differs: {directives.differs})"
        verdicts = judge_differs(outcomes, directives)
        if outcomes and not any(verdicts.values()):
            if not any(differences(outcome, reference, directives) for outcome in outcomes.values()):
                text = "stale marker: every configuration matches CPython; remove `differs`"
                report.failures.append(Failure(None, text, reference.command_line()))
    else:
        verdicts = judge_plain(outcomes, reference, directives)

    for name, verdict in verdicts.items():
        if verdict is None:
            report.passed += 1
        elif verdict == "refused":
            report.refused += 1
        else:
            report.failures.append(Failure(name, verdict, outcomes[name].command_line()))
    return report


def listed_commands(zpython, limit):
    outcome = run_commands([[str(zpython), "help"]], limit)
    if outcome.trouble or outcome.code != 0:
        reason = outcome.trouble or f"exit code {outcome.code}"
        raise HarnessError(f"cannot run `{outcome.command_line()}`: {reason}")
    return set(re.findall(r"^  (\w+)", outcome.stdout.decode(errors="replace"), flags=re.MULTILINE))


def select(directory, filters):
    programs = sorted(directory.glob("*.py"))
    if not programs:
        raise HarnessError(f"no programs in {directory}")
    for name in filters:
        if not any(name in program.stem for program in programs):
            raise HarnessError(f'no program matches "{name}" in {directory}')
    return [p for p in programs if not filters or any(name in p.stem for name in filters)]


def main(arguments):
    parser = argparse.ArgumentParser(description="Compare zpython with CPython.")
    parser.add_argument("--zpython", required=True, type=pathlib.Path, help="the zpython executable")
    parser.add_argument("--timeout", type=float, default=10.0, help="seconds for a program in one configuration")
    parser.add_argument("--jobs", type=int, default=os.cpu_count() or 1, help="programs checked at a time")
    parser.add_argument("directory", type=pathlib.Path, help="the directory of the programs")
    parser.add_argument("filters", nargs="*", metavar="filter", help="check only programs whose name contains this")
    options = parser.parse_args(arguments)
    if not 0 < options.timeout <= threading.TIMEOUT_MAX:
        parser.error(f"--timeout must be positive and at most {threading.TIMEOUT_MAX:g} seconds")
    if options.jobs < 1:
        parser.error("--jobs must be positive")

    zpython = options.zpython.resolve()
    try:
        programs = select(options.directory.resolve(), options.filters)
        commands = listed_commands(zpython, options.timeout)
    except HarnessError as error:
        print(f"differential: {error}", file=sys.stderr)
        return 2
    available, absent = [], []
    for command, memory in CONFIGURATIONS:
        name = f"{command}-{memory}"
        if command in commands:
            lines = [[part.replace("{memory}", memory) for part in line] for line in COMMAND_LINES[command]]
            available.append((name, lines))
        else:
            absent.append(name)

    with tempfile.TemporaryDirectory() as scratch, concurrent.futures.ThreadPoolExecutor(options.jobs) as pool:
        check = lambda program: check_program(program, available, zpython, options.timeout, pathlib.Path(scratch))
        reports = list(pool.map(check, programs))

    for report in reports:
        for failure in report.failures:
            where = f" [{failure.configuration}]" if failure.configuration else ""
            print(f"FAIL {report.name}{where}: {failure.text}")
            if failure.command_line:
                print(f"  command: {failure.command_line}")
        if not report.failures:
            if available:
                print(f"ok   {report.name}: {', '.join(report.configurations)}{report.note}")
            else:
                print(f"ref  {report.name}: CPython only")

    if absent:
        print(f"absent configurations, not tested: {', '.join(absent)}")
    if available:
        passed = sum(report.passed for report in reports)
        refused = sum(report.refused for report in reports)
        failed = sum(1 for report in reports for failure in report.failures if failure.configuration)
        print(
            f"programs: {len(reports)}, comparisons with zpython: {passed + refused + failed} "
            f"({passed} passed, {refused} refused as unsupported, {failed} failed)"
        )
    else:
        # Loud, because a run that compares nothing must not look like a success of zpython.
        print(
            "WARNING: no zpython configuration is available. "
            f"Programs that ran under CPython only: {len(reports)}. Comparisons with zpython: 0."
        )
    outside = sum(1 for report in reports if any(not failure.configuration for failure in report.failures))
    if outside:
        print(f"programs that failed outside a comparison: {outside}")
    return 1 if any(report.failures for report in reports) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

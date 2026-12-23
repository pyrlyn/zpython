#!/usr/bin/env python3
"""A stand-in for zpython in the tests of the differential harness.

The environment variable FAKE_ZPYTHON holds JSON. "commands" lists what
`help` prints. A key such as "run-gc", or "*" for every other configuration,
names how that configuration behaves; see `behave`. "pid_file" is where a
hanging run records the process it started.
"""

import json
import os
import signal
import subprocess
import sys
import time

CONFIG = json.loads(os.environ["FAKE_ZPYTHON"])


def behave(how, program):
    python = [sys.executable, program]
    if how == "match":
        os.execv(sys.executable, python)
    elif how == "stdout":
        print("something else")
    elif how == "other":
        print("zpython's own answer")
    elif how == "exit":
        sys.exit(subprocess.run(python).returncode + 7)
    elif how == "stderr":
        code = subprocess.run(python).returncode
        print("one more line", file=sys.stderr)
        sys.exit(code)
    elif how == "exception":
        code = subprocess.run(python, stderr=subprocess.DEVNULL).returncode
        print("Traceback (most recent call last):\nKeyError: 'k'", file=sys.stderr)
        sys.exit(code)
    elif how == "crash":
        os.kill(os.getpid(), signal.SIGSEGV)
    elif how == "hang":
        # The harness has to kill this process too, not only its parent.
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(600)"])
        with open(CONFIG["pid_file"], "a") as file:
            file.write(f"{child.pid}\n")
        time.sleep(600)
    elif how == "flood":
        sys.stdout.write("x" * (8 << 20))
    elif how == "refuse":
        refuse(program)
    else:
        sys.exit(f"fake zpython: unknown behaviour {how!r}")


def refuse(program):
    print(f"zpython: {program}:1:1: unsupported: everything", file=sys.stderr)
    sys.exit(2)


def main(args):
    if args == ["help"]:
        print("Usage: zpython <command>\n\nCommands:")
        for command in [*CONFIG["commands"], "help"]:
            print(f"  {command}  what {command} does\n           on two lines")
    elif args[0] == "built":
        behave(args[1], args[2])
    elif args[0] == "run":
        memory, program = args[1:]
        behave(how(f"run-{memory.removeprefix('--memory=')}"), program)
    elif args[0] == "build":
        memory, _, executable, program = args[1:]
        behaviour = how(f"build-{memory.removeprefix('--memory=')}")
        if behaviour == "refuse":
            refuse(program)
        with open(executable, "w") as file:
            file.write(
                "#!/usr/bin/env python3\nimport os, sys\n"
                f"os.execv(sys.executable, [sys.executable, {__file__!r}, 'built', {behaviour!r}, {program!r}])\n"
            )
        os.chmod(executable, 0o755)
    else:
        sys.exit(f"fake zpython: unknown command line {args!r}")


def how(configuration):
    return CONFIG.get(configuration, CONFIG.get("*", "match"))


if __name__ == "__main__":
    main(sys.argv[1:])

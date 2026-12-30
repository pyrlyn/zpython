"""Run the benchmark of both memory modes and CPython in turns, check that all agree, and print the tables.

Every single time goes to results.tsv.
"""

import platform
import statistics
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

RUNS = 9
LAYOUTS = ("tagged", "rotated", "nan")
CASES = [layout + suffix for suffix in ("", "+inline") for layout in LAYOUTS]
MODES = {"gc": "GC mode", "arc": "ARC mode", "malloc": "GC mode, zgc without its pool"}

commands = [("cpython", [sys.executable, "-I", str(Path(__file__).with_name("workloads.py"))])]
for mode, program in zip(MODES, sys.argv[1:], strict=True):
    commands += [(mode, [program, case]) for case in ["typed", *CASES, *(layout + "-counts" for layout in LAYOUTS)]]

times = defaultdict(list)
results = {}
for _ in range(RUNS):
    for mode, command in commands:
        output = subprocess.run(command, check=True, stdout=subprocess.PIPE, text=True).stdout
        for line in output.splitlines():
            workload, case, milliseconds, result = line.split("\t")
            times[workload, mode, case].append(float(milliseconds))
            if results.setdefault(workload, float(result)) != float(result):
                sys.exit(f"{workload}: {mode} {case} returned {result}, not {results[workload]}")


def median(workload, mode, case):
    return statistics.median(times[workload, mode, case])


def table(header, rows):
    print("|", " | ".join(header), "|")
    print("|---" * len(header) + "|")
    for row in rows:
        print("|", " | ".join(row), "|")
    print()


print(f"CPython {platform.python_version()}, {platform.system()} {platform.machine()}, median of {RUNS} runs\n")
for mode, title in MODES.items():
    print(f"{title}, milliseconds:\n")
    table(
        ("Workload", *CASES, "typed", "CPython"),
        (
            (
                workload,
                *(f"{median(workload, mode, case):.1f}" for case in CASES),
                f"{median(workload, mode, 'typed'):.1f}" if (workload, mode, "typed") in times else "",
                f"{median(workload, 'cpython', 'cpython'):.1f}",
            )
            for workload in results
        ),
    )


def share(workload, mode, case):
    counted = median(workload, mode, case)
    return f"{(counted - median(workload, mode, case + '-counts')) / counted * 100:.0f}%"


print("Share of the time spent on counts:\n")
COUNTED = [(layout, mode) for layout in LAYOUTS for mode in ("gc", "arc")]
table(
    ("Workload", *(f"{layout}, {mode.upper()}" for layout, mode in COUNTED)),
    ((workload, *(share(workload, mode, layout) for layout, mode in COUNTED)) for workload in results),
)
with Path(__file__).with_name("results.tsv").open("w") as file:
    for (workload, mode, case), runs in times.items():
        print(workload, mode, case, *(f"{milliseconds:.4f}" for milliseconds in runs), sep="\t", file=file)

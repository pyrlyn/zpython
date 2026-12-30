"""The workloads of values.zig as ordinary Python. Prints the same lines: workload, case, milliseconds, result."""

import time


class Point:
    __slots__ = ("x", "y")

    def __init__(self, x, y):
        self.x = x
        self.y = y


def integers(n):
    total = 0
    i = 0
    while i < n:
        total += i * i % 7
        i += 1
    return total


def wide(n):
    modulus = 1 << 59
    x = 1
    i = 0
    while i < n:
        x = (x * 5 + i) % modulus
        i += 1
    return x


def floats(n, factor, one):
    x = 0.5
    total = 0.0
    i = 0
    while i < n:
        x = factor * x * (one - x)
        total += x
        i += 1
    return total


def build(n, scale):
    items = []
    x = 1
    i = 0
    while i < n:
        x = (x * 1597 + 51749) % 244944
        items.append(x * scale)
        i += 1
    return items


def attributes(points, rounds):
    for _ in range(rounds):
        for point in points:
            point.x += point.y
    return points[-1].x


def report(workload, function, *arguments):
    start = time.perf_counter()
    result = function(*arguments)
    milliseconds = (time.perf_counter() - start) * 1e3
    checked = result[len(result) // 2] if isinstance(result, list) else result
    print(workload, "cpython", f"{milliseconds:.4f}", checked, sep="\t")
    return result


n = 5_000_000
report("integers", integers, n)
report("wide", wide, n)
report("floats", floats, n, 3.9, 1.0)
for kind, scale, first in (("int", 3, 0), ("float", 0.125, 1.0)):
    items = report(f"build {kind}", build, 200_000, scale)
    report(f"sort {kind}", lambda: items.sort() or items)
    points = [Point(first, scale) for _ in range(1000)]
    report(f"attributes {kind}", attributes, points, n // 1000)

"""The same three kernels as costs.zig, as ordinary Python. Prints tab-separated milliseconds."""

import sys
import time


def fib(n):
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)


def loop(n):
    s = 0
    i = 0
    while i < n:
        s += i * i % 7
        i += 1
    return s


class Node:
    __slots__ = ("next", "v")

    def __init__(self, v):
        self.next = None
        self.v = v


def walk(head, rounds):
    s = 0
    for _ in range(rounds):
        cur = head
        while cur is not None:
            s += cur.v
            cur = cur.next
    return s


def scan(items, rounds):
    s = 0
    for _ in range(rounds):
        for n in items:
            s += n.v
    return s


def report(name, f, *args):
    times = []
    for _ in range(5):
        t0 = time.perf_counter()
        r = f(*args)
        times.append((time.perf_counter() - t0) * 1e3)
    times.sort()
    print(f"{name}\t{times[2]:.3f}\t{times[0]:.3f}\t{times[-1]:.3f}\t{r}", flush=True)


nodes = [Node(i) for i in range(1000)]
for a, b in zip(nodes, nodes[1:]):
    a.next = b

jit = getattr(sys, "_jit", None)
print(f"# {sys.version.split()[0]} jit_enabled={bool(jit and jit.is_enabled())}")
print("case\tmedian_ms\tmin_ms\tmax_ms\tresult")
report("fib", fib, 35)
report("loop", loop, 10_000_000)
report("walk", walk, nodes[0], 10_000)
report("scan", scan, nodes, 10_000)

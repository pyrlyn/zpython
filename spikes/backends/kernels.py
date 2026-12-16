"""Kernels for the backend spike. Plain annotated Python: CPython runs this file unchanged."""


def fib(n: int) -> int:
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)


def collatz(limit: int) -> int:
    best = 0
    start = 1
    while start < limit:
        n = start
        steps = 0
        while n != 1:
            if n % 2 == 0:
                n = n // 2
            else:
                n = 3 * n + 1
            steps += 1
        if steps > best:
            best = steps
        start += 1
    return best


def gcdsum(limit: int) -> int:
    total = 0
    i = 1
    while i < limit:
        j = 1
        while j < limit:
            a = i
            b = j
            while b != 0:
                a, b = b, a % b
            total += a
            j += 1
        i += 1
    return total


def mandel(size: int) -> int:
    inside = 0
    y = 0
    while y < size:
        x = 0
        while x < size:
            cr = 3.0 * float(x) / float(size) - 2.0
            ci = 2.0 * float(y) / float(size) - 1.0
            zr = 0.0
            zi = 0.0
            k = 0
            while k < 100 and zr * zr + zi * zi < 4.0:
                t = zr * zr - zi * zi + cr
                zi = 2.0 * zr * zi + ci
                zr = t
                k += 1
            if k == 100:
                inside += 1
            x += 1
        y += 1
    return inside


def grow(n: int) -> int:
    """Leaves the 64-bit range for n >= 63: shows what each int model does on overflow."""
    x = 1
    while n > 0:
        x = x + x
        n -= 1
    return x % 1000003


ARGS = {"fib": 30, "collatz": 100000, "gcdsum": 700, "mandel": 160}

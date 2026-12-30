# Spikes

Small experiments behind [PLAN.md](../PLAN.md) and [RESEARCH.md](../RESEARCH.md). They are not product code. They come
from [pull request 3](https://github.com/pyrlyn/zpython/pull/3), which holds the longer discussion of the results.

| Folder | Question | Run |
|---|---|---|
| [`value-cost`](value-cost) | What do boxed, tagged and unboxed integers cost, and plain, biased and atomic counts? | `value-cost/run.sh python3.14 python3.15` |
| [`values`](values) | Low-bit tagging or NaN-boxing, and what share of the time is counting? Results in [values.md](../docs/spikes/values.md) | `zig build bench-values` |
| [`exits`](exits) | What do guards and exits from optimised code cost? Results in [exits.md](../docs/spikes/exits.md) | `zig build bench-exits` |
| [`exception-cost`](exception-cost) | Unwinding or error returns? | `clang++ -O2 -std=c++17 exception-cost/exc.cpp -o /tmp/exc && /tmp/exc` |
| [`stdlib-survey`](stdlib-survey) | How dynamic and how annotated is the standard library? | `python3.14 stdlib-survey/survey.py` |

`value-cost` needs Zig 0.17.1. Every case prints the median, minimum and maximum of nine runs (five for Python), and
the Zig program stops if a result is wrong.

`walk` follows a linked list and is dominated by load latency. Use `scan` to compare kinds of reference counts.

The compile-time comparison in the research uses zjit's own benchmark, in a checkout of
[pyrlyn/zjit](https://github.com/pyrlyn/zjit) at 6ace677:

```sh
zig build bench-lljit -Doptimize=ReleaseFast
zig build bench-lljit -Doptimize=ReleaseFast -Dllvm-prefix=<LLVM 22> -Dcodegen-backend=llvm_orc
```

## Results

One Apple M3 Max, macOS 27.0.1, 2026-12-17. The machine was running other work (load average 7 to 22).

### Values and counts

Median milliseconds. `fib` is `fib(35)`, `loop` adds `i * i % 7` ten million times, and `walk` and `scan` count references
on ten million objects:

| Case | ms | Case | ms |
|---|---|---|---|
| fib/i64-wrapping | 25.4 | walk/rc-elided | 12.2 |
| fib/i64-checked | 32.7 | walk/rc-plain | 12.9 |
| fib/tagged | 31.7 | walk/rc-biased | 8.9 |
| fib/boxed | 65.6 | walk/rc-atomic | 14.0 |
| loop/i64-wrapping | 6.3 | scan/rc-elided | 3.1 |
| loop/i64-checked | 7.8 | scan/rc-plain | 4.5 |
| loop/tagged | 9.8 | scan/rc-biased | 7.1 |
| loop/boxed | 42.3 | scan/rc-atomic | 14.0 |

| Python | fib | loop | walk | scan |
|---|---|---|---|---|
| 3.14.11 | 474 | 373 | 164 | 135 |
| 3.14.11, JIT on | 470 | 413 | 182 | 177 |
| 3.15.2 | 479 | 416 | 196 | 163 |
| 3.15.2, JIT on | 495 | 376 | 151 | 151 |

Overflow checks cost 23 to 29% over wrapping `i64`. Checked and tagged integers were 15 to 48 times faster than CPython
3.14. These are upper bounds: the native code is written by hand and skips checks that a compiler must keep.

### Exceptions

Nanoseconds per call, with one counted reference per frame. "Frames" is the distance between the raise and the handler:

| Frames | Raise, unwinding | Raise, error return | No raise, unwinding | No raise, error return |
|---|---|---|---|---|
| 1 | 7,852 | 5.4 | 4.5 | 5.3 |
| 5 | 16,119 | 6.6 | 6.7 | 6.9 |
| 20 | 47,697 | 19.2 | 18.5 | 18.9 |

### Compile time

zjit's own benchmark, zjit 6ace677 and LLVM 22.1.8 with `default<O2>`, the same IR through both:

| Function | zjit compile | LLVM compile | zjit code, per call | LLVM code, per call |
|---|---|---|---|---|
| `fib` | 0.8 µs | 1,159 µs | 7 ns | 7 ns |
| 200 operations | 9.0 µs | 7,244 µs | 44 ns | 36 ns |
| 2,000 operations | 83 µs | 52,536 µs | 690 ns | 611 ns |
| 20,000 operations | 813 µs | 538,367 µs | 7,166 ns | 6,265 ns |

This is integer code without guards.

### How dynamic the standard library is

571 modules of CPython 3.14.11, without tests. 3.9% of the functions are fully annotated.

| Construct | Modules using it |
|---|---|
| `globals()`, `locals()` or `vars()` | 40 (7.0%) |
| `__del__` | 35 (6.1%) |
| `setattr` or `delattr` with a computed name | 34 (6.0%) |
| `eval` or `exec` | 29 (5.1%) |
| `__getattr__` or `__getattribute__` | 26 (4.6%) |
| `sys._getframe` | 19 (3.3%) |
| `__import__` | 19 (3.3%) |
| Explicit metaclass | 14 (2.5%) |

The count is syntactic, so it misses indirect uses and says nothing about third-party packages.

## Limits

- Nothing was measured on x86-64 or Linux, and no other Python compiler was run.
- The kernels use only integers: no strings, containers, attributes or floats.
- In `loop`, the tagged and boxed versions compute Python's floor modulo and the `i64` versions a plain remainder, so
  part of that gap is not the tag.
- `walk/rc-biased` came out faster than no counts at all. That was repeatable and is unexplained.
- The exception test uses Apple's C++ runtime. Unwinding on Linux costs something else.

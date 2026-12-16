# Spikes

Small experiments behind [`docs/RESEARCH.md`](../docs/RESEARCH.md). They are not product code.

| Folder | Question | Run |
|---|---|---|
| [`value-cost`](value-cost) | What do boxed, tagged and unboxed integers cost, and plain, biased and atomic counts? | `value-cost/run.sh python3.14 python3.15` |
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

Apple M3 Max, macOS 27.0.1, 2026-12-17, median milliseconds:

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

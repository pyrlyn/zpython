---
title: Values and counts
tags:
  - zpython
  - spike
  - runtime
---

# Values and counts

What one Python value costs in three layouts of a 64-bit word, and what counting references costs in both memory
modes. This is the spike of [T6](../../plan/T6/task.md) for [PLAN.md](../../PLAN.md), section 5.1.

## Result

> [!important] Proposed change of D9, for the owner to decide
> Keep the 63-bit integer with its mark in bit 0, and store most floats in the word as well: the **rotated** layout
> below. Low-bit tagging as planned is right for integers. For floats in generic code it is no faster than CPython.

- **Integers:** tagging and NaN-boxing cost the same while an integer fits into 49 bits. Above that, NaN-boxing puts
  it on the heap, which was 9 times slower.
- **Floats:** with floats on the heap, the float loop took 135 ms, against 148 ms in CPython. Rotated took 71 ms and
  NaN-boxing 58 ms.
- **Rotated** costs integers almost nothing when float operations are calls: 11.3 ms against 10.5 ms in the integer
  loop, and the same in the other workloads.
- **zgc's pool must be on.** It is a build option of zgc that is off by default. Without it the float loop with floats
  on the heap took 393 ms, 2.6 times as long as CPython. The rotated layout hardly allocates there and does not notice.
- **Counts** are the larger cost when objects are used: 64 to 75% of the integer attribute loop. Proving a reference
  borrowed (T28) is worth more there than the choice of the layout.
- **Known types** make the layout irrelevant: the typed loops were 4 to 5 times faster than the fastest generic ones.

## The layouts

| Name | Integer | Float | Pointer |
|---|---|---|---|
| `tagged` | 63 bits, bit 0 set | object on the heap | low bit clear |
| `rotated` | 63 bits, bit 0 set | low bits `10`: the double turned left by three bits | low bits `00` |
| `nan` | 49 bits, top 15 bits set | the double plus 2^49 | top 15 bits clear |

`rotated` is what Ruby does. Turning the double brings its exponent's top bits to the bottom of the word. Two of
them are lost. For a double from 1.7e-77 to 1.2e77 in size they follow from the third, so only those are stored this
way. 0.0 has a word of its own. The rest, such as -0.0, infinity and NaN, are objects, so nothing is rounded and no
value is lost. A test checks this for all three layouts.

In all of them the word 0 is free to mean "raised" (PLAN.md, section 5.3).

## Method

[values.zig](../../spikes/values/values.zig) has each workload once, written as the compiler would emit it for code
whose types it does not know, and compiles it for each case. Integer operations are inline, and everything else goes
to a call. Counting, allocation and collection are the real ones: [memory.zig](../../runtime/memory.zig) and zgc.

- **`+inline`** also puts float operations inline.
- **`-counts`** leaves out each pair of counts that only guards against code that might run in between, and frees a
  temporary number without a look at its count. The share of counts is the difference to that. A store into an
  attribute still releases the old value, because nobody can prove that it was the last reference.
- **`typed`** is the same loop on `i64` with overflow checks and on `f64`.
- [workloads.py](../../spikes/values/workloads.py) has the same workloads in Python for the pinned CPython.

| Workload | What it does |
|---|---|
| `integers` | `total += i * i % 7`, 5,000,000 times |
| `wide` | `x = (x * 5 + i) % 2**59`, 5,000,000 times: integers of up to 62 bits, such as hashes and nanoseconds |
| `floats` | `x = 3.9 * x * (1.0 - x); total += x`, 5,000,000 times |
| `build` | append 200,000 numbers of a small generator to a list |
| `sort` | sort that list; Zig's block sort, so compare the layouts and not the sort with CPython's |
| `attributes` | `p.x += p.y` over 1,000 objects, 5,000 times |

Each case runs in a process of its own, nine times, in turns with the others. All results are compared, and the run
fails if two cases disagree.

To repeat it, run this; it prints the tables below and writes
[results.tsv](../../spikes/values/results.tsv), which has every single time:

```bash
mise exec -- zig build bench-values
```

## Numbers

One Apple M3 Max, macOS 27.0.1, CPython 3.15.3 without its JIT, Zig 0.17.1, 2026-12-30, load average 2 to 4. Median
milliseconds of nine runs.

GC mode, zgc with its pool:

| Workload | tagged | rotated | nan | tagged+inline | rotated+inline | nan+inline | typed | CPython |
|---|---|---|---|---|---|---|---|---|
| integers | 10.5 | 11.3 | 10.6 | 12.4 | 29.7 | 10.4 | 2.3 | 196.4 |
| wide | 11.2 | 11.1 | 98.8 | 11.2 | 14.9 | 101.9 |  | 431.8 |
| floats | 134.9 | 70.5 | 58.3 | 89.1 | 66.5 | 38.8 | 10.0 | 148.3 |
| build int | 1.3 | 1.3 | 1.4 | 1.3 | 1.3 | 1.3 |  | 9.5 |
| sort int | 12.4 | 12.2 | 12.2 | 12.8 | 12.2 | 12.3 |  | 19.4 |
| attributes int | 16.0 | 16.0 | 15.9 | 14.7 | 18.6 | 16.1 |  | 64.0 |
| build float | 1.7 | 1.3 | 1.2 | 1.6 | 1.5 | 1.3 |  | 9.5 |
| sort float | 25.0 | 25.4 | 22.5 | 19.6 | 21.9 | 18.5 |  | 20.9 |
| attributes float | 45.5 | 28.1 | 25.3 | 35.0 | 22.7 | 16.1 |  | 66.4 |

ARC mode, zgc with its pool:

| Workload | tagged | rotated | nan | tagged+inline | rotated+inline | nan+inline | typed | CPython |
|---|---|---|---|---|---|---|---|---|
| integers | 10.2 | 11.5 | 10.4 | 12.4 | 30.0 | 10.3 | 2.2 | 196.4 |
| wide | 11.2 | 11.1 | 99.9 | 11.1 | 14.9 | 98.9 |  | 431.8 |
| floats | 129.0 | 70.6 | 57.2 | 91.0 | 65.8 | 38.6 | 9.9 | 148.3 |
| build int | 1.4 | 1.3 | 1.4 | 1.3 | 1.3 | 1.3 |  | 9.5 |
| sort int | 12.5 | 12.3 | 12.2 | 12.5 | 12.1 | 12.2 |  | 19.4 |
| attributes int | 14.6 | 13.4 | 14.6 | 12.0 | 15.9 | 11.9 |  | 64.0 |
| build float | 1.7 | 1.4 | 1.2 | 1.7 | 1.5 | 1.2 |  | 9.5 |
| sort float | 25.1 | 25.7 | 22.7 | 19.7 | 22.0 | 18.3 |  | 20.9 |
| attributes float | 41.2 | 25.8 | 22.6 | 32.5 | 20.0 | 13.3 |  | 66.4 |

GC mode, zgc without its pool:

| Workload | tagged | rotated | nan | tagged+inline | rotated+inline | nan+inline | typed | CPython |
|---|---|---|---|---|---|---|---|---|
| integers | 10.3 | 11.4 | 10.3 | 12.4 | 29.8 | 10.4 | 2.3 | 196.4 |
| wide | 11.1 | 11.2 | 295.2 | 11.3 | 15.3 | 292.9 |  | 431.8 |
| floats | 392.8 | 70.3 | 57.6 | 341.9 | 65.9 | 38.6 | 9.9 | 148.3 |
| build int | 1.5 | 1.3 | 1.4 | 1.4 | 1.3 | 1.4 |  | 9.5 |
| sort int | 12.8 | 12.3 | 12.4 | 12.8 | 11.9 | 12.4 |  | 19.4 |
| attributes int | 16.0 | 16.0 | 15.9 | 14.7 | 18.6 | 14.6 |  | 64.0 |
| build float | 3.3 | 1.4 | 1.3 | 3.4 | 1.5 | 1.3 |  | 9.5 |
| sort float | 25.5 | 25.4 | 22.9 | 20.0 | 21.9 | 18.4 |  | 20.9 |
| attributes float | 108.4 | 28.0 | 25.4 | 101.9 | 22.6 | 15.9 |  | 66.4 |

Share of the time spent on counts, with the pool:

| Workload | tagged, GC | tagged, ARC | rotated, GC | rotated, ARC | nan, GC | nan, ARC |
|---|---|---|---|---|---|---|
| integers | 7% | 8% | -5% | -3% | 4% | 2% |
| wide | 22% | 22% | 11% | 11% | 25% | 25% |
| floats | 24% | 25% | 4% | 3% | 7% | 2% |
| build int | -1% | 3% | -2% | -1% | 2% | 2% |
| sort int | -1% | -0% | -0% | -2% | -0% | 0% |
| attributes int | 70% | 67% | 70% | 64% | 75% | 72% |
| build float | 3% | 4% | 8% | 9% | 0% | -0% |
| sort float | -2% | 0% | -0% | -0% | -0% | 0% |
| attributes float | 29% | 22% | 42% | 37% | 47% | 41% |

Differences of up to 5% of the time are noise, which is why some shares are negative.

## What follows

- **Float operations belong in a call** in the rotated layout. Inline they made the integer loop almost three times
  slower (30 ms against 11 ms) and gained 6% in the float loop. NaN-boxing would gain a third there.
- **Mode:** ARC was up to 4 ms faster than GC, only in the attribute loops, where a release that is not the last one
  reports a possible root to the collector.
- **T10** needs the owner's answer on D9, because MIR's `value` type and its float operations depend on it. The rest of
  the design does not change: a pointer is still a plain pointer, and an integer has the same bits.

## Limits

- Hand-written code, so an upper bound for what the compiler reaches. The comparison with CPython is no forecast.
- One machine, no x86-64 and no Linux.
- An attribute is found by comparing one class, as after a hit of an inline cache. A miss costs more.
- `build` takes 1 to 3 ms, too short for differences of a few percent.
- One thread. Atomic counts were measured in [`spikes/value-cost`](../../spikes/README.md).

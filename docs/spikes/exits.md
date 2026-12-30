---
title: Exits from optimised code
tags:
  - zpython
  - spike
  - jit
---

# Exits from optimised code

How code from LLVM leaves to baseline code from zjit when a guard fails, how it is entered in the middle of a loop, and
what both cost. This is the spike of [T7](../../plan/T7/task.md) for [PLAN.md](../../PLAN.md), section 6.2.

> [!success] Go
> Exit blocks in ordinary IR work, and they are cheap. LLVM's stack maps are not needed.

- **A guard cost at most 0.07 ns**, in a loop that does almost nothing else: 20 guards in each iteration took it from
  2.9 ns to 3.6 to 3.8 ns. The baseline code takes 33 to 39 ns for the same iteration.
- **A guard with its exit took 16 to 20 bytes of machine code**, although each exit stores 12 values. LLVM keeps a
  local in the same register for the whole loop, so all exits share one copy of the stores, and each adds little more
  than the number of its place.
- **Entering the optimised loop and leaving it through a guard took 15 ns** together, including a new float object.
  That is half an iteration of the baseline code.

## How it works

The loop runs 20 steps on ten integer locals, and adds to a float:

```python
while i < n:
    a = (a ^ items[0][i]) + items[0][i]   # step 0
    b = (b ^ items[1][i]) + items[1][i]   # step 1, and so on for ten locals in turn
    ...
    total += 0.5
    i += 1
```

| | Baseline code | Optimised code |
|---|---|---|
| Written as | zjit's IR | textual LLVM IR, compiled with `default<O2>` |
| Locals | tagged values in the frame | `i64` and `double` in registers |
| An item that is no integer | a call of the runtime | a guard fails |

1. **A guard fails.** A cold block tags the integers, puts the float into an object, stores all of them into the frame
   and returns the number of the step that has not happened yet, its *place*.
2. **The caller goes on in the baseline code**, which has one more parameter: the place. It compares it with each
   place at its entry and jumps there. The step then runs in its generic form.
3. **Entry in the middle of a loop.** The baseline code counts down at the head of the loop. At zero it calls the
   optimised code with its frame. That loads the locals, and returns 0 at the end of the loop or a place, to which
   the baseline code jumps.

> [!note] A return instead of a jump
> PLAN.md had the exit jump into the baseline code. Returning the place is better: the optimised loop is called by the
> baseline code when it is entered in the middle, and a jump would start the baseline code a second time on top of it.
> A loop that enters and leaves often would let the stack grow. It also needs no tail call from LLVM or zjit.

## Checks

`zig build test-spike-exits`, which `test` and so CI includes, on macOS arm64 and Linux x86-64:

- Each of the 20 steps fails at each of 128 iterations, with 0, 5 and 20 guards. The optimised code must leave at that
  step and iteration, and the end of the run must equal the baseline code alone, which must equal the loop in Zig.
- The baseline code enters the optimised loop at each iteration, with a guard that fails later in most of them.

The tests fail when an exit returns the wrong place, does not store `i`, or stores a local from after the step.

## Numbers

One Apple M3 Max, macOS 27.0.1, LLVM 22.1.8, zjit `989e7a0`, 2026-12-30, load average 3 to 6. Each number is the
median of nine measurements; the ranges are five runs of the program:

| Code | ns per iteration | Machine code, bytes |
|---|---:|---:|
| baseline | 32.5–39.0 | 3,028 |
| optimised, 0 guards | 2.9–3.6 | 472 |
| optimised, 5 guards | 3.1–3.6 | 572 |
| optimised, 20 guards | 3.6–3.8 | 796 |

| | ns |
|---|---:|
| enter and leave at the end of the loop | 14.3–15.1 |
| enter and leave through a guard | 14.6–15.6 |

"0 guards" is what the code would be if the types were proved. To repeat it:

```bash
mise exec -- zig build bench-exits
```

## What follows

- **T10** gives each place that code may leave from a number, with the locals that live there: MIR's frame states.
- **T19** compiles the baseline code with the extra entry. Here the comparisons at the entry are a chain; a function
  with many places wants a table or a search.
- **T34** needs nothing from LLVM besides ordinary IR.

## Limits

- The numbers are from one machine. On Linux x86-64 the results were checked, not the time.
- The guards never fail in the measured loop, and the processor predicts them. A guard that fails often costs 15 ns
  each time and should lead to new code.
- A guard here tests one bit. A guard that loads a class or a version costs that load too.
- One function, one frame. Exits from inlined calls need several frames.
- Locals that are objects need their counts right in the frame. That is T12's and T34's work and was not tried.

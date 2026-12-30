---
title: zjit
tags:
  - zpython
  - module
  - jit
---

# zjit

What the first tier of `zpython run` needs from [zjit](https://github.com/pyrlyn/zjit), what zjit
cannot do, and what to change in it. Nothing in the compiler uses zjit yet: T19 does.

zjit is pinned by commit in [build.zig.zon](../build.zig.zon). Everything here was seen at commit
`989e7a0`, which is newer than v0.4.0.

## Files

| File | Content |
|---|---|
| [constructs.zig](../src/codegen/zjit/constructs.zig) | one test for each construct below, supported or refused; `zig build test-zjit` runs it, and `test` includes it |
| [measure.zig](../src/codegen/zjit/measure.zig) | the measurement of 10,000 small functions; `zig build bench-zjit` runs it |
| [zjit-measurements.csv](zjit-measurements.csv) | the run that this note quotes |

## How a function gets into memory

1. `ir.Func.init`, `addBlock`, `newVReg` and `emit` build the function. Virtual registers can be
   assigned more than once, so lowering needs no SSA form.
2. `verify` and `typeCheck` report a malformed function as an error.
3. `aarch64_compiler.compile` or `x86_64_compiler.compile` writes the machine code into a
   `CodeBuffer`; `finalize` resolves its branches.
4. `JitRuntime.add` or `JitPool.Pool.add` copies the code into executable memory. Neither ever has a
   page that one thread can write and execute at the same moment.

## What works

Each row has a test on both hosts.

| Construct | Notes |
|---|---|
| indirect call | `call` with `indirect`; the first argument is the address |
| call of the runtime | `call` with the absolute address of the function |
| value and error flag | `ret2` and `dst2`: two integer registers, which is a C structure of two words |
| double and error flag | the double in the first floating-point register, the flag in the first integer register. That is a C structure on x86-64 but **not on AArch64**, so runtime functions in Zig cannot return it |
| frame slots | up to 16 MiB for a function, aligned to at most 16 bytes; their address may escape |
| loads and stores | 8, 16, 32 and 64 bits, signed and unsigned |
| doubles | arithmetic, ordered comparison (false for NaN), conversion, across calls |
| many arguments | 12 integers and 10 doubles, passed and received |
| replacing code | a stub loads the address from a cell and calls it; storing another address in the cell is the whole change of tier |
| adding code while other threads run | one pool, one thread adds 2,000 functions while another runs the code of the same pool |

## Gaps

| # | Gap | What zjit does | Workaround | Fix in zjit? |
|---|---|---|---|---|
| 1 | No overflow result for `add`, `sub`, `mul`, and no high half of a multiplication | `error.Syntax`: no such operation | `add` and `sub`: compare the signs, three operations and a branch. `mul`: multiply inline when both operands fit in 32 bits, else call the runtime | Yes, first |
| 2 | The optimizer leaves alone every function with an error flag, a double in its signature, a frame slot, a narrow load or a symbol | returns the function unchanged, no error | none; the baseline tier does not run the optimizer | Yes, second |
| 3 | A pool gives memory back only when a whole chunk is empty, and never uses a hole again | `release` succeeds, the memory stays | group code that dies together in a pool of its own | Yes, third |
| 4 | A pool must not be used by two threads at once | not checked | a lock around `add` and `release`; running code needs none | No: the compiler thread holds a lock anyway (PLAN.md, D10) |
| 5 | zjit does not know which code still runs | `release` unmaps it | free code only when no thread can be in it (PLAN.md §6.3) | No: only zpython knows its safepoints |
| 6 | The tiered engine is for integer functions | an error flag gives `error.ArgCountMismatch`; **an indirect call is compiled as a call of `addr`, usually 0, with no error** | do not use `engine`; zpython has its own tiers and stubs | The silent case is a bug: yes. Support: no |
| 7 | Doubles are never kept in registers across a call | saved around every call. On Linux x86-64 the calling convention has no register for this, so the gap is AArch64's | none | Yes, fourth |
| 8 | No integer select, square root or count of leading zeros | `error.Syntax` | a branch, or a call of the runtime | Later, when a measurement asks for it |
| 9 | No atomic operations | `error.Syntax` | not needed: a global lock protects objects (PLAN.md, D10) | No |
| 10 | A call of a symbol needs a linker | `error.UnresolvedRelocations` from `add` | call the address | No |
| 11 | At most 64 arguments in a call | `error.TooManyArgs` | pass an array in a frame slot, as calls with `*args` do anyway | No |
| 12 | Division by zero and `minInt / -1` are undefined, and the two processors differ | not checked | test the divisor first, which `ZeroDivisionError` needs anyway | No |
| 13 | No deoptimisation, entry into a running loop or patching of calls | no such operation | the design does not patch code: caches and stubs are data (PLAN.md §6.2 and §6.3) | No |

Gaps 7, 12 and 13 come from zjit's source and documentation. The others have a test that fails when
zjit changes.

The high half and an integer select are what `mul` and Python's `//` and `%` lack in the
[measurements of typed code](BACKENDS.md#6-what-zjit-is-missing).

## 10,000 small functions

Apple M3 Max, macOS 27.0.1, Zig 0.17.1, zjit `989e7a0`, `ReleaseFast`. Medians of five processes for
each row, with other programs running (load average 36 on 16 cores). `small` is `x + n`. `generic` is
`x + n` as baseline code would have it: overflow check, slow-path call, error flag.

| Memory | Shape | Build IR | Compile | Install | Release | Code | Mapped | Resident |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `JitRuntime` | small | 0.14 µs | 0.45 µs | 6.11 µs | 2.37 µs | 0.10 MB | 163.8 MB | 163.9 MB |
| `JitRuntime` | generic | 0.28 µs | 1.23 µs | 6.07 µs | 2.30 µs | 0.88 MB | 163.8 MB | 163.9 MB |
| `JitPool` | small | 0.13 µs | 0.39 µs | 0.14 µs | under 0.01 µs | 0.10 MB | 0.26 MB | 0.52 MB |
| `JitPool` | generic | 0.27 µs | 1.17 µs | 0.16 µs | 0.01 µs | 0.88 MB | 1.05 MB | 1.33 MB |

Times are for one function, sizes for all 10,000. *Resident* is the growth of the peak resident memory
of the process.

- **zpython should use `JitPool`.** `JitRuntime` takes 16 KiB for each function, so 10,000 functions
  cost 164 MB, and installing one takes five times as long as compiling it.
- With a pool, a generic function takes 1.6 µs from nothing to running code, so compiling every
  function at its first call is not what will make a start slow.

Run it again with:

```bash
zig build bench-zjit
```

## Changes to propose in zjit

In this order. Each one is a separate pull request in pyrlyn/zjit, made only after the owner says yes
to it (PLAN.md, D17).

1. **Overflow checks.** `add`, `sub` and `mul` that also give an overflow flag. Every `int` operation
   of generic code has one. On both processors `add` and `sub` then need one branch in place of three
   operations and a branch, and `mul` no longer needs the runtime for operands over 32 bits.
2. **The optimizer on functions with an error flag.** Every zpython function returns one, so today no
   zpython function can be optimized. Doubles in signatures and narrow loads come next.
3. **Reuse of freed code in `JitPool`.** Until then a program that replaces code for a long time grows
   by the chunks that keep one live function each. Not needed before stale code is freed (T35).
4. **Callee-saved floating-point registers on AArch64**, so a slow path that never runs does not cost a float loop
   its registers.
5. **An error for indirect calls in `engine`.** zpython does not use the engine, so nothing waits for
   it, but it is a small fix for a wrong program.

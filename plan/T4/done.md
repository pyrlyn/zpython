# T4. Bring up zjit and list its gaps: done

Pull request: [#17](https://github.com/pyrlyn/zpython/pull/17).

## What was done

- `build.zig.zon` pins zjit at `989e7a0`, the approved dependency. Only tests and the measurement use it.
- `src/codegen/zjit/constructs.zig` has 19 tests: the constructs that generic Python code needs, and the refusals.
- `src/codegen/zjit/measure.zig` measures 10,000 small functions with `JitRuntime` and with `JitPool`.
- [docs/zjit.md](../../docs/zjit.md) lists what works, 13 gaps with their workarounds, the measurements and the changes to propose in zjit.

Looked at first: `spikes/backends/zjit_host` (it uses the engine and text IR for integer kernels, so it could not be extended) and zrust, which links zjit objects itself and needs neither executable memory class.

## Evidence for "Done when"

### Every construct has a test on both hosts, or a gap entry with the exact error

Indirect calls, a value with an error flag, frame slots, loads and stores of every width, doubles and calls with 22 arguments each have a test that calls the machine code. Overflow of `add`, `sub` and `mul` is tested with 18 edge values against Zig's own overflow operations. The refusals are tests that expect the exact error: `error.Syntax`, `error.UnresolvedRelocations`, `error.TooManyArgs`, `error.ArgCountMismatch`.

One thing is worse than a refusal: zjit's tiered engine compiles an indirect call as a call of the wrong address and reports nothing. "the tiered engine calls the wrong function for an indirect call" shows it. zpython does not use that engine.

### The measurements

[docs/zjit-measurements.csv](../../docs/zjit-measurements.csv), quoted with method, hardware and commit in [docs/zjit.md](../../docs/zjit.md#10000-small-functions). `JitRuntime` maps 163.8 MB for 10,000 functions and `JitPool` 1.05 MB; a generic function takes 1.6 µs from IR to installed code with the pool.

### The recommendation

Five changes, in order: overflow checks, the optimizer for functions with an error flag, reuse of freed code in `JitPool`, callee-saved floating-point registers on AArch64, and an error for indirect calls in the engine. None is started: each needs the owner's yes (D17).

### Check: `zig build test-zjit`

macOS arm64: `mise run ci` passes locally, these tests among them. Linux x86-64 and macOS arm64 run the same in the CI of the pull request.

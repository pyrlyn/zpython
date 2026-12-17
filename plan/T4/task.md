---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
---

# T4. Bring up zjit and list its gaps

The baseline tier depends on zjit. Its limits must be known before MIR is designed around it.

Phase: 0, Foundations. Depends on: [T1](../T1/task.md).

## Work

- Pin zjit in `build.zig.zon`. Build a function with its IR builder, compile it into executable memory and call it.
- Try what generic Python code needs: indirect calls, a result pair (value and error flag), frame slots, loads and stores of every width, doubles, calls with more arguments than registers.
- Measure compile time and executable memory for 10,000 small functions with `JitRuntime` and with `JitPool`.
- Write `docs/zjit.md`: each gap, its workaround and whether to fix it upstream. Start from overflow detection (the measurements and gaps in [`spikes/`](../../spikes/README.md) are a first input), freeing code and adding code while other threads run.

## Done when

- Every construct in the list has a test that runs on macOS arm64 and Linux x86-64, or an entry in the gap list with the exact error.
- The measurements are committed with the method, the hardware and the zjit commit.
- The document recommends which changes to make upstream, in order. Each one becomes a separate pull request in pyrlyn/zjit only after the owner says yes to it.

Check: `zig build test-zjit`, and the gap list covers every refused construct.

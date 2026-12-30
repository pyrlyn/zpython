# T5. Bring up zgc in both memory modes: done

Pull request: [#18](https://github.com/pyrlyn/zpython/pull/18).

## What was done

- `build.zig.zon` pins zgc at `bb0e481`, the approved dependency. Only tests use it.
- `runtime/memory.zig` has the host functions that zgc calls, and on top of `zgc.h` it has `create`, `retain`, `release`, immortal objects, `collect` and `stats`.
- `runtime/memory_test.zig` has 9 tests with two classes, one that cannot be in a cycle and one that can. `zig build test-gc` runs them against zgc's `perceus` and against its `rc`.
- [docs/zgc.md](../../docs/zgc.md) has the header bits and who may change them, immortal objects, 6 gaps and 3 changes to propose in zgc.

Looked at first: zgo, zrust and zkotlin. zgo and zrust have no code that uses zgc, and zkotlin uses it from its C runtime and its generated code. zgc's own `tests/native/suite.zig` was the model for the object contract. zgc's Zig module supplies the layout, so `memory.zig` does not repeat it.

## Evidence for "Done when"

### Objects without cycles are freed at the last release in both modes

Two tests check the leak check's count of live objects right after the last release, without a collection. One exception is documented and tested: in GC mode, an object of a cyclic class that was released before without dying is destroyed at the last release, but its memory waits for the next collection. That is how `perceus` works.

### A garbage cycle is freed in GC mode and reported as leaked in ARC mode

"a garbage cycle is collected in GC mode and leaks in ARC mode": the leak check counts 0 objects left in GC mode and 3 in ARC mode. Breaking the cycle by hand then frees all 3, so nothing else leaked. "a random graph keeps exactly what can be reached" compares objects and counts with reachability after 400,000 random operations; in GC mode both are exact.

### Tests pass with zgc's leak check on

Every run of `test-gc` uses it. The build also expects `outside-trace=0` in its report, so a collector that visits an object outside its region fails the step.

The tests notice broken code. With each of these removed from `memory.zig`, the GC run failed: the filter for immortal objects, the report of a possible root, and the check for a buffered object.

### Another `ZGC_API_VERSION` is rejected at compile time

A step of `test-gc` compiles `memory.zig` against a zgc with version 2 and expects the error.

### Check: `zig build test-gc -Dmemory=gc` and `-Dmemory=arc`

macOS arm64: both pass, and so does `mise run ci`, which includes them. Linux x86-64 and macOS arm64 run the same in the CI of the pull request.

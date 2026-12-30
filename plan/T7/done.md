# T7. Spike: leaving optimised code through exit blocks: done

Pull request: [#22](https://github.com/pyrlyn/zpython/pull/22).

## What was done

- `spikes/exits/exits.zig` has the loop twice: baseline code through zjit with its locals in a frame, and LLVM IR with its locals in registers and 0, 5 or 20 guards.
- The LLVM binding got `Module.parse`, which reads textual IR, with a test.
- [docs/spikes/exits.md](../../docs/spikes/exits.md) has the design, the numbers and the answer: **go**.

One thing differs from PLAN.md, section 6.2, which now says so: an exit returns the number of the place where the baseline code goes on, instead of jumping there. With a jump, a loop that enters and leaves often would let the stack grow.

Looked at first: `spikes/backends`, which compares the code generators on whole functions and has no exits, and the tests in `src/codegen/zjit/constructs.zig`, which were the model for building the baseline code.

## Evidence for "Done when"

### A guard that fails in the middle of the loop gives the same result as baseline code alone, on both hosts

"each guard at each iteration ends like the baseline code alone" and "the baseline code enters the optimised loop at any iteration, and may come back" pass on macOS arm64 here, and on both hosts in the CI of the pull request. They fail when an exit returns the wrong place, does not store `i`, or stores a local from after the step.

### `docs/spikes/exits.md` reports the numbers and says go or no-go

Go. 20 guards in each iteration cost up to 0.9 ns of about 3 ns, and 16 bytes of code each. The time was measured on macOS arm64 only.

### Check: `zig build test-spike-exits`, and the document is committed

Both; `zig build test` includes the step.

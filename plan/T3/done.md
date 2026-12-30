# T3. Bind the LLVM C API: done

Pull request: [#16](https://github.com/pyrlyn/zpython/pull/16).

## What was done

- `src/codegen/llvm/c.zig` declares the 55 functions of the LLVM 22 C API that zpython uses, as a table of pointers.
- `src/codegen/llvm/binding.zig` wraps them: `Library` loads libLLVM on demand; `Context`, `TargetMachine`, `Module` and `Builder` make an object; `Jit` links objects into the process with LLJIT and removes them one by one.
- `build.zig` has the step `test-llvm`, which `test` includes. Nothing links libLLVM.
- [docs/LLVM.md](../../docs/LLVM.md) describes the binding and holds the recommendation on a shared package.

Reused: the wrapper is adapted from zgo's, and the table filled at run time follows zrust's `src/codegen/llvm_library.zig`. No code is shared and no dependency was added.

## Evidence for "Done when"

### A function in an object, and the same function in LLJIT until it is removed

- "a function in an object links with zig cc and runs": the program exits with 42.
- "the same function runs in the JIT and is gone after its removal": it returns 42, and after `Code.remove` a lookup of its name fails. With the call that removes the tracker taken out of the wrapper, this test fails.
- "a name is free again after the removal, and other code stays".

### Invalid IR is an error with LLVM's message

"invalid IR is an error with LLVM's message" checks the text for `verify`, `runPasses` and `emitObject`. Other tests check an unknown pass, invalid inline assembly, bytes that are no object, a name defined twice and a symbol that nothing defines.

Not covered: LLVM's own fatal errors, which its C API cannot return. They still end the process (docs/LLVM.md, "Errors").

### A process that does not use LLVM has not loaded it

`src/codegen/llvm/on_demand.zig` contains the binding and lists its loaded libraries: `before: false`, and `after: true` once it calls `Library.open`. It is a step of `test-llvm`.

### The recommendation

No shared package now: [docs/LLVM.md](../../docs/LLVM.md#one-package-for-zpython-zgo-and-zrust). The decision is the owner's.

### Check: `zig build test-llvm` on both hosts

On macOS arm64, `mise run ci` passes locally, 10 tests of the binding and the program above among them. Linux x86-64 and macOS arm64 run the same in the CI of the pull request.

---
status: in progress
priority: P0
complexity: 3
readiness: 100%
agent: anthropic / claude-opus-5-6
---

# T3. Bind the LLVM C API: objects and ORC

Both the AOT mode and the second JIT tier stand on LLVM, so the binding has to cover both from the start.

Phase: 0, Foundations. Depends on: [T1](../T1/task.md).

## Work

- Declare the needed subset of the LLVM 22 C API in Zig, with a typed wrapper: module, builder, verifier, pass pipeline, target machine, object output and ORC LLJIT.
- Write the binding in this repository; no code is shared with pyrlyn/zgo at the start (PLAN.md D18). Compare it with the bindings in zgo and pyrlyn/zrust, and recommend to the owner whether a shared LLVM package makes sense.
- Load libLLVM on demand in `zpython run`, so a program that never reaches the second tier does not load it. Programs built ahead of time never need it.

## Done when

- One test builds a function, writes an object, links it with `zig cc` and runs it. Another runs the same function through LLJIT and then removes it with its resource tracker.
- Invalid IR gives a Zig error with LLVM's message, not an abort.
- A process that does not use LLVM shows no libLLVM among its loaded libraries.
- The recommendation on a shared package is written down, with what the three bindings have in common and where they differ.

Check: `zig build test-llvm` on both hosts.

## Execution plan

1. `src/codegen/llvm/c.zig`: the handles, the enumerations and a table of function pointers, one field for each C function, declared by hand from the installed `llvm-c` headers.
2. `src/codegen/llvm/binding.zig`: `Library.open` loads libLLVM with `dlopen`, checks its version and fills the table; `Context`, `TargetMachine`, `Module` and `Builder` as in zgo, and `Jit` over LLJIT. Nothing links libLLVM, so only a call of `Library.open` loads it.
3. The JIT gets object code, not IR: a module goes through the same verifier, passes and code generator in both modes, and LLJIT links the object and keeps it under a resource tracker. Compile errors then come from the call that compiles, not from a later lookup.
4. `build.zig`: the tests of the binding, with the path of the library from `llvm-config`; a step `test-llvm`, which `test` includes.
5. Tests, written first: a function linked with `zig cc` and run; the same function through LLJIT, then removed; invalid IR, an unknown pass and an unresolved symbol as errors with LLVM's text; a program of its own that lists its loaded libraries before and after `Library.open`.
6. `docs/LLVM.md`: how the binding works and the recommendation on a shared package, after a comparison with zgo and zrust.

Check on macOS arm64 locally, on Linux x86-64 in CI.

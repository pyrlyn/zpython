---
status: todo
priority: P0
complexity: 3
readiness: 0%
agent:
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

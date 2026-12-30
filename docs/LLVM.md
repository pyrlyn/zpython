---
title: LLVM binding
tags:
  - zpython
  - module
  - llvm
---

# LLVM binding

How zpython calls LLVM 22, and whether zpython, zgo and zrust should share one binding. Nothing in
the compiler uses the binding yet: T18 and T34 do.

## Files

All of it is in [src/codegen/llvm/](../src/codegen/llvm):

| File | Content |
|---|---|
| `c.zig` | the C functions zpython uses, as a table of function pointers, with the handles and enumerations they need |
| `binding.zig` | the typed wrapper that the rest of the compiler uses |
| `test.zig` | its tests |
| `on_demand.zig` | a program that shows that libLLVM is loaded only when it is asked for |

`zig build test-llvm` runs the tests; `zig build test` includes them.

## Loading

Nothing links libLLVM. `Library.open` loads it with `dlopen`, checks that it is the version the
build was configured with, looks up every function of the table and sets up code generation for
the host. A process that never calls it runs without LLVM, which is what D16 asks of `zpython run`.

The path is the one `llvm-config --link-shared --libfiles` printed when the build was configured.
An installation on another machine needs another way to find the library; T48 has to add it.

libLLVM is never unloaded, because it keeps state for each thread.

## Both modes make an object

`Module.emitObject` verifies a module and generates its machine code. `zpython build` writes the
object to a file. `Jit.add` gives the same bytes to ORC's LLJIT, which links them into the
process.

LLJIT can also take IR and compile it itself. zpython does not use that:

- an error in the code is returned by the call that compiled it, not by a later lookup;
- both modes run the same verifier, passes and code generator;
- an LLVM context stays with the thread that made it.

`Jit.add` returns a `Code`, which holds ORC's resource tracker. `Code.remove` frees that object's
memory and its names and leaves the others. No thread may be running the code at that time: finding
that out is the task of T35.

## Errors

A call that LLVM rejects returns `error.Llvm`, and the `message` of the `Context` or the `Jit`
holds LLVM's text. This covers invalid IR, an unknown pass, invalid inline assembly, an object
that cannot be read, a name defined twice and a symbol that nothing defines.

> [!warning] Fatal errors still end the process
> LLVM calls `abort` on what it takes for a bug or for something it does not support. The C API can
> report the text first but cannot return. The wrapper verifies a module before the passes and
> before code generation, because invalid IR is the usual way there.

## Adding a function

1. Copy the declaration from the installed `llvm-c` header into `Api` in `c.zig`, under the name of
   its header. The field has the C name, so `Library.open` finds it without more code.
2. Wrap it in `binding.zig`. Free what LLVM allocates, and turn a failure into `error.Llvm`.

Nothing compares the declarations with the headers. A wrong one shows up only in a test that calls
the function, so give each wrapper one.

## One package for zpython, zgo and zrust?

PLAN.md D18 starts without shared code and asks T3 for a recommendation. The numbers below are from
the main branches on 2026-12-30.

| | zpython | zgo | zrust |
|---|---|---|---|
| Declarations | by hand, function pointers | by hand, `extern` functions | translated from the headers by Zig's build (`src/llvm/c.h`) |
| Functions used | 55 | 52 | 217 |
| libLLVM | loaded with `dlopen` on demand | linked, loaded at start | linked to a dynamic library of zrust's own, which is loaded on demand |
| Wrapper | `Context`, `TargetMachine`, `Module`, `Builder`, `Jit` | the same without `Jit` | none, the code generator calls the C API |
| ORC | LLJIT, objects only | no | no |
| LLVM | 22.1.8 | 22.1.8 | 22.1.8 |

31 functions are in all three. zpython and zgo share 41, and their wrappers have the same shape,
because this one is adapted from zgo's.

**Recommendation: no shared package now.** What the three have in common is small and seldom
changes: about 40 declarations, and code that creates a target machine, verifies, runs passes and
writes an object. The large part of each code generator, building IR for its language, is not
shared. The three also load LLVM in three ways, each for a reason, and a package would have to
support all of them. It would tie the LLVM version of three compilers together and turn each new
function into a change in two repositories.

Two things would change the answer:

- zgo gets a JIT, or also has to start without LLVM. Then it needs what is here, and moving `c.zig`
  and `binding.zig` into a package for zpython and zgo is worth the cost. zrust would gain little.
- An error in a declaration written by hand costs real time. Then take zrust's way, translating the
  headers, before a package: it removes that class of error.

The decision is the owner's.

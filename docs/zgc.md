---
title: zgc
tags:
  - zpython
  - module
  - memory
---

# zgc

How zpython uses [zgc](https://github.com/pyrlyn/zgc) in its two memory modes, and what zgc cannot
do for Python. Nothing in the compiler uses it yet: the object model does (T13).

zgc is pinned by commit in [build.zig.zon](../build.zig.zon). Everything here was seen at commit
`bb0e481`, `ZGC_API_VERSION` 1.

## Files

| File | Content |
|---|---|
| [memory.zig](../runtime/memory.zig) | the interface: counting, immortal objects, allocation, collection, and the host functions that zgc calls |
| [memory_test.zig](../runtime/memory_test.zig) | the object contract, tested with a class that cannot be in a cycle and one that can |

`zig build test-gc` runs the tests in both modes, `-Dmemory=gc` or `-Dmemory=arc` in one. zgc is
built with its leak check there, so it counts every object, stops the program when an object is
freed into the wrong region, and reports a collector that visits an object outside its region.

## The two modes

| | GC mode | ARC mode |
|---|---|---|
| Linked archive | `gc-perceus` | `gc-rc` |
| Class that cannot be in a cycle | freed at the last release | the same |
| Class that can, in no cycle | freed at the last release, with the exception below | freed at the last release |
| Garbage cycle | freed by a collection | leaks, and the leak check reports it |

Only the archive differs. `memory.zig` and the code that calls it are the same, and in ARC mode the
calls that would feed the collector do nothing.

> [!warning] Memory of an object that was a possible root
> In GC mode, a release that is not the last one puts an object of a cyclic class into the
> collector's buffer. If the object then dies, its references are released and its `deinit` runs at
> once, but its memory is given back at the next collection. A collection starts after 2,500 to
> 262,144 buffered objects; `perceus` adapts the number.

## An object

An object starts with two words: the header and the address of its class's function table. That
table will be the first part of the Python type object (PLAN.md §5).

| Header bits | Content | Who changes them |
|---|---|---|
| 0–30 | number of references | `retain`, `release` and generated code; `perceus` during a collection |
| 31 | the object is immortal | `makeImmortal`; a count that grows this far sets it by itself |
| 32–33 | color | zgc |
| 34 | the object is in the root buffer | zgc |
| 35–63 | zgc's own; `perceus` uses 35 and 36 | zgc |

zpython has no free bits in the header. zgc leaves bits 35–63 to its user only when `perceus` is
built without generations.

A class gives zgc four functions, which `memory.vtable` makes from two methods:

- `visitChildren` passes every reference to a visitor, no matter whether its class can be in a
  cycle. Both the last release and the collector use it.
- `deinit` gives back what is not a reference, such as the storage of a list. It must not release
  an object: the collector has already done that.

## Immortal objects

zgc has no immortal objects, so zpython keeps them away from it. `retain` and `release` skip an
object with bit 31, and `Visitor` hides it from the collector. The second part is necessary: a
collection takes one from the count of each object it reaches and gives it back only when the
object that led there is alive. Without it, each dead object that referred to an immortal class
would lower the count of that class.

Two rules follow:

- what an immortal object refers to must be immortal too, because no collection looks inside it;
- a class must not use the other form of `cyclic`, a list of offsets, because zgc then reads the
  references without the visitor.

## Gaps

| # | What Python needs | zgc today | Until it changes | Blocks |
|---|---|---|---|---|
| 1 | `__del__` and weak reference callbacks before a cycle is destroyed; objects may come back to life | nothing between finding garbage and freeing it | none: `deinit` runs when the collector has already released references | T26 |
| 2 | `MemoryError` when memory runs out | allocation calls `rt_panic`, which must not return. Only `rc` has `rt_rc_try_alloc`, and only for classes without cycles | the program stops with a message | T26 at the latest |
| 3 | `gc.get_objects` and `gc.get_referrers` | no list of objects | keep a list in the runtime, which costs two words for each object | T26 |
| 4 | several threads that change objects | one | the global lock (PLAN.md, D10) | nothing now |
| 5 | `gc.disable` | no function for it | `rt_rel_draining` other than 0 keeps a collection from starting by itself, and `rt_gc_collect` still works. Read in the source, not tested | nothing |
| 6 | a long chain of objects dies without a stack overflow | the runtime's work: zgc only offers `rt_rel_draining`, which keeps collections away while releases that were put off are finished | `release` recurses, once for each object in the chain | T13 |

## Changes to propose to zgc

Each is a separate pull request in pyrlyn/zgc, started only after the owner says yes to it
(PLAN.md, D17).

1. A function that the collector calls with the garbage it found, before it changes or frees any of
   it, and that says which objects to keep (gap 1). T26 cannot be done without it.
2. `rt_rc_try_alloc` for every collector and for classes with cycles (gap 2).
3. A function that visits every object of the tracing region (gap 3).

`memory.zig` refuses to compile with another `ZGC_API_VERSION`. When zgc raises it, review the
table of header bits and `memory.zig`, then change the number there.

---
status: todo
priority: P3
complexity: 4
readiness: 0%
agent:
---

# T43. Decide how to support C extensions

NumPy and similar packages decide whether many users can move. The answer is expensive whichever it is.

Phase: 6, Standard library and threads. Depends on: [T40](../T40/task.md).

## Work

- Prototype a bridge: load CPython in the process, import the extension there and pass values through proxies.
- Measure the cost of a call, of passing an array and of holding objects on both sides, including cycles across the border.
- Build a small extension for `abi3t`, the stable ABI of Python 3.15 that makes `PyObject` opaque, and test whether zpython can implement it on its own objects. Check which major packages ship `abi3t` builds.
- Compare both with implementing the full C API and with HPy.
- Write `docs/extensions.md` with a recommendation for the owner.

## Done when

- The prototype runs a NumPy program and a small extension written by hand.
- The document covers start-up, memory, threads and packaging, with measurements.

Check: the prototype's tests pass, and the owner has the document.

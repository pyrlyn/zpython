---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T13. Object model: types, attributes and descriptors

Attribute lookup and special methods define Python. Everything generic goes through them.

Phase: 2, A running language. Depends on: [T11](../T11/task.md).

## Work

- Type objects that carry zgc's function table, a C3 method resolution order and a version that changes when a type changes.
- Attribute get, set and delete with descriptors, `__getattr__`, `__getattribute__`, `__slots__` and instance dictionaries.
- Shapes: instances that get the same attributes in the same order share one layout. A dictionary is made only when a program asks for it.
- Operator dispatch with reflected methods, `NotImplemented` and the subclass rule; truth, comparison, hash, `repr`.
- Immortal objects that the collector and the counts never touch.

## Done when

- Tests of the lookup order match CPython, including data descriptors, metaclass attributes and diamond inheritance.
- Changing a class attribute changes the version of the class and of every subclass.
- The tests pass in both memory modes with the leak check on.

Check: `zig build test-objects` in both memory modes.

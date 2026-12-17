---
status: todo
priority: P0
complexity: 4
readiness: 0%
agent:
---

# T22. Classes and metaclasses

Real programs define classes, and libraries use every hook Python offers.

Phase: 2, A running language. Depends on: [T20](../T20/task.md), [T21](../T21/task.md).

## Work

- The `class` statement with metaclasses, `__prepare__`, `__init_subclass__`, `__set_name__`, `__class_getitem__` and type parameters.
- `super()`, `property`, `classmethod`, `staticmethod`, operator methods, assignment to `__class__`.
- Changing a class after its definition, and `type(name, bases, namespace)`.
- Subclasses of built-in types.

## Done when

- Programs with the metaclass patterns that `enum` and `abc` use match CPython.
- Patching a method changes the behaviour of existing instances at once, in every configuration.

Check: `mise run test -- classes` in all configurations.

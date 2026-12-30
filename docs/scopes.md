---
title: Scopes
aliases:
  - scopes
tags:
  - zpython
  - spec
---

# Scopes

[scopes.zig](../src/frontend/scopes.zig) decides for each name of a module whether it is a local
variable, a variable shared with an inner function, one of an outer function, or a global. The
reference is CPython 3.15: the scopes, their names and the errors are those of its module `symtable`.

## What `zpython scopes` prints

```python
def outer(a):
    def inner():
        nonlocal a
        a = b
        b = 1
    return inner
```

```
module top line 0
  .outer: local, assigned
  annotation __annotate__ line 1
    ..format: local, referenced, parameter
  function outer line 1
    .a: cell, parameter
    .inner: local, referenced, assigned
    annotation __annotate__ line 2 nested
      ..format: local, referenced, parameter
    function inner line 2 nested
      .a: free, assigned, declared nonlocal
      .b: local, referenced, assigned, maybe unbound
```

A scope has its kind, its name and its line. A name has first its meaning and then what the scope does
with it.

| Meaning | The name is |
|---|---|
| `local` | a variable of this scope. In a class and at module level it is looked up by name |
| `cell` | a variable of this scope that inner functions use too |
| `free` | a variable of an outer scope |
| `explicit global` | declared with `global` |
| `global` | in no scope, so a global or a builtin |

`maybe unbound` is not from `symtable`. A read of such a variable needs a check that it has a value.

## Two passes

The first pass walks the tree in CPython's order, because CPython reports only the first error. It notes for
each scope which names it assigns, reads or declares. The second goes from the module inwards and decides
the meaning, and the variables that inner scopes need come back outwards.

- Names such as `__private` in a class are changed to `_Class__private` before both.
- The compiler's own names start with a dot, such as `.0`, the iterable of a comprehension.
- List, set and dict comprehensions run in the frame of the scope around them. Their names are added to
  that scope, marked `of_comprehension`, and functions in it do not see those. This does not happen in
  annotations and type parameters in a class.
- Annotations, type aliases, type parameters and the bounds and defaults of type parameters have scopes of
  their own. In a class they see the names of the class, which functions in it do not.

## Variables without a value

[unbound.zig](../src/frontend/unbound.zig) walks each function once and keeps the set of variables that may
have no value. Only a deletion adds a variable to it. Loops, handlers, `with` and `finally` can be entered from
several places, so there the set also gets every variable that the function deletes anywhere. An inner
function can run at any time: a variable that it shares always counts as `maybe unbound`, unless it is a
parameter that nothing deletes.

The result can name a variable that always has a value, which costs a check, but it does not miss one.
`test/scopes.py` checks that it includes each variable for which CPython's compiler emits `LOAD_FAST_CHECK`. It
leaves out two cases in which CPython checks more than it has to: from the 65th variable of a function on, and
variables that share their name with one of an inlined comprehension.

## Not here

`return` and `yield` outside of a function, `break` outside of a loop, and the other errors that CPython
finds after its symbol table belong to the lowering to MIR (T10).

See also: [[ast-format]], [[Modules]], [[Architecture]].

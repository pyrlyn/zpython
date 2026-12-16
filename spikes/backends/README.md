# Backend spike

Throwaway code behind [docs/BACKENDS.md](../../docs/BACKENDS.md). It compiles the annotated scalar
functions of `kernels.py` from Python's `ast` to LLVM IR and to zjit IR, runs them ahead of time, in
LLVM's LLJIT and in zjit, and checks every result against CPython.

It supports `int` and `float` locals, `while`, `if` and calls. There are no objects, exceptions or
bigints: a slow path that needs a bigint stops the program.

```sh
python3.14 bench.py 5
```

This needs macOS on Apple silicon (the timers are Darwin's), Zig 0.17.1, LLVM 23 and CPython 3.14 and
3.15. Set `LLVM`, `PY314`, `PY315` and `PYCONFIG` if they are not where `bench.py` looks. zjit is
fetched by Zig at the commit pinned in `zjit_host/build.zig.zon`.

| File | Contents |
|---|---|
| `emit.py` | `ast` to LLVM IR or zjit IR, with four models of `int` |
| `rt.c` | slow-path helpers, and the C API calls of the boxed model |
| `aot_main.c`, `lljit_host.c`, `zjit_host/` | the three runners |
| `results.json` | the run quoted in the document |

---
title: Usage
tags:
  - zpython
  - guide
---

# Usage

> [!warning] Nothing runs yet
> The executable cannot compile or run Python yet. It has `ast`, `help` and `version`. The commands and
> flags of the plan are listed under [[#Planned commands and flags]].

## Install

There is no release and no package. Build from source ([[Build]]):

```sh
mise install
mise run build            # zig-out/bin/zpython
```

## Commands

```
Usage: zpython <command> [file]

Commands:
  ast      print the syntax tree of a Python file, for work on zpython
  help     print this help
  scopes   print what each name of a Python file means, for work on zpython
  version  print the versions of zpython, of the toolchain that built it
           and of the Python language it compiles
```

### `zpython ast <file>`

Prints the syntax tree of a Python file as `ast.dump(tree, include_attributes=True)` does, on one
line, and exits with code 0. It is a tool for work on zpython itself.

zpython parses the file itself ([[parser|Parser]]), so no Python has to be installed. A file with a
syntax error gives CPython's message with the line and the column on stderr.

### `zpython help`

Prints the usage text to stdout and exits with code 0.

### `zpython scopes <file>`

Prints each scope of a Python file and what its names mean, and exits with code 0. It is a tool for
work on zpython itself; [[scopes|Scopes]] explains the output. It parses the file as `zpython ast` does.

### `zpython version`

Prints four lines to stdout and exits with code 0: the zpython version from `build.zig.zon`, the
Zig version that built it, the LLVM version that `llvm-config` reported at build time, and the
Python language version.

```
$ zig-out/bin/zpython version
zpython 0.1.0-dev
zig 0.17.1
llvm 22.1.8
python 3.15
```

The last line is the language version, not the patch release of the reference CPython.

### Errors

Every error goes to stderr. A file that is not valid Python exits with code 1, everything else with
code 2.

| Input | Message |
|---|---|
| no command | the usage text |
| an unknown command, such as `zpython frob` | `zpython: unknown command "frob"; run "zpython help" for the list` |
| an extra argument, such as `zpython version -x` | `zpython version: unexpected argument "-x"` |
| `zpython ast` or `zpython scopes` without a file | `zpython ast: expected a Python file` |
| `zpython scopes` on a file that misuses a name | CPython's error, `a.py:2:3: SyntaxError: no binding for nonlocal 'x' found` |
| a file that CPython rejects | its error with line and column, `a.py:2:5: SyntaxError: '(' was never closed`; without a line or a column where CPython names none |
| code that nests more than 1000 levels deep | `a.py:2:1002: zpython: the code nests more than 1000 levels deep` |
| a file that cannot be read | `zpython: cannot read a.py: No such file or directory` |
| no `python3.15` on `PATH` | `zpython: needs CPython 3.15 to parse Python, and there is no "python3.15" on PATH; install it, for example with ...` |

No command takes flags, and there is no configuration file or environment
variable.

## Planned commands and flags

These come from [PLAN.md](../PLAN.md) and the [README](../README.md). None is implemented:
today `zpython build` and `zpython run` are unknown commands.

| Planned | Meaning in the plan |
|---|---|
| `zpython build` | compile ahead of time through LLVM into a standalone executable |
| `zpython run` | compile while the program runs: zjit first, LLVM for hot code |
| `--memory=gc` | count references and collect cycles through zgc (default) |
| `--memory=arc` | count references only; cycles leak and can be reported |
| `--strict` | refuse code without annotations in the user's own modules |
| `--jit=baseline` | never load libLLVM in `zpython run` |
| `--gc=incremental` | use zgc's `incremental` library in GC mode |
| `--arc-cycles=report` | show leaked cycles in ARC mode |
| `--include` | add a module that is imported by a computed name to an ahead-of-time build |

The name and details of `--strict` are a default of PLAN.md §12, an open question for the owner.
See [[Architecture#Planned pipeline]] for how the modes fit together.

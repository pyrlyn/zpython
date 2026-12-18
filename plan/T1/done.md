# T1. Scaffold the build, the CLI and CI: done

Pull request: [#5](https://github.com/pyrlyn/zpython/pull/5).

## What was done

- `mise.toml` pins Zig 0.17.1, LLVM 22.1.8 (`conda:llvmdev`, as zgo does) and CPython 3.15.3, and defines `build`, `test`, `fmt` and `ci`. Each task calls a step of `build.zig`, so `mise run ci` and `zig build ci` are the same.
- `build.zig` and `build.zig.zon`. The build refuses any Zig other than the pinned one, reads the LLVM version from `llvm-config`, and holds the Python language version (3.15, D12).
- `src/main.zig`: `zpython help` and `zpython version`. A missing command, an unknown command and an extra argument are errors with exit code 2.
- The directories of PLAN.md §10 that did not exist, each with a `.gitkeep`.
- `.github/workflows/ci.yml` runs `mise run ci` on `macos-15` (arm64) and `ubuntu-24.04` (x86-64). It has the shape of zgo's workflow, with the same pinned actions.
- `AGENTS.md` and `toolchain.md`. The status lines in `PLAN.md` and `README.md` no longer say that there is no code.

Reused: the structure of zgo's `build.zig`, `src/main.zig`, `mise.toml` and workflow (pyrlyn/zgo, T01). No code is shared; the files are copied and reduced. No third-party dependency was added.

## Evidence for "Done when"

Local runs are on macOS 27 arm64. The CI run is [50301195563](https://github.com/pyrlyn/zpython/actions/runs/50301195563), on commit `d866a8e`.

### A fresh clone builds with `mise install && mise run build`

- Both CI jobs start from a clean runner and a fresh checkout, install the three tools with mise, and build as a part of `mise run ci`. Both passed.
- Locally, in a new clone of the branch: `mise install` and `mise run build` exit with 0, and `zig-out/bin/zpython version` prints the versions below. The tools were already in mise's local store there, so only CI shows the installation from nothing.

### `zpython version` prints the zpython, Zig, LLVM and Python language versions

```
$ zig-out/bin/zpython version
zpython 0.1.0-dev
zig 0.17.1
llvm 22.1.8
python 3.15
```

Tests, all part of `mise run test`:

- the unit test "version names zpython, Zig, LLVM and the Python language";
- the step "zpython version", which runs the built executable and compares its output;
- the step "the reference CPython", which fails when `python3` on `PATH` is not Python 3.15;
- the unit tests for `help`, a missing command, an unknown command and an extra argument, and the step "zpython with an unknown command", which checks the message and exit code 2 of the built executable.

The tests were written first and failed against a `run` that did nothing: `Build Summary: 4/8 steps succeeded (3 failed); 0/3 tests passed (3 failed)`.

### CI fails on unformatted code and on a failing test

CI runs `mise run ci` and nothing else, so its result is the exit code of that command. Shown locally, without pushing a broken commit:

Unformatted code, after appending `fn   unformatted( ) void {}` to `src/main.zig`:

```
$ mise run ci; echo "exit $?"
+- fmt-check
   +- zig fmt --check failure
error: src/main.zig: non-conforming formatting
error: process exited with code 1
Build Summary: 10/13 steps succeeded (1 failed); 3/3 tests passed
exit 1
```

A failing test, after changing the expected exit code of `help` from 0 to 1 in the first unit test:

```
$ mise run ci; echo "exit $?"
error: 'main.test.help goes to stdout, a missing command is a usage error' failed:
       expected 1, found 0
Build Summary: 10/13 steps succeeded (1 failed); 2/3 tests passed (1 failed)
[ci] ERROR task failed
exit 1
```

With both changes reverted, `mise run ci` exits with 0.

### Check: `mise run ci` passes on both hosts from a clean clone

Run 50301195563: "Linux x86_64" passed in 1m23s and "macOS arm64" passed.

## Choices the task left open

- **CPython is pinned to the patch release 3.15.3**, not to `3.15`, so that every host compares with the same reference. `zpython version` prints the language version, `3.15`.
- **`toolchain.md` is in the repository root**, next to `AGENTS.md`, as the task names it without a directory.
- **The Zig version is written in `build.zig.zon`** (`minimum_zig_version`) instead of a separate `.zigversion` file as in zgo.
- **The build has no `-Dtarget`**: LLVM is found on the host, as in zgo. Cross-compiling zpython itself is not part of any task so far.

## Left open

- LLVM is installed and its version recorded, but nothing links against it. T3 binds it.
- The placeholder directories are empty until their tasks.

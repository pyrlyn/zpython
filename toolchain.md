# Toolchain

[mise](https://mise.jdx.dev) installs every tool at the version pinned in [`mise.toml`](mise.toml). `mise install` is the only setup step, on a developer's machine and in CI.

| Tool | Version | mise entry | Used for |
|---|---|---|---|
| Zig | 0.17.1 | `zig` | compiles zpython and runs the build (`build.zig`) |
| LLVM | 22.1.8 | `conda:llvmdev` | the code generator for `zpython build` and for hot code in `zpython run` ([docs/LLVM.md](docs/LLVM.md)) |
| CPython | 3.15.3 | `python` | the reference that tests compare with, the parser of the frontend until T49 (PLAN.md D5), and later the source of `lib/` |
| mise | 2026.12.1 | `.github/workflows/ci.yml` | installs the tools above in CI |

Zig and LLVM are the versions of PLAN.md D20, the same as zrust and zgo. The Python language version is 3.15 (D12); the patch release of CPython is pinned so that every host tests against the same reference.

## Where a version is written

- **Zig:** `mise.toml` and `minimum_zig_version` in `build.zig.zon`. `build.zig` refuses to build with any other Zig.
- **LLVM:** `mise.toml` only. `build.zig` asks `llvm-config --version`, and `zpython version` prints the answer. zgo installs LLVM the same way, as the conda-forge package `llvmdev`, which has builds for macOS arm64 and Linux x86-64.
- **Python:** `mise.toml` for the CPython release, and `python_version` in `build.zig` for the language version. A test fails when `python3` on `PATH` is another language version.
- **mise:** `.github/workflows/ci.yml`.

To change a version, change it in each of these places and in the table above, in one pull request, and run `mise install && mise run ci`. Changing Zig or LLVM changes PLAN.md D20, which is the owner's decision.

## Hosts

CI runs `mise run ci` on Linux x86-64 (`ubuntu-24.04`), then on macOS arm64 (`macos-15`). Windows is not a goal before the first release (PLAN.md §1).

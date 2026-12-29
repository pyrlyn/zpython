> [!WARNING]
> **In development.** This project has no stable release yet.

<h1><picture><source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg"><img src="assets/logo.svg" width="32" height="32" align="absmiddle" alt=""></picture> zpython</h1>

A compiler from Python to native code, written in Zig. Early stage: the build, the command line and CI exist, the compiler does not yet. The table shows what is planned.

| | What it does |
|---|---|
| `zpython build` | Compiles ahead of time through LLVM into a standalone executable |
| `zpython run` | Compiles while the program runs: [zjit](https://github.com/pyrlyn/zjit) first, LLVM for hot code |
| `--memory=gc` | Counts references and collects cycles through [zgc](https://github.com/pyrlyn/zgc) (default) |
| `--memory=arc` | Counts references only; cycles leak and can be reported |
| `--strict` | Refuses code without annotations in your own modules; by default it compiles to slower generic code |

The target language is Python 3.15. Annotated code gets typed machine code. Built programs need neither Python nor LLVM to run.

## Build

[mise](https://mise.jdx.dev) installs the pinned tools ([toolchain.md](toolchain.md)).

```sh
mise install
mise run build            # zig-out/bin/zpython
zig-out/bin/zpython version
mise run ci               # formatting check, build and tests
```

## Documents

- [docs/Home.md](docs/Home.md): the map of the documentation, which is kept as an Obsidian vault.
- [RESEARCH.md](RESEARCH.md): prior art, why Python is hard to compile, and the reasons for this design.
- [PLAN.md](PLAN.md): architecture, decisions, open questions, phases and the list of tasks.
- [plan/](plan/): one folder for each task.
- [spikes/](spikes/README.md): experiments and first measurements.
- [AGENTS.md](AGENTS.md): the rules of this repository in short.
- [AGENT_PROMPT.md](AGENT_PROMPT.md): instructions for a coding agent that works through the plan.

Sibling projects: [zgo](https://github.com/pyrlyn/zgo), [zrust](https://github.com/pyrlyn/zrust), [zjar](https://github.com/pyrlyn/zjar).

## License

Apache License 2.0. See [LICENSE](LICENSE).

zpython is an independent project. It is not affiliated with or endorsed by the Python Software Foundation.

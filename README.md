# ZPython

An experimental compiler from Python to native code, written in Zig. Two modes are planned:

- **AOT:** LLVM produces a standalone executable.
- **JIT:** [zjit](https://github.com/pyrlyn/zjit) compiles everything quickly, and LLVM recompiles what stays hot.

Memory is managed by [zgc](https://github.com/pyrlyn/zgc), with a choice of reference counting alone (ARC) or with cycle
collection (GC).

**Status:** research. There is no compiler yet.

- [docs/RESEARCH.md](docs/RESEARCH.md): prior art, measurements, proposed design, order of work and open questions.
- [spikes/](spikes): the experiments behind the numbers.

## License

Apache License 2.0. See [LICENSE](LICENSE).

## Disclaimer

ZPython is an independent project. It is not affiliated with or endorsed by the Python Software Foundation. "Python" is
a registered trademark of the Python Software Foundation.

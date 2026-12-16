---
status: todo
priority: P3
complexity: 4
readiness: 0%
agent:
---

# T42. Run module top levels at build time

Start-up of an AOT program is spent creating classes and functions that are the same every time.

Phase: 6, Standard library and threads. Depends on: [T36](../T36/task.md), [T38](../T38/task.md).

## Work

- An opt-in `--snapshot` for chosen modules: run the top level at build time in zpython's own JIT and write the objects into the executable.
- Refuse objects that cannot be stored, such as files, sockets and threads, and name them.
- Run user code at build time in a separate process without network access.

## Done when

- A program with a snapshot prints the same output as without one.
- Two builds of the same source give identical files.
- Start-up time is recorded with and without it, for a program that uses `argparse`, `json` and `dataclasses`.

Check: `mise run test` with `--snapshot`, and a comparison of two builds.

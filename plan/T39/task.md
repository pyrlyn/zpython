---
status: todo
priority: P1
complexity: 3
readiness: 0%
agent:
---

# T39. Operating system modules

Command-line tools and services need files, processes and sockets.

Phase: 6, Standard library and threads. Depends on: [T37](../T37/task.md).

## Work

- `posix`, `_stat`, `_posixsubprocess`, `select`, `_socket`, `_signal`, `fcntl` and `_locale`.
- Signals delivered between Python operations, with `KeyboardInterrupt`.
- `subprocess`, `pathlib`, `tempfile` and `shutil` on top.

## Done when

- The CPython tests for each module pass on macOS and Linux, or each failure is listed with a reason.
- Ctrl-C stops a running loop in all configurations.

Check: `mise run test-stdlib -- os` on both hosts.

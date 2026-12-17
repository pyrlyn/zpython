#!/bin/sh
# Builds costs.zig and runs it next to costs.py. Pass the Python interpreters to compare with as arguments;
# one that has an experimental JIT runs twice. Example: ./run.sh python3.14 python3.15
set -eu
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
zig build-exe costs.zig -O ReleaseFast -lc --cache-dir "$out/cache" -femit-bin="$out/costs"
"$out/costs"
for py in "$@"; do
    PYTHON_JIT=0 "$py" costs.py
    if "$py" -c 'import sys; sys.exit(not (hasattr(sys, "_jit") and sys._jit.is_available()))'; then
        PYTHON_JIT=1 "$py" costs.py
    fi
done

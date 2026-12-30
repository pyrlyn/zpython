//! Asks CPython for the syntax tree of a file (PLAN.md, D5). It is the
//! frontend's parser until the one in Zig exists (T49).

const std = @import("std");
const ast = @import("ast.zig");
const ast_reader = @import("ast_reader.zig");
const versions = @import("versions");

const script = @embedFile("ast_export.py");
const executable = "python" ++ versions.python;

/// Far more than the tree of any file that CPython can parse in a sensible time.
const max_output = 1 << 30;

/// Null when there is no answer; `err` then has the reason. What CPython says
/// about the file besides, its warnings, goes to `err` in any case.
pub fn parse(arena: std.mem.Allocator, io: std.Io, path: []const u8, err: *std.Io.Writer) !?ast.Result {
    const child = std.process.run(arena, io, .{
        // -I: no module of the current directory and no PYTHON* variable gets
        // in. -S: the script needs no site-packages.
        .argv = &.{ executable, "-I", "-S", "-c", script, versions.python, path },
        .stdout_limit = .limited(max_output),
        .stderr_limit = .limited(1 << 20),
    }) catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => {
            try err.writeAll("zpython: needs CPython " ++ versions.python ++ " to parse Python, and there is no \"" ++
                executable ++ "\" on PATH; install it, for example with `mise install python@" ++ versions.python ++ "`\n");
            return null;
        },
        else => {
            try err.print("zpython: cannot run \"" ++ executable ++ "\": {t}\n", .{failure});
            return null;
        },
    };
    try err.writeAll(child.stderr);
    switch (child.term) {
        .exited => |code| switch (code) {
            0 => {},
            // The script has said why.
            2 => return null,
            else => {
                try err.print("zpython: \"" ++ executable ++ "\" stopped with exit code {d}\n", .{code});
                return null;
            },
        },
        else => {
            try err.writeAll("zpython: \"" ++ executable ++ "\" was stopped\n");
            return null;
        },
    }
    return ast_reader.read(arena, child.stdout) catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTree => {
            try err.writeAll("zpython: \"" ++ executable ++ "\" wrote something that is not a syntax tree\n");
            return null;
        },
    };
}

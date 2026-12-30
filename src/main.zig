const std = @import("std");
const builtin = @import("builtin");
const versions = @import("versions");
const ast_dump = @import("frontend/ast_dump.zig");
const cpython = @import("frontend/cpython.zig");
const Writer = std.Io.Writer;

const usage =
    \\zpython compiles Python to native code.
    \\
    \\Usage: zpython <command> [file]
    \\
    \\Commands:
    \\  ast      print the syntax tree of a Python file, for work on zpython
    \\  help     print this help
    \\  version  print the versions of zpython, of the toolchain that built it
    \\           and of the Python language it compiles
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [1024]u8 = undefined;
    var out: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &out_buffer);
    var err_buffer: [1024]u8 = undefined;
    var err: std.Io.File.Writer = .initStreaming(.stderr(), init.io, &err_buffer);

    const exit_code = try run(arena, init.io, args[@min(1, args.len)..], &out.interface, &err.interface);
    try out.interface.flush();
    try err.interface.flush();
    return exit_code;
}

/// Runs one command line, without the program name, and returns the exit code.
/// Memory comes from `arena` and is not freed.
fn run(arena: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *Writer, err: *Writer) !u8 {
    if (args.len == 0) {
        try err.writeAll(usage);
        return 2;
    }
    const command = std.meta.stringToEnum(enum { ast, help, version }, args[0]) orelse {
        try err.print("zpython: unknown command \"{s}\"; run \"zpython help\" for the list\n", .{args[0]});
        return 2;
    };
    const expected: usize = if (command == .ast) 2 else 1;
    if (args.len > expected) {
        try err.print("zpython {t}: unexpected argument \"{s}\"\n", .{ command, args[expected] });
        return 2;
    }
    if (args.len < expected) {
        try err.print("zpython {t}: expected a Python file\n", .{command});
        return 2;
    }
    switch (command) {
        .ast => switch (try cpython.parse(arena, io, args[1], err) orelse return 2) {
            .module => |module| {
                try ast_dump.dump(arena, module, out);
                try out.writeByte('\n');
            },
            .failure => |failure| {
                try err.writeAll(args[1]);
                if (failure.line != 0) try err.print(":{d}", .{failure.line});
                if (failure.line != 0 and failure.column != 0) try err.print(":{d}", .{failure.column});
                try err.print(": {s}: {s}\n", .{ failure.type, failure.message });
                return 1;
            },
        },
        .help => try out.writeAll(usage),
        .version => try out.print("zpython {s}\nzig {s}\nllvm {s}\npython {s}\n", .{
            versions.zpython, builtin.zig_version_string, versions.llvm, versions.python,
        }),
    }
    return 0;
}

fn expectRun(args: []const []const u8, exit_code: u8, out: []const u8, err: []const u8) !void {
    var out_buffer: [1024]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_writer: Writer = .fixed(&out_buffer);
    var err_writer: Writer = .fixed(&err_buffer);
    try std.testing.expectEqual(exit_code, try run(std.testing.failing_allocator, std.testing.io, args, &out_writer, &err_writer));
    try std.testing.expectEqualStrings(out, out_writer.buffered());
    try std.testing.expectEqualStrings(err, err_writer.buffered());
}

test "help goes to stdout, a missing command is a usage error" {
    try expectRun(&.{"help"}, 0, usage, "");
    try expectRun(&.{}, 2, "", usage);
}

test "version names zpython, Zig, LLVM and the Python language" {
    const expected = "zpython " ++ versions.zpython ++ "\nzig " ++ builtin.zig_version_string ++
        "\nllvm " ++ versions.llvm ++ "\npython " ++ versions.python ++ "\n";
    try expectRun(&.{"version"}, 0, expected, "");
}

test "unknown commands and extra arguments are errors" {
    try expectRun(&.{"frob"}, 2, "", "zpython: unknown command \"frob\"; run \"zpython help\" for the list\n");
    try expectRun(&.{ "version", "-x" }, 2, "", "zpython version: unexpected argument \"-x\"\n");
    try expectRun(&.{ "ast", "a.py", "b.py" }, 2, "", "zpython ast: unexpected argument \"b.py\"\n");
    try expectRun(&.{"ast"}, 2, "", "zpython ast: expected a Python file\n");
}

test {
    _ = ast_dump;
    _ = cpython;
}

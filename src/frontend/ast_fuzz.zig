//! Damages Python files and parses them, and exported syntax trees and reads
//! them. A crash, a hang, or memory out of proportion to the input fails; an
//! error is a good answer. The scopes of what is still a program are resolved.
//!
//! Usage: ast_fuzz iterations|seconds <number> <Python or tree file>...
//!
//! A panic has printed the seed before: the runs are repeatable by it.

const std = @import("std");
const ast_dump = @import("ast_dump.zig");
const ast_reader = @import("ast_reader.zig");
const parser = @import("parser.zig");
const scopes = @import("scopes.zig");

/// The biggest node for each byte of input, and the arena grows in steps.
const max_memory_per_byte = 1024;
/// For the table of the characters by name, which a file needs once.
const max_fixed_memory = 8 << 20;
const max_milliseconds = 2000;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const for_seconds = std.mem.eql(u8, args[1], "seconds");
    const limit = try std.fmt.parseInt(u64, args[2], 10);
    const files = try arena.alloc([]const u8, args.len - 3);
    for (files, args[3..]) |*file, path| {
        file.* = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited);
    }

    const start: std.Io.Timestamp = .now(init.io, .awake);
    // A run by iterations is the same each time, one by time looks further.
    const seed: u64 = if (for_seconds) @truncate(@as(u96, @bitCast(std.Io.Timestamp.now(init.io, .real).nanoseconds))) else 8;
    std.debug.print("seed {d}\n", .{seed});
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();

    var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    var input: std.ArrayList(u8) = .empty;
    var runs: u64 = 0;
    var modules: u64 = 0;
    var failures: u64 = 0;
    var slowest: i64 = 0;
    while (if (for_seconds) start.untilNow(init.io, .awake).toSeconds() < limit else runs < limit) : (runs += 1) {
        input.clearRetainingCapacity();
        const file = files[random.uintLessThan(usize, files.len)];
        const is_tree = std.mem.startsWith(u8, file, ast_reader.magic);
        // A few lines of a program: one mistake hides what is behind it.
        const lines = if (is_tree) file else someLines(random, file);
        try input.appendSlice(arena, lines);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| try damage(arena, random, &input, files, !is_tree);

        const before: std.Io.Timestamp = .now(init.io, .awake);
        _ = memory.reset(.free_all);
        const answer = if (is_tree) ast_reader.read(memory.allocator(), input.items) else parser.parse(memory.allocator(), input.items);
        const used = memory.queryCapacity();
        if (used > max_memory_per_byte * input.items.len + max_fixed_memory) {
            std.debug.panic("run {d}: {d} bytes of memory for {d} bytes: \"{f}\"", .{ runs, used, input.items.len, std.zig.fmtString(input.items) });
        }
        if (answer) |result| switch (result) {
            .module => |module| {
                modules += 1;
                var discarding: std.Io.Writer.Discarding = .init(&.{});
                try ast_dump.dump(memory.allocator(), module, &discarding.writer);
                if (!is_tree) _ = try scopes.analyze(memory.allocator(), module);
            },
            .failure => failures += 1,
        } else |err| switch (err) {
            error.InvalidTree => {},
            error.OutOfMemory => return err,
        }
        const milliseconds = before.untilNow(init.io, .awake).toMilliseconds();
        slowest = @max(slowest, milliseconds);
        if (milliseconds > max_milliseconds) std.debug.panic("run {d} took {d} ms: \"{f}\"", .{ runs, milliseconds, std.zig.fmtString(input.items) });
    }
    std.debug.print("{d} damaged files in {d} s: {d} read as a tree, {d} as a syntax error, the rest refused; the slowest took {d} ms\n", .{
        runs, start.untilNow(init.io, .awake).toSeconds(), modules, failures, slowest,
    });
}

/// What starts, ends or joins something in a program.
const pieces = [_][]const u8{
    "(",         ")",        "[",              "]",       "{",      "}",       ",",      ":",                     ";",    ".",      "...",     "->",    "!",
    ":=",        "=",        "==",             "<>",      "+=",     "*",       "**",     "@",                     "~",    "\\\n",   "\n",      "\n ",   "\t",
    "\"",        "'",        "\"\"\"",         "'''",     "f\"",    "t'''",    "rb'",    "f\"{",                  "}}",   "{{",     "!r",      "#",     "\x00",
    "\r",        "\x0c",
    "é",
    "\u{1d400}", "\xff",     "\\N{DIGIT ONE}", "\\u12",   "1_0",    "0x",      "1e",     "2j",                    " if ", " else ", "\nelif ", " for ", " in ",
    " not ",     " lambda ", " await ",        " yield ", "\ndef ", "class ",  "async ", "with ",                 " as ", "match ", "case ",   "try:",  "except* ",
    "type ",     "import ",  "from ",          "global ", "del ",   "return ", "None",   "\n# coding: latin-1\n",
};

/// From a line without indentation to the end of a later one, so that a part
/// of the results is still a program.
fn someLines(random: std.Random, file: []const u8) []const u8 {
    if (file.len == 0) return file;
    var start = random.uintLessThan(usize, file.len);
    while (start > 0 and !(file[start - 1] == '\n' and std.ascii.isAlphabetic(file[start]))) start -= 1;
    const least = @min(start + random.uintAtMost(usize, 1000), file.len);
    const end = std.mem.findPos(u8, file, least, "\n") orelse file.len;
    return file[start..end];
}

/// Changes one place of `input`. The bytes in front of it stay readable, so
/// the place is a random one and not only the start.
fn damage(arena: std.mem.Allocator, random: std.Random, input: *std.ArrayList(u8), files: []const []const u8, is_program: bool) !void {
    if (input.items.len == 0) return;
    const at = random.uintLessThan(usize, input.items.len);
    const len = random.uintAtMost(usize, @min(input.items.len - at, 64));
    if (is_program and random.uintLessThan(u8, 3) != 0) {
        const piece = pieces[random.uintLessThan(usize, pieces.len)];
        // Now and then many of them, for what nests.
        const times = if (random.uintLessThan(u8, 16) == 0) random.uintLessThan(usize, 1500) else 1;
        for (0..times) |_| try input.insertSlice(arena, at, piece);
        return;
    }
    switch (random.uintLessThan(u8, 7)) {
        0 => input.items[at] = random.int(u8),
        1 => input.items[at] ^= @as(u8, 1) << random.int(u3),
        // The ends of the ranges of numbers, lengths and tags.
        2 => input.items[at] = ([_]u8{ 0, 1, 2, 0x7F, 0x80, 0xFF })[random.uintLessThan(usize, 6)],
        3 => input.shrinkRetainingCapacity(at),
        4 => input.replaceRangeAssumeCapacity(at, len, ""),
        // Often a whole node, so that the result is a tree again.
        5 => {
            const copy = try arena.dupe(u8, input.items[at..][0..len]);
            defer arena.free(copy);
            for (0..random.intRangeAtMost(usize, 1, 8)) |_| try input.insertSlice(arena, at, copy);
        },
        else => {
            const other = files[random.uintLessThan(usize, files.len)];
            const from = random.uintLessThan(usize, other.len);
            try input.replaceRange(arena, at, len, other[from..][0..@min(len, other.len - from)]);
        },
    }
}

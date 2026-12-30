//! Damages syntax trees and reads them. A crash, a hang, or memory out of
//! proportion to the input fails; an error of the reader is a good answer.
//!
//! Usage: ast_fuzz iterations|seconds <number> <tree file>...
//!
//! A panic has printed the seed before: the runs are repeatable by it.

const std = @import("std");
const ast_dump = @import("ast_dump.zig");
const ast_reader = @import("ast_reader.zig");

/// The biggest node for each byte of input, and the arena grows in steps.
const max_memory_per_byte = 1024;
const max_milliseconds = 2000;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const for_seconds = std.mem.eql(u8, args[1], "seconds");
    const limit = try std.fmt.parseInt(u64, args[2], 10);
    const trees = try arena.alloc([]const u8, args.len - 3);
    for (trees, args[3..]) |*tree, path| {
        tree.* = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited);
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
        try input.appendSlice(arena, trees[random.uintLessThan(usize, trees.len)]);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| try damage(arena, random, &input, trees);

        const before: std.Io.Timestamp = .now(init.io, .awake);
        _ = memory.reset(.free_all);
        if (ast_reader.read(memory.allocator(), input.items)) |result| switch (result) {
            .module => |module| {
                modules += 1;
                const used = memory.queryCapacity();
                if (used > max_memory_per_byte * (input.items.len + 1024)) {
                    std.debug.panic("run {d}: {d} bytes of memory for {d} bytes", .{ runs, used, input.items.len });
                }
                var discarding: std.Io.Writer.Discarding = .init(&.{});
                try ast_dump.dump(memory.allocator(), module, &discarding.writer);
            },
            .failure => failures += 1,
        } else |err| switch (err) {
            error.InvalidTree => {},
            error.OutOfMemory => return err,
        }
        const milliseconds = before.untilNow(init.io, .awake).toMilliseconds();
        slowest = @max(slowest, milliseconds);
        if (milliseconds > max_milliseconds) std.debug.panic("run {d} took {d} ms", .{ runs, milliseconds });
    }
    std.debug.print("{d} damaged trees in {d} s: {d} read as a tree, {d} as a syntax error, the rest refused; the slowest took {d} ms\n", .{
        runs, start.untilNow(init.io, .awake).toSeconds(), modules, failures, slowest,
    });
}

/// Changes one place of `input`. The bytes in front of it stay readable, so
/// the place is a random one and not only the start.
fn damage(arena: std.mem.Allocator, random: std.Random, input: *std.ArrayList(u8), trees: []const []const u8) !void {
    if (input.items.len == 0) return;
    const at = random.uintLessThan(usize, input.items.len);
    const len = random.uintAtMost(usize, @min(input.items.len - at, 64));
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
            const other = trees[random.uintLessThan(usize, trees.len)];
            const from = random.uintLessThan(usize, other.len);
            try input.replaceRange(arena, at, len, other[from..][0..@min(len, other.len - from)]);
        },
    }
}

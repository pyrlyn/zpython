//! A program that contains the LLVM binding and says whether libLLVM is among
//! its loaded libraries, before and after `Library.open`. It is a program of
//! its own because every other test loads LLVM into its process.

const std = @import("std");
const builtin = @import("builtin");
const llvm = @import("binding.zig");

pub fn main(init: std.process.Init) !void {
    var buffer: [64]u8 = undefined;
    var out: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    try out.interface.print("before: {}\n", .{isLoaded()});
    var reason: []u8 = &.{};
    _ = llvm.Library.open(init.gpa, &reason) catch |err| {
        std.debug.print("{t}: {s}\n", .{ err, reason });
        return err;
    };
    try out.interface.print("after: {}\n", .{isLoaded()});
    try out.interface.flush();
}

fn isLoaded() bool {
    switch (builtin.os.tag) {
        .macos => for (0.._dyld_image_count()) |index| {
            // Null when another thread has just unloaded the image.
            const name = _dyld_get_image_name(@intCast(index)) orelse continue;
            if (isLlvm(std.mem.span(name))) return true;
        },
        .linux => std.posix.dl_iterate_phdr({}, error{Found}, struct {
            fn check(info: *std.posix.dl_phdr_info, _: usize, _: void) error{Found}!void {
                if (info.name) |name| if (isLlvm(std.mem.span(name))) return error.Found;
            }
        }.check) catch return true,
        else => comptime unreachable,
    }
    return false;
}

fn isLlvm(path: []const u8) bool {
    return std.mem.startsWith(u8, std.fs.path.basename(path), "libLLVM");
}

extern "c" fn _dyld_image_count() u32;
extern "c" fn _dyld_get_image_name(index: u32) ?[*:0]const u8;

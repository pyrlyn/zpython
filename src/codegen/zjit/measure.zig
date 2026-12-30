//! Compile time and executable memory of many small functions in zjit.
//!
//!   measure runtime|pool small|generic
//!
//! `runtime` gives each function a mapping of its own (`JitRuntime`), `pool` appends functions to
//! shared chunks (`JitPool`). `small` is `x + n`. `generic` has the shape of baseline code for
//! `x + n`: the sum with an overflow check, a slow-path call of the runtime, a value and an error
//! flag. One process measures one configuration, because the resident memory is the peak of the
//! process. docs/zjit.md has the results.
const std = @import("std");
const builtin = @import("builtin");
const jit = @import("pyrlyn_jit");
const ir = jit.ir;

const compiler = switch (builtin.cpu.arch) {
    .aarch64 => jit.aarch64_compiler,
    .x86_64 => jit.x86_64_compiler,
    else => @compileError("zjit has no compiler for this processor"),
};

const count = 10_000;

const Memory = enum { runtime, pool };
const Shape = enum { small, generic };
const Result = extern struct { value: i64, failed: i64 };

fn slowAdd(x: i64, y: i64) callconv(.c) Result {
    const sum, const overflow = @addWithOverflow(x, y);
    return .{ .value = sum, .failed = overflow };
}

fn build(f: *ir.Func, shape: Shape, number: i64) !void {
    f.params = 1;
    f.num_vregs = 1;
    const entry = try f.addBlock("entry");
    const n = f.newVReg();
    const sum = f.newVReg();
    try f.emit(entry, .{ .@"const" = .{ .dst = n, .imm = number } });
    try f.emit(entry, .{ .arith = .{ .op = .add, .dst = sum, .a = 0, .b = n } });
    if (shape == .small) return f.emit(entry, .{ .ret = sum });

    f.ret2_ty = .i64;
    const fast = try f.addBlock("fast");
    const slow = try f.addBlock("slow");
    const x_changed = f.newVReg();
    const n_changed = f.newVReg();
    const overflow = f.newVReg();
    const zero = f.newVReg();
    const value = f.newVReg();
    const failed = f.newVReg();
    try f.emit(entry, .{ .arith = .{ .op = .xor, .dst = x_changed, .a = 0, .b = sum } });
    try f.emit(entry, .{ .arith = .{ .op = .xor, .dst = n_changed, .a = n, .b = sum } });
    try f.emit(entry, .{ .arith = .{ .op = .@"and", .dst = overflow, .a = x_changed, .b = n_changed } });
    try f.emit(entry, .{ .@"const" = .{ .dst = zero, .imm = 0 } });
    try f.emit(entry, .{ .cbr = .{ .cond = .ge, .a = overflow, .b = zero, .then = fast, .@"else" = slow } });
    try f.emit(fast, .{ .ret2 = .{ .a = sum, .b = zero } });
    try f.emit(slow, .{ .call = .{ .dst = value, .dst2 = failed, .addr = @intFromPtr(&slowAdd), .args = try f.alloc().dupe(ir.VReg, &.{ 0, n }) } });
    try f.emit(slow, .{ .ret2 = .{ .a = value, .b = failed } });
}

fn nanoseconds() u64 {
    var now: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.MONOTONIC, &now) == 0);
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

fn peakResident() usize {
    var usage: std.c.rusage = undefined;
    std.debug.assert(std.c.getrusage(0, &usage) == 0);
    const unit: usize = if (builtin.os.tag.isDarwin()) 1 else 1024;
    return @as(usize, @intCast(usage.maxrss)) * unit;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    const args = try init.args.toSlice(gpa);
    if (args.len != 3) return error.Usage;
    const memory = std.meta.stringToEnum(Memory, args[1]) orelse return error.Usage;
    const shape = std.meta.stringToEnum(Shape, args[2]) orelse return error.Usage;

    var pool: jit.JitPool.Pool = .init(gpa, .{});
    const own = try gpa.alloc(jit.JitRuntime.Function, count);
    const shared = try gpa.alloc(jit.JitPool.Function, count);
    // Touched now, so they do not count as memory for the code.
    @memset(std.mem.sliceAsBytes(own), 0);
    @memset(std.mem.sliceAsBytes(shared), 0);

    var build_time: u64 = 0;
    var compile_time: u64 = 0;
    var install_time: u64 = 0;
    var code_bytes: usize = 0;
    var mapped: usize = 0;
    var before: usize = 0;
    // The first pass brings the compiler's own memory in and is not counted.
    for (0..2) |pass| {
        if (pass == 1) before = peakResident();
        for (0..count) |i| {
            const start = nanoseconds();
            var f: ir.Func = .init(gpa);
            defer f.deinit();
            try build(&f, shape, @intCast(i));
            const built = nanoseconds();
            var code: jit.CodeBuffer = .init(gpa);
            defer code.deinit();
            _ = try compiler.compile(gpa, &f, &code, .{});
            try code.finalize();
            const compiled = nanoseconds();
            if (pass == 0) continue;
            switch (memory) {
                .runtime => own[i] = try jit.JitRuntime.add(&code),
                .pool => shared[i] = try pool.add(&code),
            }
            install_time += nanoseconds() - compiled;
            compile_time += compiled - built;
            build_time += built - start;
            code_bytes += code.code().len;
            if (memory == .runtime) mapped += own[i].mappedBytes();
        }
    }
    if (memory == .pool) mapped = pool.mapped;
    const resident = peakResident() - before;

    // Every function is called once, which proves that it was compiled for its own number.
    for (0..count) |i| {
        const entry = switch (memory) {
            .runtime => own[i].entry(),
            .pool => @intFromPtr(shared[i].addr),
        };
        const got = switch (shape) {
            .small => @as(*const fn (i64) callconv(.c) i64, @ptrFromInt(entry))(1),
            .generic => @as(*const fn (i64) callconv(.c) Result, @ptrFromInt(entry))(1).value,
        };
        if (got != @as(i64, @intCast(i)) + 1) return error.WrongResult;
    }

    const start = nanoseconds();
    switch (memory) {
        .runtime => for (own) |f| f.release(),
        .pool => for (shared) |f| pool.release(f),
    }
    const release_time = nanoseconds() - start;

    const per = std.time.ns_per_us * count;
    _ = std.c.printf("%s,%s,%.2f,%.2f,%.2f,%.2f,%zu,%zu,%zu\n", args[1].ptr, args[2].ptr, micro(build_time, per), micro(compile_time, per), micro(install_time, per), micro(release_time, per), code_bytes, mapped, resident);
}

fn micro(time: u64, per: comptime_int) f64 {
    return @as(f64, @floatFromInt(time)) / per;
}

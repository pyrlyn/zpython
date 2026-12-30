//! What generic Python code needs from zjit, one test for each construct, and the errors of the
//! constructs that zjit refuses. docs/zjit.md lists the gaps; a test here fails when zjit closes one.
const std = @import("std");
const builtin = @import("builtin");
const jit = @import("pyrlyn_jit");
const ir = jit.ir;
const testing = std.testing;

const compiler = switch (builtin.cpu.arch) {
    .aarch64 => jit.aarch64_compiler,
    .x86_64 => jit.x86_64_compiler,
    else => @compileError("zjit has no compiler for this processor"),
};

/// The C layout of a result with an error flag: two registers on both hosts.
const Result = extern struct { value: i64, failed: i64 };

/// A function under construction: names for the operations that the tests use.
const Build = struct {
    f: ir.Func,
    block: u32 = 0,

    /// A function with `params` parameters, which are the registers 0, 1, ...
    fn init(params: []const ir.Type, result: ir.Type) !Build {
        var b: Build = .{ .f = .init(testing.allocator) };
        errdefer b.f.deinit();
        b.f.name = "f";
        b.f.params = @intCast(params.len);
        b.f.num_vregs = b.f.params;
        b.f.param_types = try b.f.alloc().dupe(ir.Type, params);
        b.f.ret_ty = result;
        _ = try b.f.addBlock("entry");
        return b;
    }

    fn deinit(b: *Build) void {
        b.f.deinit();
    }

    fn emit(b: *Build, op: ir.Op) !void {
        try b.f.emit(b.block, op);
    }

    fn constant(b: *Build, value: i64) !ir.VReg {
        const dst = b.f.newVReg();
        try b.emit(.{ .@"const" = .{ .dst = dst, .imm = value } });
        return dst;
    }

    fn arith(b: *Build, op: ir.Arith, x: ir.VReg, y: ir.VReg) !ir.VReg {
        const dst = b.f.newVReg();
        try b.emit(.{ .arith = .{ .op = op, .dst = dst, .a = x, .b = y } });
        return dst;
    }

    fn float(b: *Build, op: ir.TArith, x: ir.VReg, y: ir.VReg) !ir.VReg {
        const dst = b.f.newVReg();
        try b.emit(.{ .typed = .{ .op = op, .ty = .f64, .dst = dst, .a = x, .b = y } });
        return dst;
    }

    fn slot(b: *Build, size: u32, alignment: u32) !ir.VReg {
        const dst = b.f.newVReg();
        try b.emit(.{ .slot = .{ .dst = dst, .index = try b.f.addSlot(.{ .size = size, .@"align" = alignment }) } });
        return dst;
    }

    /// A call of the address in `callee`.
    fn call(b: *Build, result: ir.Type, callee: ir.VReg, args: []const ir.VReg) !ir.VReg {
        const dst = b.f.newVReg();
        const all = try std.mem.concat(b.f.alloc(), ir.VReg, &.{ &.{callee}, args });
        try b.emit(.{ .call = .{ .dst = dst, .addr = 0, .indirect = true, .args = all, .ret_ty = result } });
        return dst;
    }

    /// A call of the address in `callee` that returns `Result`.
    fn callResult(b: *Build, callee: ir.VReg, args: []const ir.VReg) ![2]ir.VReg {
        const value = b.f.newVReg();
        const failed = b.f.newVReg();
        const all = try std.mem.concat(b.f.alloc(), ir.VReg, &.{ &.{callee}, args });
        try b.emit(.{ .call = .{ .dst = value, .dst2 = failed, .addr = 0, .indirect = true, .args = all } });
        return .{ value, failed };
    }

    fn branch(b: *Build, cond: ir.CondCode, x: ir.VReg, y: ir.VReg, then: u32, otherwise: u32) !void {
        try b.emit(.{ .cbr = .{ .cond = cond, .a = x, .b = y, .then = then, .@"else" = otherwise } });
    }

    fn ret(b: *Build, value: ir.VReg) !void {
        try b.emit(.{ .ret = value });
    }

    /// Generates the machine code into `code`.
    fn compile(b: *Build, code: *jit.CodeBuffer) !void {
        try b.f.verify();
        testing.allocator.free(try b.f.typeCheck(testing.allocator));
        _ = try compiler.compile(testing.allocator, &b.f, code, .{});
        try code.finalize();
    }

    /// Compiles into a mapping of its own; the caller releases it.
    fn install(b: *Build) !jit.JitRuntime.Function {
        var code: jit.CodeBuffer = .init(testing.allocator);
        defer code.deinit();
        try b.compile(&code);
        return jit.JitRuntime.add(&code);
    }
};

fn address(function: anytype) i64 {
    return @bitCast(@as(u64, @intFromPtr(function)));
}

test "a function made with the builder" {
    var b: Build = try .init(&.{ .i64, .i64 }, .i64);
    defer b.deinit();
    try b.ret(try b.arith(.add, 0, 1));
    const code = try b.install();
    defer code.release();
    try testing.expectEqual(42, code.ptr(*const fn (i64, i64) callconv(.c) i64)(40, 2));
}

fn minus(x: i64, y: i64) callconv(.c) i64 {
    return x - y;
}

test "an indirect call" {
    // f(callee, x, y) = callee(x, y) + x, so x lives across the call.
    var b: Build = try .init(&.{ .i64, .i64, .i64 }, .i64);
    defer b.deinit();
    const difference = try b.call(.i64, 0, &.{ 1, 2 });
    try b.ret(try b.arith(.add, difference, 1));
    const code = try b.install();
    defer code.release();
    const f = code.ptr(*const fn (i64, i64, i64) callconv(.c) i64);
    try testing.expectEqual(13, f(address(&minus), 10, 7));
}

test "a call of the runtime by its address" {
    var b: Build = try .init(&.{ .i64, .i64 }, .i64);
    defer b.deinit();
    const dst = b.f.newVReg();
    try b.emit(.{ .call = .{ .dst = dst, .addr = @intFromPtr(&minus), .args = &.{ 1, 0 } } });
    try b.ret(dst);
    const code = try b.install();
    defer code.release();
    try testing.expectEqual(-3, code.ptr(*const fn (i64, i64) callconv(.c) i64)(10, 7));
}

fn half(x: i64) callconv(.c) Result {
    if (@rem(x, 2) != 0) return .{ .value = 0, .failed = 1 };
    return .{ .value = @divExact(x, 2), .failed = 0 };
}

test "a value and an error flag in two registers" {
    // f(callee, x): on failure returns the pair of the callee, else (value + 1, 0).
    var b: Build = try .init(&.{ .i64, .i64 }, .i64);
    defer b.deinit();
    b.f.ret2_ty = .i64;
    const good = try b.f.addBlock("good");
    const bad = try b.f.addBlock("bad");
    const value, const failed = try b.callResult(0, &.{1});
    const zero = try b.constant(0);
    try b.branch(.eq, failed, zero, good, bad);
    b.block = good;
    const next = try b.arith(.add, value, try b.constant(1));
    try b.emit(.{ .ret2 = .{ .a = next, .b = zero } });
    b.block = bad;
    try b.emit(.{ .ret2 = .{ .a = value, .b = failed } });

    const code = try b.install();
    defer code.release();
    const f = code.ptr(*const fn (i64, i64) callconv(.c) Result);
    try testing.expectEqual(Result{ .value = 6, .failed = 0 }, f(address(&half), 10));
    try testing.expectEqual(Result{ .value = 0, .failed = 1 }, f(address(&half), 11));
}

fn sumAndClear(items: [*]i64, count: i64) callconv(.c) i64 {
    var sum: i64 = 0;
    for (items[0..@intCast(count)]) |*item| {
        sum += item.*;
        item.* = 0;
    }
    return sum;
}

test "frame slots whose address escapes" {
    // f(callee, x): stores x, 2x, 3x in a slot, sums them in the callee, then reads what it left.
    var b: Build = try .init(&.{ .i64, .i64 }, .i64);
    defer b.deinit();
    const narrow = try b.slot(1, 1);
    const items = try b.slot(24, 16);
    try b.emit(.{ .store = .{ .base = narrow, .disp = 0, .src = 1, .width = .w8 } });
    var item: ir.VReg = 1;
    for (0..3) |i| {
        try b.emit(.{ .store = .{ .base = items, .disp = @intCast(8 * i), .src = item } });
        item = try b.arith(.add, item, 1);
    }
    var sum = try b.call(.i64, 0, &.{ items, try b.constant(3) });
    for (0..3) |i| {
        const left = b.f.newVReg();
        try b.emit(.{ .load = .{ .dst = left, .base = items, .disp = @intCast(8 * i) } });
        sum = try b.arith(.add, sum, left);
    }
    const byte = b.f.newVReg();
    try b.emit(.{ .load = .{ .dst = byte, .base = narrow, .disp = 0, .width = .w8 } });
    const thousand = try b.constant(1000);
    try b.ret(try b.arith(.add, sum, try b.arith(.mul, byte, thousand)));
    const code = try b.install();
    defer code.release();
    try testing.expectEqual(42 + 7000, code.ptr(*const fn (i64, i64) callconv(.c) i64)(address(&sumAndClear), 7));
}

test "loads and stores of every width" {
    const pattern: u64 = 0xf1e2_d3c4_b5a6_9788;
    inline for (.{ u8, i8, u16, i16, u32, i32, u64 }) |T| {
        const width: ir.Width = switch (@bitSizeOf(T)) {
            8 => .w8,
            16 => .w16,
            32 => .w32,
            else => .w64,
        };
        // f(from, to) stores the value that it loads and returns it, extended to 64 bits.
        var b: Build = try .init(&.{ .i64, .i64 }, .i64);
        defer b.deinit();
        const value = b.f.newVReg();
        const signed = @typeInfo(T).int.signedness == .signed;
        try b.emit(.{ .load = .{ .dst = value, .base = 0, .disp = 8, .width = width, .signed = signed } });
        try b.emit(.{ .store = .{ .base = 1, .disp = -8, .src = value, .width = width } });
        try b.ret(value);
        const code = try b.install();
        defer code.release();

        const from = [2]u64{ 0, pattern };
        var to = [2]u64{ 0, 0 };
        const returned = code.ptr(*const fn (*const [2]u64, *u64) callconv(.c) i64)(&from, &to[1]);
        const Bits = @Int(.unsigned, @bitSizeOf(T));
        const low: Bits = @truncate(pattern);
        const expected: i64 = if (signed) @as(T, @bitCast(low)) else @bitCast(@as(u64, low));
        try testing.expectEqual(expected, returned);
        // Only the bytes of the width are written.
        try testing.expectEqual(low, to[0]);
    }
}

fn scale(x: f64, count: i64) callconv(.c) f64 {
    return x * @as(f64, @floatFromInt(count));
}

test "doubles: arithmetic, comparison, conversion and calls" {
    // f(callee, x, y, n) = callee(x / y, n) - x, or y as it is when x is not less than y.
    var b: Build = try .init(&.{ .i64, .f64, .f64, .i64 }, .f64);
    defer b.deinit();
    const less = try b.f.addBlock("less");
    const other = try b.f.addBlock("other");
    const cond = b.f.newVReg();
    try b.emit(.{ .fcmp = .{ .cond = .lt, .ty = .f64, .dst = cond, .a = 1, .b = 2 } });
    try b.branch(.ne, cond, try b.constant(0), less, other);
    b.block = less;
    // x lives across the call in a floating-point register or its spill slot.
    const scaled = try b.call(.f64, 0, &.{ try b.float(.div, 1, 2), 3 });
    try b.ret(try b.float(.sub, scaled, 1));
    b.block = other;
    try b.ret(2);
    const code = try b.install();
    defer code.release();
    const f = code.ptr(*const fn (i64, f64, f64, i64) callconv(.c) f64);
    try testing.expectEqual(0.25 * 10 - 1.5, f(address(&scale), 1.5, 6, 10));
    try testing.expectEqual(1.0, f(address(&scale), 1.5, 1, 10));
    // A comparison with NaN is false.
    try testing.expectEqual(6.0, f(address(&scale), std.math.nan(f64), 6, 10));

    // f(x) = float(int(x)) + 0.5
    var c: Build = try .init(&.{.f64}, .f64);
    defer c.deinit();
    const integer = c.f.newVReg();
    try c.emit(.{ .cvt = .{ .to = .i64, .from = .f64, .dst = integer, .src = 0 } });
    const back = c.f.newVReg();
    try c.emit(.{ .cvt = .{ .to = .f64, .from = .i64, .dst = back, .src = integer } });
    const fraction = c.f.newVReg();
    try c.emit(.{ .fconst = .{ .dst = fraction, .ty = .f64, .bits = @bitCast(@as(f64, 0.5)) } });
    try c.ret(try c.float(.add, back, fraction));
    const truncate = try c.install();
    defer truncate.release();
    try testing.expectEqual(-2.5, truncate.ptr(*const fn (f64) callconv(.c) f64)(-3.75));
}

test "a double and an error flag" {
    // The flag is the first integer result and the double the first floating-point one, which is a
    // C structure on x86-64 but not on AArch64, so both sides are generated code.
    var inner: Build = try .init(&.{ .f64, .f64 }, .f64);
    defer inner.deinit();
    inner.f.ret2_ty = .i64;
    const zero = inner.f.newVReg();
    try inner.emit(.{ .fconst = .{ .dst = zero, .ty = .f64, .bits = 0 } });
    const failed = inner.f.newVReg();
    try inner.emit(.{ .fcmp = .{ .cond = .eq, .ty = .f64, .dst = failed, .a = 1, .b = zero } });
    try inner.emit(.{ .ret2 = .{ .a = try inner.float(.div, 0, 1), .b = failed } });
    const divide = try inner.install();
    defer divide.release();

    // f(callee, x, y): the quotient, or -1 when the callee reports a failure.
    var b: Build = try .init(&.{ .i64, .f64, .f64 }, .f64);
    defer b.deinit();
    const good = try b.f.addBlock("good");
    const bad = try b.f.addBlock("bad");
    const value = b.f.newVReg();
    const flag = b.f.newVReg();
    try b.emit(.{ .call = .{ .dst = value, .ret_ty = .f64, .dst2 = flag, .addr = 0, .indirect = true, .args = &.{ 0, 1, 2 } } });
    try b.branch(.eq, flag, try b.constant(0), good, bad);
    b.block = good;
    try b.ret(value);
    b.block = bad;
    const minus_one = b.f.newVReg();
    try b.emit(.{ .fconst = .{ .dst = minus_one, .ty = .f64, .bits = @bitCast(@as(f64, -1)) } });
    try b.ret(minus_one);
    const code = try b.install();
    defer code.release();
    const f = code.ptr(*const fn (i64, f64, f64) callconv(.c) f64);
    try testing.expectEqual(2.5, f(@bitCast(@as(u64, divide.entry())), 5, 2));
    try testing.expectEqual(-1.0, f(@bitCast(@as(u64, divide.entry())), 5, 0));
}

const Many = fn (i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, f64, f64, f64, f64, f64, f64, f64, f64, f64, f64) callconv(.c) i64;

fn digest(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, i: i64, j: i64, k: i64, l: i64, m: f64, n: f64, o: f64, p: f64, q: f64, r: f64, s: f64, t: f64, u: f64, v: f64) callconv(.c) i64 {
    var hash: i64 = 0;
    for ([_]i64{ a, b, c, d, e, f, g, h, i, j, k, l }) |x| hash = hash *% 31 +% x;
    for ([_]f64{ m, n, o, p, q, r, s, t, u, v }) |x| hash = hash *% 31 +% @as(i64, @trunc(x));
    return hash;
}

test "more arguments than registers, passed and received" {
    // f gets 12 integers and 10 doubles and passes them on in the opposite order.
    var b: Build = try .init(&(@as([12]ir.Type, @splat(.i64)) ++ @as([10]ir.Type, @splat(.f64))), .i64);
    defer b.deinit();
    var args: [22]ir.VReg = undefined;
    for (args[0..12], 0..) |*arg, i| arg.* = @intCast(11 - i);
    for (args[12..], 0..) |*arg, i| arg.* = @intCast(21 - i);
    try b.ret(try b.call(.i64, try b.constant(address(&digest)), &args));
    const code = try b.install();
    defer code.release();
    const f = code.ptr(*const Many);
    try testing.expectEqual(
        digest(12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1),
        f(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10),
    );
}

const int_edges = [_]i64{
    std.math.minInt(i64), std.math.minInt(i64) + 1, -(1 << 32),           std.math.minInt(i32) - 1, std.math.minInt(i32),
    -3037000500,          -2,                       -1,                   0,                        1,
    2,                    std.math.maxInt(i32),     1 << 31,              3037000499,               3037000500,
    1 << 32,              std.math.maxInt(i64) - 1, std.math.maxInt(i64),
};

test "overflow of add and subtract, found from the signs" {
    inline for (.{ ir.Arith.add, ir.Arith.sub }) |op| {
        // f(x, y) = (x op y, a negative number on overflow)
        var b: Build = try .init(&.{ .i64, .i64 }, .i64);
        defer b.deinit();
        b.f.ret2_ty = .i64;
        const result = try b.arith(op, 0, 1);
        const x_changed = try b.arith(.xor, 0, result);
        const other = if (op == .add) try b.arith(.xor, 1, result) else try b.arith(.xor, 0, 1);
        try b.emit(.{ .ret2 = .{ .a = result, .b = try b.arith(.@"and", x_changed, other) } });
        const code = try b.install();
        defer code.release();
        const f = code.ptr(*const fn (i64, i64) callconv(.c) Result);
        for (int_edges) |x| for (int_edges) |y| {
            const exact = if (op == .add) @addWithOverflow(x, y) else @subWithOverflow(x, y);
            const got = f(x, y);
            try testing.expectEqual(exact[0], got.value);
            try testing.expectEqual(exact[1] == 1, got.failed < 0);
        };
    }
}

fn multiply(x: i64, y: i64) callconv(.c) Result {
    const product, const overflow = @mulWithOverflow(x, y);
    return .{ .value = product, .failed = overflow };
}

test "overflow of multiply, through the runtime for operands over 32 bits" {
    var b: Build = try .init(&.{ .i64, .i64 }, .i64);
    defer b.deinit();
    b.f.ret2_ty = .i64;
    const small_x = try b.f.addBlock("small_x");
    const small = try b.f.addBlock("small");
    const large = try b.f.addBlock("large");
    const shift = try b.constant(32);
    try b.branch(.eq, 0, try b.arith(.sar, try b.arith(.shl, 0, shift), shift), small_x, large);
    b.block = small_x;
    try b.branch(.eq, 1, try b.arith(.sar, try b.arith(.shl, 1, shift), shift), small, large);
    b.block = small;
    const product = try b.arith(.mul, 0, 1);
    try b.emit(.{ .ret2 = .{ .a = product, .b = try b.constant(0) } });
    b.block = large;
    const value, const failed = try b.callResult(try b.constant(address(&multiply)), &.{ 0, 1 });
    try b.emit(.{ .ret2 = .{ .a = value, .b = failed } });
    const code = try b.install();
    defer code.release();
    const f = code.ptr(*const fn (i64, i64) callconv(.c) Result);
    for (int_edges) |x| for (int_edges) |y| try testing.expectEqual(multiply(x, y), f(x, y));
}

test "operations that zjit does not have" {
    inline for (.{
        "v2 = addo v0 v1",
        "v2 = mulh v0 v1",
        "v2 = select v0 v0 v1",
        "v2 = atomic_add v0 0 v1",
        "v2 = load v0 0 acquire",
        "v2 = sqrt.f64 v0",
        "v2 = clz v0",
    }) |line| {
        errdefer std.debug.print("{s}\n", .{line});
        const text = "func f 2\nentry:\n  " ++ line ++ "\n  ret v2\n";
        try testing.expectError(error.Syntax, ir.parse(testing.allocator, text));
    }
}

test "a call of a symbol needs a linker" {
    var b: Build = try .init(&.{}, .i64);
    defer b.deinit();
    const dst = b.f.newVReg();
    try b.emit(.{ .call = .{ .dst = dst, .addr = 0, .sym = try b.f.symbol("zpy_helper", false), .args = &.{} } });
    try b.ret(dst);
    try testing.expectError(error.UnresolvedRelocations, b.install());
}

test "a call with more than 64 arguments" {
    var b: Build = try .init(&.{.i64}, .i64);
    defer b.deinit();
    const args: [65]ir.VReg = @splat(0);
    try testing.expectError(error.TooManyArgs, b.emit(.{ .call = .{ .dst = 1, .addr = 0, .args = &args } }));
}

test "the optimizer skips a function that returns an error flag" {
    inline for (.{ false, true }) |with_flag| {
        var b: Build = try .init(&.{.i64}, .i64);
        defer b.deinit();
        if (with_flag) b.f.ret2_ty = .i64;
        // Dead code that every optimizer removes.
        _ = try b.arith(.mul, 0, 0);
        if (with_flag) try b.emit(.{ .ret2 = .{ .a = 0, .b = 0 } }) else try b.ret(0);
        const stats = try jit.opt.optimize(testing.allocator, &b.f, .{ .level = .o2 });
        try testing.expectEqual(if (with_flag) 2 else 1, stats.ops_after);
    }
}

test "the tiered engine takes integer functions only" {
    const engine = try jit.engine.Engine.create(testing.allocator, .{});
    defer engine.destroy();
    var b: Build = try .init(&.{.i64}, .i64);
    defer b.deinit();
    b.f.ret2_ty = .i64;
    try b.emit(.{ .ret2 = .{ .a = 0, .b = 0 } });
    try testing.expectError(error.ArgCountMismatch, engine.add(&b.f));
}

fn wrongCallee(_: i64, _: i64) callconv(.c) i64 {
    return -1;
}

test "the tiered engine calls the wrong function for an indirect call" {
    // zjit ignores `addr` in an indirect call. The engine's copy of the function forgets that the
    // call is indirect, so it calls `addr`; with the usual 0 there the program would crash.
    const engine = try jit.engine.Engine.create(testing.allocator, .{});
    defer engine.destroy();
    var b: Build = try .init(&.{ .i64, .i64 }, .i64);
    defer b.deinit();
    const dst = b.f.newVReg();
    try b.emit(.{ .call = .{ .dst = dst, .addr = @intFromPtr(&wrongCallee), .indirect = true, .args = &.{ 0, 1, 1 } } });
    try b.ret(dst);
    const Function = *const fn (i64, i64) callconv(.c) i64;
    const code = try b.install();
    defer code.release();
    try testing.expectEqual(0, code.ptr(Function)(address(&minus), 7));
    try testing.expectEqual(-1, engine.ptr(try engine.add(&b.f), Function)(address(&minus), 7));
}

/// `f(x) = x + number`, installed in a pool.
fn addTo(pool: *jit.JitPool.Pool, number: i64) !jit.JitPool.Function {
    var b: Build = try .init(&.{.i64}, .i64);
    defer b.deinit();
    try b.ret(try b.arith(.add, 0, try b.constant(number)));
    var code: jit.CodeBuffer = .init(testing.allocator);
    defer code.deinit();
    try b.compile(&code);
    return pool.add(&code);
}

test "one function keeps the whole chunk of a pool" {
    const chunk = 16 * 1024;
    var pool: jit.JitPool.Pool = .init(testing.allocator, .{ .chunk_size = chunk });
    defer pool.deinit();
    var functions: std.ArrayList(jit.JitPool.Function) = .empty;
    defer functions.deinit(testing.allocator);
    while (pool.mapped <= 2 * chunk) try functions.append(testing.allocator, try addTo(&pool, @intCast(functions.items.len)));
    try testing.expectEqual(3 * chunk, pool.mapped);

    // The first chunk keeps one function, the second none.
    for (functions.items[1..]) |f| pool.release(f);
    try testing.expectEqual(2 * chunk, pool.mapped);
    // The room in the first chunk is not used again.
    const next = try addTo(&pool, 0);
    try testing.expect(next.chunk != functions.items[0].chunk);
    try testing.expectEqual(5, functions.items[0].ptr(*const fn (i64) callconv(.c) i64)(5));
}

/// Calls `f` until `stop`, and reports the first wrong result.
const Runner = struct {
    f: *const fn (*const std.atomic.Value(usize), i64) callconv(.c) i64,
    cell: *const std.atomic.Value(usize),
    stop: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(u64) = .init(0),
    wrong: std.atomic.Value(i64) = .init(0),

    fn run(r: *Runner) void {
        while (!r.stop.load(.acquire)) {
            const got = r.f(r.cell, 1000);
            // Every version of the function returns 1000 plus its number, 1 to 2000.
            if (got <= 1000 or got > 3000) r.wrong.store(got, .monotonic);
            _ = r.calls.fetchAdd(1, .release);
        }
    }
};

test "code is added and replaced while another thread runs code of the same pool" {
    var pool: jit.JitPool.Pool = .init(testing.allocator, .{});
    defer pool.deinit();

    // f(cell, x) = cell.*(x), the stub that stands in front of a function.
    var b: Build = try .init(&.{ .i64, .i64 }, .i64);
    defer b.deinit();
    const target = b.f.newVReg();
    try b.emit(.{ .load = .{ .dst = target, .base = 0, .disp = 0, .@"volatile" = true } });
    try b.ret(try b.call(.i64, target, &.{1}));
    var code: jit.CodeBuffer = .init(testing.allocator);
    defer code.deinit();
    try b.compile(&code);
    const stub = try pool.add(&code);

    var cell: std.atomic.Value(usize) = .init(@intFromPtr((try addTo(&pool, 1)).addr));
    var runner: Runner = .{ .f = stub.ptr(@FieldType(Runner, "f")), .cell = &cell };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    {
        defer {
            runner.stop.store(true, .release);
            thread.join();
        }
        while (runner.calls.load(.acquire) == 0) std.atomic.spinLoopHint();
        for (2..2001) |number| cell.store(@intFromPtr((try addTo(&pool, @intCast(number))).addr), .release);
        const seen = runner.calls.load(.acquire);
        while (runner.calls.load(.acquire) < seen + 2) std.atomic.spinLoopHint();
    }
    try testing.expectEqual(0, runner.wrong.load(.monotonic));
    try testing.expectEqual(3000, runner.f(&cell, 1000));
}

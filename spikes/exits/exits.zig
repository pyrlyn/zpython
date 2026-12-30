//! Spike of T7: one loop as baseline code through zjit, with its locals in a frame in memory, and as optimised code
//! through LLVM, with its locals in registers and guards that leave to the baseline code.
//! Not product code. `zig build test-spike-exits` checks the results and `zig build bench-exits` measures; the design
//! and the numbers are in docs/spikes/exits.md.
//!
//!     while i < n:
//!         a = (a ^ items[0][i]) + items[0][i]      # step 0
//!         b = (b ^ items[1][i]) + items[1][i]      # step 1; ten locals in turn, up to step 19
//!         ...
//!         total += 0.5
//!         i += 1
const std = @import("std");
const builtin = @import("builtin");
const jit = @import("pyrlyn_jit");
const llvm = @import("llvm");
const ir = jit.ir;
const Allocator = std.mem.Allocator;

const compiler = switch (builtin.cpu.arch) {
    .aarch64 => jit.aarch64_compiler,
    .x86_64 => jit.x86_64_compiler,
    else => @compileError("zjit has no compiler for this processor"),
};

const steps = 20;
const capacity = 128;
/// Enough that the steps of an iteration do not wait for each other, which would hide the guards.
const local_count = 10;

/// A float on the heap.
const Box = struct { number: f64 };

/// The canonical frame. Locals are generic values: an integer of 63 bits with bit 0 set, or something else.
const Frame = extern struct {
    i: i64 = 0,
    n: i64 = capacity,
    items: *const Items,
    locals: [local_count]i64 = @splat(tag(1)),
    total: *Box,
    /// Loop heads until the baseline code tries `optimized`; 0 never does.
    countdown: i64 = 0,
    optimized: ?Optimized = null,

    fn init(items: *const Items) Frame {
        const total = std.heap.c_allocator.create(Box) catch unreachable;
        total.number = 0;
        return .{ .items = items, .total = total };
    }
    fn deinit(frame: *Frame) void {
        std.heap.c_allocator.destroy(frame.total);
    }
};
const Items = [steps][capacity]i64;

/// Runs the loop from the frame to its end, or to a guard that fails. Returns the place where the baseline code goes
/// on: 0 for nowhere, or 1 plus the number of the step that has not happened yet.
const Optimized = *const fn (*Frame) callconv(.c) i64;
/// Goes on at a place; 0 is the head of the loop.
const Baseline = *const fn (*Frame, place: i64) callconv(.c) i64;

fn tag(number: i64) i64 {
    return number << 1 | 1;
}

// ---- the runtime

/// The step for an item that is not an integer.
fn genericStep(local: i64, item: i64) callconv(.c) i64 {
    return tag((local >> 1) *% 31 +% item);
}
fn setTotal(frame: *Frame, number: f64) callconv(.c) void {
    const box = std.heap.c_allocator.create(Box) catch unreachable;
    box.number = number;
    std.heap.c_allocator.destroy(frame.total);
    frame.total = box;
}
fn addTotal(frame: *Frame) callconv(.c) void {
    setTotal(frame, frame.total.number + 0.5);
}

/// What a call of the function does once optimised code exists.
fn call(optimized: Optimized, baseline: Baseline, frame: *Frame) void {
    const place = optimized(frame);
    if (place != 0) _ = baseline(frame, place);
}

// ---- the baseline code

const Lowering = struct {
    f: ir.Func,
    block: u32 = 0,

    const frame = 0;

    fn emit(l: *Lowering, op: ir.Op) !void {
        try l.f.emit(l.block, op);
    }
    fn constant(l: *Lowering, value: i64) !ir.VReg {
        const dst = l.f.newVReg();
        try l.emit(.{ .@"const" = .{ .dst = dst, .imm = value } });
        return dst;
    }
    fn arith(l: *Lowering, op: ir.Arith, a: ir.VReg, b: ir.VReg) !ir.VReg {
        const dst = l.f.newVReg();
        try l.emit(.{ .arith = .{ .op = op, .dst = dst, .a = a, .b = b } });
        return dst;
    }
    fn load(l: *Lowering, base: ir.VReg, offset: usize) !ir.VReg {
        const dst = l.f.newVReg();
        try l.emit(.{ .load = .{ .dst = dst, .base = base, .disp = @intCast(offset) } });
        return dst;
    }
    fn store(l: *Lowering, offset: usize, value: ir.VReg) !void {
        try l.emit(.{ .store = .{ .base = frame, .disp = @intCast(offset), .src = value } });
    }
    fn branch(l: *Lowering, cond: ir.CondCode, a: ir.VReg, b: ir.VReg, then: u32, otherwise: u32) !void {
        try l.emit(.{ .cbr = .{ .cond = cond, .a = a, .b = b, .then = then, .@"else" = otherwise } });
    }
    fn callRuntime(l: *Lowering, function: usize, args: []const ir.VReg) !ir.VReg {
        const dst = l.f.newVReg();
        try l.emit(.{ .call = .{ .dst = dst, .addr = function, .args = try l.f.alloc().dupe(ir.VReg, args) } });
        return dst;
    }

    fn step(l: *Lowering, number: usize, next: u32) !void {
        const offset = @offsetOf(Frame, "locals") + number % local_count * 8;
        const fast = try l.f.addBlock("fast");
        const slow = try l.f.addBlock("slow");
        const one = try l.constant(1);
        const bytes = try l.arith(.shl, try l.load(frame, @offsetOf(Frame, "i")), try l.constant(3));
        const address = try l.arith(.add, try l.load(frame, @offsetOf(Frame, "items")), bytes);
        const item = try l.load(address, number * @sizeOf([capacity]i64));
        const local = try l.load(frame, offset);
        try l.branch(.ne, try l.arith(.@"and", item, one), try l.constant(0), fast, slow);

        l.block = fast;
        const x = try l.arith(.sar, item, one);
        const sum = try l.arith(.add, try l.arith(.xor, try l.arith(.sar, local, one), x), x);
        try l.store(offset, try l.arith(.@"or", try l.arith(.shl, sum, one), one));
        try l.emit(.{ .br = next });

        l.block = slow;
        try l.store(offset, try l.callRuntime(@intFromPtr(&genericStep), &.{ local, item }));
        try l.emit(.{ .br = next });
    }
};

fn compileBaseline(gpa: Allocator, size: *usize) !jit.JitRuntime.Function {
    var l: Lowering = .{ .f = .init(gpa) };
    defer l.f.deinit();
    l.f.params = 2;
    l.f.num_vregs = 2;
    const place = l.f.newVReg();
    _ = try l.f.addBlock("entry");
    const dispatch = try l.f.addBlock("dispatch");
    const head = try l.f.addBlock("head");
    const count = try l.f.addBlock("count");
    const enter = try l.f.addBlock("enter");
    const tail = try l.f.addBlock("tail");
    const done = try l.f.addBlock("done");
    var body: [steps + 1]u32 = undefined;
    for (body[0..steps]) |*block| block.* = try l.f.addBlock("step");
    body[steps] = tail;

    try l.emit(.{ .copy = .{ .dst = place, .src = 1 } });
    try l.emit(.{ .br = dispatch });

    l.block = dispatch;
    for (0..steps) |number| {
        const next = try l.f.addBlock("dispatch");
        try l.branch(.eq, place, try l.constant(@intCast(number + 1)), body[number], next);
        l.block = next;
    }
    try l.emit(.{ .br = head });

    l.block = head;
    try l.branch(.lt, try l.load(0, @offsetOf(Frame, "i")), try l.load(0, @offsetOf(Frame, "n")), count, done);

    l.block = count;
    const left = try l.arith(.sub, try l.load(0, @offsetOf(Frame, "countdown")), try l.constant(1));
    try l.store(@offsetOf(Frame, "countdown"), left);
    try l.branch(.eq, left, try l.constant(0), enter, body[0]);

    // The optimised loop is a call that returns the place where it left, so this frame of the stack stays the only one.
    l.block = enter;
    const optimized = try l.load(0, @offsetOf(Frame, "optimized"));
    try l.emit(.{ .call = .{ .dst = place, .addr = 0, .indirect = true, .args = try l.f.alloc().dupe(ir.VReg, &.{ optimized, 0 }) } });
    try l.branch(.eq, place, try l.constant(0), done, dispatch);

    for (0..steps) |number| {
        l.block = body[number];
        try l.step(number, body[number + 1]);
    }

    l.block = tail;
    _ = try l.callRuntime(@intFromPtr(&addTotal), &.{0});
    try l.store(@offsetOf(Frame, "i"), try l.arith(.add, try l.load(0, @offsetOf(Frame, "i")), try l.constant(1)));
    try l.emit(.{ .br = head });

    l.block = done;
    try l.emit(.{ .ret = try l.constant(0) });

    try l.f.verify();
    gpa.free(try l.f.typeCheck(gpa));
    var code: jit.CodeBuffer = .init(gpa);
    defer code.deinit();
    _ = try compiler.compile(gpa, &l.f, &code, .{});
    try code.finalize();
    size.* = code.code().len;
    return jit.JitRuntime.add(&code);
}

// ---- the optimised code

/// Whether step `number` has a guard when each iteration has `guards` of them.
fn hasGuard(guards: usize, number: usize) bool {
    return guards != 0 and number % (steps / guards) == 0;
}

/// The loop with its locals untagged in registers. `loop0` has no guard, as if the types were proved.
fn writeOptimized(w: *std.Io.Writer, guards: usize) !void {
    try w.print("define i64 @loop{d}(ptr %frame) {{\nentry:\n", .{guards});
    inline for (.{ "i", "n", "items", "total" }) |field| {
        try w.print("  %{s}.at = getelementptr i8, ptr %frame, i64 {d}\n", .{ field, @offsetOf(Frame, field) });
    }
    try w.writeAll(
        \\  %i.in = load i64, ptr %i.at
        \\  %n = load i64, ptr %n.at
        \\  %items = load ptr, ptr %items.at
        \\  %box = load ptr, ptr %total.at
        \\  %total.in = load double, ptr %box
        \\
    );
    for (0..local_count) |local| try w.print(
        \\  %l{0d}.at = getelementptr i8, ptr %frame, i64 {1d}
        \\  %l{0d}.tagged = load i64, ptr %l{0d}.at
        \\  %l{0d}.in = ashr i64 %l{0d}.tagged, 1
        \\
    , .{ local, @offsetOf(Frame, "locals") + 8 * local });

    try w.print("  br label %head\nhead:\n  %i = phi i64 [ %i.in, %entry ], [ %i.next, %ok{d} ]\n", .{steps - 1});
    try w.print("  %total = phi double [ %total.in, %entry ], [ %total.next, %ok{d} ]\n", .{steps - 1});
    for (0..local_count) |local| {
        try w.print("  %l{0d} = phi i64 [ %l{0d}.in, %entry ], [ %v{1d}, %ok{2d} ]\n", .{ local, steps - local_count + local, steps - 1 });
    }
    try w.writeAll("  %more = icmp slt i64 %i, %n\n  br i1 %more, label %step0, label %done\n");

    for (0..steps) |number| {
        try w.print(
            \\step{0d}:
            \\  %p{0d} = getelementptr [{1d} x i64], ptr %items, i64 {0d}, i64 %i
            \\  %t{0d} = load i64, ptr %p{0d}
            \\
        , .{ number, capacity });
        if (hasGuard(guards, number)) try w.print(
            \\  %int{0d} = trunc i64 %t{0d} to i1
            \\  br i1 %int{0d}, label %ok{0d}, label %exit{0d}, !prof !0
            \\
        , .{number}) else try w.print("  br label %ok{d}\n", .{number});
        try w.print("ok{0d}:\n  %x{0d} = ashr i64 %t{0d}, 1\n  %y{0d} = xor i64 ", .{number});
        try writeLocal(w, number, number % local_count);
        try w.print(", %x{0d}\n  %v{0d} = add i64 %y{0d}, %x{0d}\n", .{number});
        if (number + 1 < steps) try w.print("  br label %step{d}\n", .{number + 1});
    }
    try w.writeAll(
        \\  %total.next = fadd double %total, 5.0e-1
        \\  %i.next = add i64 %i, 1
        \\  br label %head
        \\
    );

    try writeExit(w, "done", 0, 0);
    for (0..steps) |number| if (hasGuard(guards, number)) {
        var name: [16]u8 = undefined;
        try writeExit(w, try std.fmt.bufPrint(&name, "exit{d}", .{number}), number, number + 1);
    };
    // The end of the machine code before it: LLVM keeps the order of functions.
    try w.print("}}\ndefine void @end{d}() {{ ret void }}\n", .{guards});
}

/// The value of a local before step `number`.
fn writeLocal(w: *std.Io.Writer, number: usize, local: usize) !void {
    var last = number;
    while (last > 0) {
        last -= 1;
        if (last % local_count == local) return w.print("%v{d}", .{last});
    }
    try w.print("%l{d}", .{local});
}

/// Puts the locals back into the frame, as they are before step `number`.
fn writeExit(w: *std.Io.Writer, name: []const u8, number: usize, place: usize) !void {
    try w.print("{s}:\n  store i64 %i, ptr %i.at\n", .{name});
    for (0..local_count) |local| {
        try w.print("  %{s}.s{d} = shl i64 ", .{ name, local });
        try writeLocal(w, number, local);
        try w.print(", 1\n  %{0s}.t{1d} = or i64 %{0s}.s{1d}, 1\n  store i64 %{0s}.t{1d}, ptr %l{1d}.at\n", .{ name, local });
    }
    try w.print("  call void inttoptr (i64 {d} to ptr)(ptr %frame, double %total)\n  ret i64 {d}\n", .{ @intFromPtr(&setTotal), place });
}

// ---- both together

const guard_counts = [_]usize{ 0, 5, 20 };

const Compiled = struct {
    baseline_code: jit.JitRuntime.Function,
    baseline: Baseline,
    baseline_size: usize,
    library: *llvm.Library,
    code: *llvm.Jit,
    optimized: [guard_counts.len]Optimized,
    optimized_size: [guard_counts.len]usize,

    fn init(gpa: Allocator) !Compiled {
        var self: Compiled = undefined;
        self.baseline_code = try compileBaseline(gpa, &self.baseline_size);
        errdefer self.baseline_code.release();
        self.baseline = self.baseline_code.ptr(Baseline);

        self.library = try gpa.create(llvm.Library);
        errdefer gpa.destroy(self.library);
        var reason: []u8 = &.{};
        self.library.* = llvm.Library.open(gpa, &reason) catch |err| {
            if (err == error.LlvmUnavailable) {
                defer gpa.free(reason);
                std.debug.print("{s}\n", .{reason});
            }
            return err;
        };
        const context: *llvm.Context = try .create(gpa, self.library);
        defer context.destroy();
        var machine: llvm.TargetMachine = try .init(context, .default);
        defer machine.deinit();

        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        for (guard_counts) |guards| try writeOptimized(&text.writer, guards);
        try text.writer.writeAll("!0 = !{!\"branch_weights\", i32 2000, i32 1}\n");
        errdefer std.debug.print("{s}\n", .{context.message.text});
        var module: llvm.Module = try .parse(&machine, text.written());
        defer module.deinit();
        try module.runPasses("default<O2>");
        var object = try module.emitObject();
        defer object.deinit();

        var jit_reason: []const u8 = &.{};
        self.code = try .create(gpa, self.library, &jit_reason);
        errdefer self.code.destroy();
        var code = try self.code.add(object.bytes());
        code.keep();
        inline for (guard_counts, 0..) |guards, index| {
            self.optimized[index] = try self.code.lookup(Optimized, std.fmt.comptimePrint("loop{d}", .{guards}));
            const end = try self.code.lookup(*const fn () callconv(.c) void, std.fmt.comptimePrint("end{d}", .{guards}));
            self.optimized_size[index] = @intFromPtr(end) - @intFromPtr(self.optimized[index]);
        }
        return self;
    }

    fn deinit(self: *Compiled, gpa: Allocator) void {
        self.code.destroy();
        gpa.destroy(self.library);
        self.baseline_code.release();
    }
};

fn integerItems(items: *Items) void {
    for (items, 0..) |*column, number| for (column, 0..) |*item, i| {
        item.* = tag(@intCast((number * 977 + i * 7919) % 1009));
    };
}

fn expectSame(expected: *const Frame, actual: *const Frame) !void {
    try std.testing.expectEqual(expected.i, actual.i);
    try std.testing.expectEqualSlices(i64, &expected.locals, &actual.locals);
    try std.testing.expectEqual(expected.total.number, actual.total.number);
}

/// The loop in Zig, against which the baseline code is checked.
fn reference(frame: *Frame) void {
    while (frame.i < frame.n) : (frame.i += 1) {
        for (frame.items, 0..) |*column, number| {
            const item = column[@intCast(frame.i)];
            const local = &frame.locals[number % local_count];
            const x = item >> 1;
            local.* = if (item & 1 != 0) tag(((local.* >> 1) ^ x) +% x) else genericStep(local.*, item);
        }
        addTotal(frame);
    }
}

test "each guard at each iteration ends like the baseline code alone" {
    var compiled: Compiled = try .init(std.testing.allocator);
    defer compiled.deinit(std.testing.allocator);
    var items: Items = undefined;
    integerItems(&items);
    for (guard_counts, compiled.optimized) |guards, optimized| {
        for (0..steps) |number| for (0..capacity) |i| {
            const fails = hasGuard(guards, number);
            const integer = items[number][i];
            if (fails) items[number][i] = 1000;
            defer items[number][i] = integer;

            var expected: Frame = .init(&items);
            defer expected.deinit();
            reference(&expected);
            var baseline: Frame = .init(&items);
            defer baseline.deinit();
            _ = compiled.baseline(&baseline, 0);
            try expectSame(&expected, &baseline);

            // The place says which guard failed, and the frame when.
            var frame: Frame = .init(&items);
            defer frame.deinit();
            const place = optimized(&frame);
            try std.testing.expectEqual(if (fails) @as(i64, @intCast(number + 1)) else 0, place);
            try std.testing.expectEqual(if (fails) i else capacity, @as(usize, @intCast(frame.i)));
            if (place != 0) _ = compiled.baseline(&frame, place);
            try expectSame(&expected, &frame);
        };
    }
}

test "the baseline code enters the optimised loop at any iteration, and may come back" {
    var compiled: Compiled = try .init(std.testing.allocator);
    defer compiled.deinit(std.testing.allocator);
    var items: Items = undefined;
    integerItems(&items);
    items[7][100] = 1000;
    for (1..capacity + 1) |iteration| {
        var expected: Frame = .init(&items);
        defer expected.deinit();
        reference(&expected);
        var frame: Frame = .init(&items);
        defer frame.deinit();
        frame.countdown = @intCast(iteration);
        frame.optimized = compiled.optimized[2];
        _ = compiled.baseline(&frame, 0);
        try expectSame(&expected, &frame);
    }
}

// ---- measuring

fn now() u64 {
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &time) != 0) std.process.abort();
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

const runs = 9;

/// The median nanoseconds of one call of `function`.
fn measure(repeat: usize, frame: *Frame, function: anytype, arguments: anytype) f64 {
    var times: [runs]f64 = undefined;
    for (&times) |*time| {
        const start = now();
        for (0..repeat) |_| {
            frame.i = 0;
            _ = @call(.never_inline, function, .{frame} ++ arguments);
        }
        time.* = @as(f64, @floatFromInt(now() - start)) / @as(f64, @floatFromInt(repeat));
    }
    std.mem.sort(f64, &times, {}, std.sort.asc(f64));
    return times[runs / 2];
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    var compiled: Compiled = try .init(gpa);
    defer compiled.deinit(gpa);
    var items: Items = undefined;
    integerItems(&items);
    var frame: Frame = .init(&items);
    defer frame.deinit();

    _ = std.c.printf("| Code | ns per iteration | Machine code, bytes |\n|---|---:|---:|\n");
    const baseline = measure(10_000, &frame, compiled.baseline, .{0}) / capacity;
    _ = std.c.printf("| baseline | %.2f | %zu |\n", baseline, compiled.baseline_size);
    for (guard_counts, compiled.optimized, compiled.optimized_size) |guards, optimized, size| {
        const time = measure(100_000, &frame, optimized, .{}) / capacity;
        _ = std.c.printf("| optimised, %zu guards | %.2f | %zu |\n", guards, time, size);
    }

    frame.n = 0;
    const empty = measure(5_000_000, &frame, compiled.optimized[2], .{});
    frame.n = capacity;
    items[0][0] = 1000;
    const exit = measure(5_000_000, &frame, compiled.optimized[2], .{});
    _ = std.c.printf("\nenter and leave at the end of the loop: %.1f ns\nenter and leave through a guard: %.1f ns\n", empty, exit);
}

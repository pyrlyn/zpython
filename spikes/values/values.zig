//! Spike of T6: what a Python value costs in three layouts of one word, and what counting costs.
//! Each workload is what the compiler would emit for generic code, written once and compiled for each case.
//! Not product code. Run `zig build bench-values`; the method and the results are in docs/spikes/values.md.
const std = @import("std");
const memory = @import("memory");

const Object = memory.Object;

/// 0 is no value: an operation returns it when it raises (PLAN.md, section 5.3).
const Value = u64;

const Case = struct {
    values: enum {
        /// Bit 0 set: an integer of 63 bits. Otherwise a pointer; floats are objects.
        tagged,
        /// The same, but the low bits 10 mark a double turned left by three bits, as in Ruby. That works for the
        /// doubles from 1.7e-77 to 1.2e77 and for 0.0; the others are objects.
        rotated,
        /// Top 15 bits set: an integer of 49 bits. Top 15 bits clear: a pointer. Otherwise a double plus 2^49.
        nan,
    },
    /// False leaves out each pair of counts that a perfect compiler would prove unnecessary, and frees a temporary
    /// without looking at its count.
    counts: bool = true,
    /// Whether float arithmetic is inline as integer arithmetic is, or a call.
    inline_floats: bool = false,

    fn name(comptime case: Case) [:0]const u8 {
        return @tagName(case.values) ++ (if (case.inline_floats) "+inline" else "") ++ (if (case.counts) "" else "-counts");
    }
};

const cases = [_]Case{
    .{ .values = .tagged },
    .{ .values = .rotated },
    .{ .values = .nan },
    .{ .values = .tagged, .counts = false },
    .{ .values = .rotated, .counts = false },
    .{ .values = .nan, .counts = false },
    .{ .values = .tagged, .inline_floats = true },
    .{ .values = .rotated, .inline_floats = true },
    .{ .values = .nan, .inline_floats = true },
};

const Float = extern struct {
    object: Object,
    number: f64,

    pub const cyclic = false;
    pub fn visitChildren(_: *Float, _: memory.Visitor) void {}
    pub fn deinit(_: *Float) void {}
};

/// An integer that does not fit into a value. The spike's fit into 64 bits; Python's have no limit.
const Integer = extern struct {
    object: Object,
    number: i64,

    pub const cyclic = false;
    pub fn visitChildren(_: *Integer, _: memory.Visitor) void {}
    pub fn deinit(_: *Integer) void {}
};

const Operation = enum { add, sub, mul, mod };

fn Runtime(comptime case: Case) type {
    return struct {
        /// Whether an integer has 63 bits and a mark in bit 0.
        const tagged = case.values != .nan;
        const nan_integer: u64 = 0xfffe << 48;
        const nan_offset: u64 = 1 << 49;
        /// Stands for 0.0. The double that would have this word, 1.7e-77, is an object.
        const rotated_zero: u64 = 1 << 63 | 2;

        const Point = extern struct {
            object: Object,
            x: Value,
            y: Value,

            pub const cyclic = true;
            pub fn visitChildren(self: *Point, visitor: memory.Visitor) void {
                visitor.visit(pointer(self.x));
                visitor.visit(pointer(self.y));
            }
            pub fn deinit(_: *Point) void {}
        };

        const List = extern struct {
            object: Object,
            items: [*]Value,
            len: usize,
            capacity: usize,

            pub const cyclic = true;
            pub fn visitChildren(self: *List, visitor: memory.Visitor) void {
                for (self.items[0..self.len]) |item| visitor.visit(pointer(item));
            }
            pub fn deinit(self: *List) void {
                std.c.free(@ptrCast(self.items));
            }
        };

        // ---- values

        fn isPointer(value: Value) bool {
            return switch (case.values) {
                .tagged => value & 1 == 0,
                .rotated => value & 3 == 0,
                .nan => value < nan_offset,
            };
        }
        fn pointer(value: Value) ?*Object {
            return if (isPointer(value)) @ptrFromInt(value) else null;
        }
        fn areIntegers(a: Value, b: Value) bool {
            return if (tagged) a & b & 1 != 0 else a & b >= nan_integer;
        }
        fn instance(comptime T: type, value: Value) ?*T {
            const object = pointer(value) orelse return null;
            return if (object.vtable == memory.vtable(T)) @ptrCast(@alignCast(object)) else null;
        }

        fn integer(number: i64) Value {
            const bits: u64 = @bitCast(number);
            if (tagged) {
                const shifted = @shlWithOverflow(number, 1);
                if (shifted[1] == 0) return @as(u64, @bitCast(shifted[0])) | 1;
            } else if ((number << 15) >> 15 == number) return bits | nan_integer;
            return boxed(Integer, number);
        }
        fn float(number: f64) Value {
            const bits: u64 = @bitCast(number);
            switch (case.values) {
                .tagged => {},
                .rotated => {
                    // The two bits that are lost follow from the third, the top bit of the result.
                    const exponent = bits >> 60 & 7;
                    if ((exponent == 3 or exponent == 4) and bits != 3 << 60) return std.math.rotl(u64, bits, 3) & ~@as(u64, 3) | 2;
                    if (bits == 0) return rotated_zero;
                },
                .nan => return bits + nan_offset,
            }
            return boxed(Float, number);
        }
        fn boxed(comptime T: type, number: anytype) Value {
            const box = memory.create(T);
            box.number = number;
            return @intFromPtr(box);
        }

        fn asInteger(value: Value) ?i64 {
            if (areIntegers(value, value)) {
                const bits: i64 = @bitCast(value);
                return if (tagged) bits >> 1 else (bits << 15) >> 15;
            }
            return if (instance(Integer, value)) |box| box.number else null;
        }
        fn asFloat(value: Value) ?f64 {
            switch (case.values) {
                .tagged => {},
                .rotated => if (value & 3 == 2) {
                    if (value == rotated_zero) return 0;
                    return @bitCast(std.math.rotr(u64, value & ~@as(u64, 3) | (2 - (value >> 63)), 3));
                },
                .nan => return if (value >= nan_offset and value < nan_integer) @bitCast(value - nan_offset) else null,
            }
            return if (instance(Float, value)) |box| box.number else null;
        }

        // ---- counts

        /// Another reference to a value that something else keeps alive.
        fn retain(value: Value) void {
            if (case.counts) if (pointer(value)) |object| memory.retain(object);
        }
        /// The end of a reference that `retain` made.
        fn release(value: Value) void {
            if (case.counts) if (pointer(value)) |object| memory.release(object);
        }
        /// The end of the only reference to a number.
        fn drop(value: Value) void {
            const object = pointer(value) orelse return;
            if (case.counts) memory.release(object) else object.vtable.freemem.?(object);
        }

        // ---- operations: integers inline, the rest in a call

        fn arithmetic(comptime operation: Operation, a: Value, b: Value) Value {
            if (areIntegers(a, b)) {
                const x: i64 = @bitCast(a);
                const y: i64 = @bitCast(b);
                if (tagged) {
                    const result = switch (operation) {
                        .add => @addWithOverflow(x - 1, y),
                        .sub => @subWithOverflow(x, y - 1),
                        .mul => @mulWithOverflow(x - 1, y >> 1),
                        .mod => return if (y > 1) tag(@rem(x >> 1, y >> 1), y >> 1) else slow(operation, a, b),
                    };
                    if (result[1] == 0) return @as(u64, @bitCast(result[0])) | @intFromBool(operation == .mul);
                } else {
                    const left = x << 15;
                    const right = y << 15;
                    const result = switch (operation) {
                        .add => @addWithOverflow(left, right),
                        .sub => @subWithOverflow(left, right),
                        .mul => @mulWithOverflow(left >> 15, right),
                        .mod => return if (right > 0) tag(@rem(left >> 15, right >> 15), right >> 15) else slow(operation, a, b),
                    };
                    if (result[1] == 0) return nan_integer | @as(u64, @bitCast(result[0])) >> 15;
                }
            } else if (case.inline_floats) {
                if (asFloat(a)) |x| if (asFloat(b)) |y| switch (operation) {
                    .add => return float(x + y),
                    .sub => return float(x - y),
                    .mul => return float(x * y),
                    .mod => {},
                };
            }
            return slow(operation, a, b);
        }

        /// Python's modulo for a positive divisor.
        fn tag(remainder: i64, divisor: i64) Value {
            const result: u64 = @bitCast(if (remainder < 0) remainder + divisor else remainder);
            return if (tagged) result << 1 | 1 else result | nan_integer;
        }

        noinline fn slow(operation: Operation, a: Value, b: Value) Value {
            if (asInteger(a)) |x| if (asInteger(b)) |y| {
                const result = switch (operation) {
                    .add => @addWithOverflow(x, y),
                    .sub => @subWithOverflow(x, y),
                    .mul => @mulWithOverflow(x, y),
                    .mod => return if (y > 0) integer(@mod(x, y)) else 0,
                };
                return if (result[1] == 0) integer(result[0]) else 0;
            };
            const x = toFloat(a) orelse return 0;
            const y = toFloat(b) orelse return 0;
            return float(switch (operation) {
                .add => x + y,
                .sub => x - y,
                .mul => x * y,
                .mod => return 0,
            });
        }
        fn toFloat(value: Value) ?f64 {
            return asFloat(value) orelse if (asInteger(value)) |i| @floatFromInt(i) else null;
        }

        fn less(a: Value, b: Value) bool {
            if (areIntegers(a, b)) return @as(i64, @bitCast(a)) < @as(i64, @bitCast(b));
            if (case.inline_floats) if (asFloat(a)) |x| if (asFloat(b)) |y| return x < y;
            return slowLess(a, b);
        }
        noinline fn slowLess(a: Value, b: Value) bool {
            return toFloat(a).? < toFloat(b).?;
        }

        // ---- workloads: each returns its result, or 0

        noinline fn integers(n: Value) Value {
            var sum = integer(0);
            var i = integer(0);
            while (less(i, n)) {
                const square = arithmetic(.mul, i, i);
                if (square == 0) return 0;
                const rest = arithmetic(.mod, square, integer(7));
                drop(square);
                if (rest == 0) return 0;
                const next = arithmetic(.add, sum, rest);
                drop(rest);
                if (next == 0) return 0;
                drop(sum);
                sum = next;
                const after = arithmetic(.add, i, integer(1));
                if (after == 0) return 0;
                drop(i);
                i = after;
            }
            drop(i);
            return sum;
        }

        /// Integers of up to 62 bits, such as hashes and nanoseconds.
        noinline fn wide(n: Value) Value {
            const modulus = integer(1 << 59);
            var x = integer(1);
            var i = integer(0);
            while (less(i, n)) {
                const product = arithmetic(.mul, x, integer(5));
                if (product == 0) return 0;
                const sum = arithmetic(.add, product, i);
                drop(product);
                if (sum == 0) return 0;
                const next = arithmetic(.mod, sum, modulus);
                drop(sum);
                if (next == 0) return 0;
                drop(x);
                x = next;
                const after = arithmetic(.add, i, integer(1));
                if (after == 0) return 0;
                drop(i);
                i = after;
            }
            drop(modulus);
            return x;
        }

        noinline fn floats(n: Value, factor: Value, one: Value) Value {
            var x = float(0.5);
            var sum = float(0);
            var i = integer(0);
            while (less(i, n)) {
                const scaled = arithmetic(.mul, factor, x);
                if (scaled == 0) return 0;
                const rest = arithmetic(.sub, one, x);
                if (rest == 0) return 0;
                const next = arithmetic(.mul, scaled, rest);
                drop(scaled);
                drop(rest);
                if (next == 0) return 0;
                drop(x);
                x = next;
                const total = arithmetic(.add, sum, x);
                if (total == 0) return 0;
                drop(sum);
                sum = total;
                const after = arithmetic(.add, i, integer(1));
                if (after == 0) return 0;
                drop(i);
                i = after;
            }
            drop(x);
            return sum;
        }

        /// Numbers of a small generator, times `scale`.
        noinline fn build(n: Value, scale: Value) Value {
            const list = memory.create(List);
            list.items = undefined;
            list.len = 0;
            list.capacity = 0;
            var x = integer(1);
            var i = integer(0);
            while (less(i, n)) {
                const product = arithmetic(.mul, x, integer(1597));
                if (product == 0) return 0;
                const sum = arithmetic(.add, product, integer(51749));
                drop(product);
                if (sum == 0) return 0;
                const next = arithmetic(.mod, sum, integer(244944));
                drop(sum);
                if (next == 0) return 0;
                drop(x);
                x = next;
                const item = arithmetic(.mul, x, scale);
                if (item == 0) return 0;
                append(list, item);
                const after = arithmetic(.add, i, integer(1));
                if (after == 0) return 0;
                drop(i);
                i = after;
            }
            return @intFromPtr(list);
        }
        /// Takes over the reference to the item.
        fn append(list: *List, item: Value) void {
            if (list.len == list.capacity) grow(list);
            list.items[list.len] = item;
            list.len += 1;
        }
        noinline fn grow(list: *List) void {
            list.capacity += list.capacity / 8 + 8; // about what CPython does
            const old: ?*anyopaque = if (list.len == 0) null else @ptrCast(list.items);
            list.items = @ptrCast(@alignCast(std.c.realloc(old, list.capacity * @sizeOf(Value)).?));
        }

        noinline fn sort(value: Value) void {
            const list = instance(List, value).?;
            std.sort.block(Value, list.items[0..list.len], {}, struct {
                fn lessThan(_: void, a: Value, b: Value) bool {
                    return less(a, b);
                }
            }.lessThan);
        }

        fn points(n: usize, x: Value, y: Value) Value {
            const list = memory.create(List);
            list.items = undefined;
            list.len = 0;
            list.capacity = 0;
            for (0..n) |_| {
                const point = memory.create(Point);
                if (pointer(x)) |object| memory.retain(object);
                if (pointer(y)) |object| memory.retain(object);
                point.x = x;
                point.y = y;
                append(list, @intFromPtr(point));
            }
            return @intFromPtr(list);
        }

        /// for _ in range(rounds): for p in points: p.x += p.y
        noinline fn attributes(value: Value, rounds: usize) Value {
            const list = instance(List, value).?;
            for (0..rounds) |_| {
                var i: usize = 0;
                while (i < list.len) : (i += 1) {
                    const item = list.items[i];
                    retain(item);
                    // The hit of an inline cache: the class is the one seen before, so the slots are known.
                    const point = instance(Point, item) orelse return 0;
                    const x = point.x;
                    retain(x);
                    const y = point.y;
                    retain(y);
                    const sum = arithmetic(.add, x, y);
                    release(x);
                    release(y);
                    if (sum == 0) return 0;
                    const old = point.x;
                    point.x = sum;
                    // Nobody can prove that the slot had the only reference.
                    if (pointer(old)) |object| memory.release(object);
                    release(item);
                }
            }
            const last = instance(Point, list.items[list.len - 1]).?.x;
            if (pointer(last)) |object| memory.retain(object);
            return last;
        }

        // ---- measuring

        fn report(comptime workload: []const u8, start: u64, result: Value) void {
            const milliseconds = @as(f64, @floatFromInt(now() - start)) / std.time.ns_per_ms;
            const checked = if (instance(List, result)) |list| list.items[list.len / 2] else result;
            print(workload ++ "\t" ++ case.name() ++ "\t{d:.4}\t{d}\n", .{ milliseconds, toFloat(checked).? });
        }

        fn run() void {
            const n = 5_000_000;
            const items = integer(200_000);
            const eighth = float(0.125);
            const one = float(1);
            const factor = float(3.9);
            var start = now();
            report("integers", start, integers(integer(n)));
            start = now();
            report("wide", start, wide(integer(n)));
            start = now();
            const sum = floats(integer(n), factor, one);
            report("floats", start, sum);
            inline for (.{ "int", "float" }, .{ integer(3), eighth }, .{ integer(0), one }) |kind, scale, first| {
                start = now();
                const list = build(items, scale);
                report("build " ++ kind, start, list);
                start = now();
                sort(list);
                report("sort " ++ kind, start, list);
                memory.release(pointer(list).?);

                const objects = points(1000, first, scale);
                start = now();
                const last = attributes(objects, n / 1000);
                report("attributes " ++ kind, start, last);
                memory.release(pointer(objects).?);
            }
        }
    };
}

/// The same loops when the compiler knows the types (PLAN.md, section 5.5).
const Typed = struct {
    noinline fn integers(n: i64) i64 {
        var sum: i64 = 0;
        var i: i64 = 0;
        while (i < n) {
            const square = @mulWithOverflow(i, i);
            if (square[1] != 0) return -1;
            const next = @addWithOverflow(sum, @mod(square[0], 7));
            if (next[1] != 0) return -1;
            sum = next[0];
            const after = @addWithOverflow(i, 1);
            if (after[1] != 0) return -1;
            i = after[0];
        }
        return sum;
    }

    noinline fn floats(n: i64, factor: f64, one: f64) f64 {
        var x: f64 = 0.5;
        var sum: f64 = 0;
        var i: i64 = 0;
        while (i < n) : (i += 1) {
            x = factor * x * (one - x);
            sum += x;
        }
        return sum;
    }

    fn run() void {
        var start = now();
        const integers_result = integers(5_000_000);
        print("integers\ttyped\t{d:.4}\t{d}\n", .{ milliseconds(start), integers_result });
        start = now();
        const floats_result = floats(5_000_000, 3.9, 1);
        print("floats\ttyped\t{d:.4}\t{d}\n", .{ milliseconds(start), floats_result });
    }
    fn milliseconds(start: u64) f64 {
        return @as(f64, @floatFromInt(now() - start)) / std.time.ns_per_ms;
    }
};

fn print(comptime format: []const u8, arguments: anytype) void {
    var buffer: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, format, arguments) catch unreachable;
    if (std.c.write(1, line.ptr, line.len) != line.len) std.process.abort();
}

fn now() u64 {
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &time) != 0) std.process.abort();
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

/// The argument names one case: a program that ran another before it finds the pool in another order.
pub fn main(init: std.process.Init.Minimal) !void {
    var arguments = init.args.iterate();
    _ = arguments.next();
    const wanted = arguments.next() orelse return error.MissingCase;
    if (std.mem.eql(u8, wanted, "typed")) return Typed.run();
    inline for (cases) |case| if (std.mem.eql(u8, wanted, case.name())) return Runtime(case).run();
    return error.UnknownCase;
}

test "every layout keeps integers and floats" {
    inline for (.{ .tagged, .rotated, .nan }) |values| {
        const R = Runtime(.{ .values = values });
        for ([_]i64{ 0, 1, -1, 7, 1 << 47, 1 << 48, -(1 << 48), 1 << 61, 1 << 62, -(1 << 62), std.math.maxInt(i64), std.math.minInt(i64) }) |number| {
            const value = R.integer(number);
            defer R.drop(value);
            try std.testing.expectEqual(number, R.asInteger(value).?);
            try std.testing.expectEqual(null, R.asFloat(value));
        }
        const smallest: f64 = @bitCast(@as(u64, 3 << 60));
        for ([_]f64{ 0, -0.0, 0.5, -0.5, 3.9, 1e300, -1e300, 1e-300, smallest, -smallest, std.math.inf(f64), std.math.nan(f64) } ++
            .{ std.math.nextAfter(f64, smallest, 1), std.math.nextAfter(f64, smallest, 0) }) |number|
        {
            const value = R.float(number);
            defer R.drop(value);
            try std.testing.expectEqual(@as(u64, @bitCast(number)), @as(u64, @bitCast(R.asFloat(value).?)));
            try std.testing.expectEqual(null, R.asInteger(value));
        }
    }
}

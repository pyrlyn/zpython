//! Spike: what does each candidate Python value representation and each reference-count flavor cost in
//! machine code? Hand-written versions of what ZPython would emit, compared with costs.py on CPython.
//! Not product code. Run with run.sh; results and method are in README.md.
const std = @import("std");

extern "c" fn printf(fmt: [*:0]const u8, ...) c_int;
extern "c" fn clock_gettime(clk: c_int, ts: *[2]c_long) c_int;
extern "c" fn malloc(n: usize) ?*anyopaque;

fn now() f64 {
    var ts: [2]c_long = undefined;
    _ = clock_gettime(if (@import("builtin").os.tag == .macos) 6 else 1, &ts);
    return @as(f64, @floatFromInt(ts[0])) * 1e3 + @as(f64, @floatFromInt(ts[1])) / 1e6;
}

/// Where arithmetic leaves the machine-word range. A real runtime continues with a big integer.
noinline fn slow() noreturn {
    @branchHint(.cold);
    @panic("big integer path reached: the spike's inputs must stay in range");
}

// ---- unboxed i64 ---------------------------------------------------------------------------------

fn addC(a: i64, b: i64) i64 {
    const r = @addWithOverflow(a, b);
    if (r[1] != 0) slow();
    return r[0];
}
fn subC(a: i64, b: i64) i64 {
    const r = @subWithOverflow(a, b);
    if (r[1] != 0) slow();
    return r[0];
}
fn mulC(a: i64, b: i64) i64 {
    const r = @mulWithOverflow(a, b);
    if (r[1] != 0) slow();
    return r[0];
}

noinline fn fibWrap(n: i64) i64 {
    if (n < 2) return n;
    return fibWrap(n -% 1) +% fibWrap(n -% 2);
}
noinline fn fibCheck(n: i64) i64 {
    if (n < 2) return n;
    return addC(fibCheck(subC(n, 1)), fibCheck(subC(n, 2)));
}
noinline fn loopWrap(n: i64) i64 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < n) : (i +%= 1) s +%= @rem(i *% i, 7);
    return s;
}
noinline fn loopCheck(n: i64) i64 {
    var s: i64 = 0;
    var i: i64 = 0;
    while (i < n) : (i += 1) s = addC(s, @rem(mulC(i, i), 7));
    return s;
}

// ---- tagged word: bit 0 clear = 63-bit integer shifted left by one, set = heap pointer -----------

const Tagged = i64;
fn tag(v: i64) Tagged {
    return v << 1;
}
fn bothInt(a: Tagged, b: Tagged) bool {
    return (a | b) & 1 == 0;
}
fn addT(a: Tagged, b: Tagged) Tagged {
    if (!bothInt(a, b)) slow();
    return addC(a, b);
}
fn subT(a: Tagged, b: Tagged) Tagged {
    if (!bothInt(a, b)) slow();
    return subC(a, b);
}
fn mulT(a: Tagged, b: Tagged) Tagged {
    if (!bothInt(a, b)) slow();
    return mulC(a >> 1, b);
}
fn ltT(a: Tagged, b: Tagged) bool {
    if (!bothInt(a, b)) slow();
    return a < b;
}
/// Python's floor modulo for a positive right operand, which is all the loop uses.
fn modT(a: Tagged, b: Tagged) Tagged {
    if (!bothInt(a, b) or b <= 0) slow();
    const r = @rem(a, b);
    return if (r < 0) r + b else r;
}
noinline fn fibTag(n: Tagged) Tagged {
    if (ltT(n, tag(2))) return n;
    return addT(fibTag(subT(n, tag(1))), fibTag(subT(n, tag(2))));
}
noinline fn loopTag(n: Tagged) Tagged {
    var s: Tagged = 0;
    var i: Tagged = 0;
    while (ltT(i, n)) : (i = addT(i, tag(1))) s = addT(s, modT(mulT(i, i), tag(7)));
    return s;
}

// ---- boxed: a counted heap object per integer, with a type check on every operation ---------------

const Type = struct { id: u32 };
var int_type: Type = .{ .id = 1 };
const Obj = struct { rc: u64, ty: *Type, v: i64 };
const immortal: u64 = 1 << 62;
var small: [262]Obj = undefined;
var free_list: ?*Obj = null;

fn box(v: i64) *Obj {
    if (v >= -5 and v <= 256) return &small[@intCast(v + 5)];
    const o = if (free_list) |f| blk: {
        free_list = @ptrFromInt(@as(usize, @bitCast(f.v)));
        break :blk f;
    } else @as(*Obj, @ptrCast(@alignCast(malloc(@sizeOf(Obj)).?)));
    o.* = .{ .rc = 1, .ty = &int_type, .v = v };
    return o;
}
fn unbox(o: *Obj) i64 {
    if (o.ty != &int_type) slow();
    return o.v;
}
fn dropObj(o: *Obj) void {
    if (o.rc >= immortal) return;
    o.rc -= 1;
    if (o.rc == 0) {
        o.v = if (free_list) |f| @bitCast(@intFromPtr(f)) else 0;
        free_list = o;
    }
}
/// Borrows its argument and returns an owned object.
noinline fn fibBox(n: *Obj) *Obj {
    if (unbox(n) < 2) {
        if (n.rc < immortal) n.rc += 1;
        return n;
    }
    const a1 = box(subC(unbox(n), 1));
    const r1 = fibBox(a1);
    dropObj(a1);
    const a2 = box(subC(unbox(n), 2));
    const r2 = fibBox(a2);
    dropObj(a2);
    const r = box(addC(unbox(r1), unbox(r2)));
    dropObj(r1);
    dropObj(r2);
    return r;
}
noinline fn loopBox(n: *Obj) *Obj {
    var s = box(0);
    var i = box(0);
    while (unbox(i) < unbox(n)) {
        const sq = box(mulC(unbox(i), unbox(i)));
        const m = box(@mod(unbox(sq), 7));
        dropObj(sq);
        const t = box(addC(unbox(s), unbox(m)));
        dropObj(m);
        dropObj(s);
        s = t;
        const j = box(addC(unbox(i), 1));
        dropObj(i);
        i = j;
    }
    dropObj(i);
    return s;
}

// ---- reference counts: walk a list, retaining the next node and releasing the current one ---------

const Node = struct { rc: u64, owner: usize, shared: u64, next: ?*Node, v: i64 };
const Flavor = enum { elided, plain, biased, atomic };

fn threadId() usize {
    return switch (@import("builtin").cpu.arch) {
        .aarch64 => if (@import("builtin").os.tag == .macos)
            asm ("mrs %[r], tpidrro_el0"
                : [r] "=r" (-> usize),
            )
        else
            asm ("mrs %[r], tpidr_el0"
                : [r] "=r" (-> usize),
            ),
        .x86_64 => if (@import("builtin").os.tag == .macos)
            asm ("movq %%gs:0, %[r]"
                : [r] "=r" (-> usize),
            )
        else
            asm ("movq %%fs:0, %[r]"
                : [r] "=r" (-> usize),
            ),
        else => @compileError("add a thread id read for this target"),
    };
}
fn retain(comptime f: Flavor, n: *Node) void {
    switch (f) {
        .elided => {},
        .plain => n.rc += 1,
        .biased => if (n.owner == threadId()) {
            n.rc += 1;
        } else {
            _ = @atomicRmw(u64, &n.shared, .Add, 1, .monotonic);
        },
        .atomic => _ = @atomicRmw(u64, &n.rc, .Add, 1, .monotonic),
    }
}
fn release(comptime f: Flavor, n: *Node) void {
    switch (f) {
        .elided => {},
        .plain => {
            n.rc -= 1;
            if (n.rc == 0) slow();
        },
        .biased => if (n.owner == threadId()) {
            n.rc -= 1;
            if (n.rc == 0) slow();
        } else {
            _ = @atomicRmw(u64, &n.shared, .Sub, 1, .release);
        },
        .atomic => if (@atomicRmw(u64, &n.rc, .Sub, 1, .acq_rel) == 1) slow(),
    }
}
fn walker(comptime f: Flavor) type {
    return struct {
        noinline fn walk(head: *Node, rounds: i64) i64 {
            var s: i64 = 0;
            var r: i64 = 0;
            while (r < rounds) : (r += 1) {
                var cur: *Node = head;
                retain(f, cur);
                while (true) {
                    s = addC(s, cur.v);
                    const nx = cur.next orelse break;
                    retain(f, nx);
                    release(f, cur);
                    cur = nx;
                }
                release(f, cur);
            }
            return s;
        }
        /// The same counting on objects reached through an array. No load waits for the previous object, so
        /// the counts are not hidden behind the latency of a pointer chase.
        noinline fn scan(items: []const *Node, rounds: i64) i64 {
            var s: i64 = 0;
            var r: i64 = 0;
            while (r < rounds) : (r += 1) {
                var cur: *Node = items[0];
                retain(f, cur);
                s = addC(s, cur.v);
                for (items[1..]) |nx| {
                    retain(f, nx);
                    release(f, cur);
                    s = addC(s, nx.v);
                    cur = nx;
                }
                release(f, cur);
            }
            return s;
        }
    };
}

// ---- harness ---------------------------------------------------------------------------------------

var sink: i64 = 0;
var fib_n: i64 = 35;
var loop_n: i64 = 10_000_000;
var rounds_n: i64 = 10_000;

/// An input the optimizer cannot see through.
fn opaque_(p: *i64) i64 {
    return @as(*volatile i64, p).*;
}
fn report(name: [*:0]const u8, expect: i64, comptime run: fn () i64) void {
    var t: [9]f64 = undefined;
    for (&t) |*x| {
        const t0 = now();
        const r = run();
        x.* = now() - t0;
        if (r != expect) @panic("wrong result");
        sink +%= r;
    }
    std.mem.sort(f64, &t, {}, std.sort.asc(f64));
    _ = printf("%s\t%.3f\t%.3f\t%.3f\n", name, t[4], t[0], t[8]);
}

const list_len = 1000;
var nodes: [list_len]Node = undefined;
var item_ptrs: [list_len]*Node = undefined;

fn scanRun(comptime f: Flavor) fn () i64 {
    return struct {
        fn run() i64 {
            return walker(f).scan(&item_ptrs, opaque_(&rounds_n));
        }
    }.run;
}

fn walkRun(comptime f: Flavor) fn () i64 {
    return struct {
        fn run() i64 {
            return walker(f).walk(&nodes[0], opaque_(&rounds_n));
        }
    }.run;
}

pub fn main() void {
    for (&small, 0..) |*o, i| o.* = .{ .rc = immortal, .ty = &int_type, .v = @as(i64, @intCast(i)) - 5 };
    for (&nodes, 0..) |*n, i| n.* = .{
        .rc = 1,
        .owner = threadId(),
        .shared = 0,
        .next = if (i + 1 < list_len) &nodes[i + 1] else null,
        .v = @intCast(i),
    };
    for (&item_ptrs, &nodes) |*p, *n| p.* = n;
    const fib35 = 9227465;
    const loop10m = 19999999; // what costs.py prints
    const walk_sum = 10_000 * (list_len * (list_len - 1) / 2);
    _ = printf("case\tmedian_ms\tmin_ms\tmax_ms\n");
    report("fib/i64-wrapping", fib35, struct {
        fn f() i64 {
            return fibWrap(opaque_(&fib_n));
        }
    }.f);
    report("fib/i64-checked", fib35, struct {
        fn f() i64 {
            return fibCheck(opaque_(&fib_n));
        }
    }.f);
    report("fib/tagged", fib35, struct {
        fn f() i64 {
            return fibTag(tag(opaque_(&fib_n))) >> 1;
        }
    }.f);
    report("fib/boxed", fib35, struct {
        fn f() i64 {
            const n = box(opaque_(&fib_n));
            const r = fibBox(n);
            defer dropObj(r);
            return unbox(r);
        }
    }.f);
    report("loop/i64-wrapping", loop10m, struct {
        fn f() i64 {
            return loopWrap(opaque_(&loop_n));
        }
    }.f);
    report("loop/i64-checked", loop10m, struct {
        fn f() i64 {
            return loopCheck(opaque_(&loop_n));
        }
    }.f);
    report("loop/tagged", loop10m, struct {
        fn f() i64 {
            return loopTag(tag(opaque_(&loop_n))) >> 1;
        }
    }.f);
    report("loop/boxed", loop10m, struct {
        fn f() i64 {
            const n = box(opaque_(&loop_n));
            const r = loopBox(n);
            defer dropObj(r);
            defer dropObj(n);
            return unbox(r);
        }
    }.f);
    report("walk/rc-elided", walk_sum, walkRun(.elided));
    report("walk/rc-plain", walk_sum, walkRun(.plain));
    report("walk/rc-biased", walk_sum, walkRun(.biased));
    report("walk/rc-atomic", walk_sum, walkRun(.atomic));
    report("scan/rc-elided", walk_sum, scanRun(.elided));
    report("scan/rc-plain", walk_sum, scanRun(.plain));
    report("scan/rc-biased", walk_sum, scanRun(.biased));
    report("scan/rc-atomic", walk_sum, scanRun(.atomic));
}

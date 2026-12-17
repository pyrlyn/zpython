//! zjit host: zjit_host module.zjit o0|o2 tagged(0|1) name arg reps compile_reps
//! prints "result median_ms parse_us 0 compile_us cold_us peak_rss_mb code_bytes"
//! `compile_us` covers IR verification, the optimizer (o2), code generation and the executable mapping.
const std = @import("std");
const pj = @import("pyrlyn_jit");
const gpa = std.heap.c_allocator;

extern "c" fn clock_gettime_nsec_np(clock: c_int) u64;
fn us() f64 {
    return @as(f64, @floatFromInt(clock_gettime_nsec_np(8))) / 1e3; // CLOCK_UPTIME_RAW
}

extern fn zpy_exit(i64) i64;
extern fn zpy_tag_add(i64, i64) i64;
extern fn zpy_tag_sub(i64, i64) i64;
extern fn zpy_tag_mul(i64, i64) i64;
extern fn zpy_tag_floordiv(i64, i64) i64;
extern fn zpy_tag_mod(i64, i64) i64;
extern fn zpy_tag_cmp(i64, i64, i64) i64;

fn helper(name: []const u8) ?usize {
    inline for (.{ "zpy_exit", "zpy_tag_add", "zpy_tag_sub", "zpy_tag_mul", "zpy_tag_floordiv", "zpy_tag_mod", "zpy_tag_cmp" }) |h| {
        if (std.mem.eql(u8, name, h)) return @intFromPtr(&@field(@This(), h));
    }
    return null;
}

fn median(v: []f64) f64 {
    std.mem.sort(f64, v, {}, std.sort.asc(f64));
    return v[v.len / 2];
}

pub fn main(init: std.process.Init.Minimal) !void {
    const t00 = us();
    const args = try init.args.toSlice(gpa);
    const src = try readFile(args[1]);
    const o2 = std.mem.eql(u8, args[2], "o2");
    const tagged = args[3][0] == '1';
    const arg = try std.fmt.parseInt(i64, args[5], 10);
    const reps = try std.fmt.parseInt(usize, args[6], 10);
    const compiles = try std.fmt.parseInt(usize, args[7], 10);
    var tp: [64]f64 = undefined;
    var tc: [64]f64 = undefined;
    var ms: [64]f64 = undefined;
    var cold: f64 = 0;
    var fun: *const fn (i64) callconv(.c) i64 = undefined;
    var code: usize = 0;
    for (0..compiles) |k| {
        const e = try pj.engine.Engine.create(gpa, .{ .hot_calls = 0, .profile = false, .opt = .{ .level = if (o2) .o2 else .o0, .vector = .none } });
        // Reserve every function first: calls need entry addresses.
        var names: std.ArrayList([]const u8) = .empty;
        var ids: std.ArrayList(pj.engine.FuncId) = .empty;
        var texts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitSequence(u8, src, "func ");
        _ = it.next();
        while (it.next()) |f| {
            try names.append(gpa, f[0..std.mem.indexOfScalar(u8, f, ' ').?]);
            try ids.append(gpa, try e.reserve());
            try texts.append(gpa, f);
        }
        tp[k] = 0;
        tc[k] = 0;
        for (texts.items, ids.items) |t, id| {
            const t0 = us();
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(gpa, "func ");
            var rest = t;
            while (std.mem.indexOf(u8, rest, "{{")) |i| {
                const end = std.mem.indexOf(u8, rest, "}}").?;
                const name = rest[i + 2 .. end];
                try out.appendSlice(gpa, rest[0..i]);
                const addr = helper(name) orelse for (names.items, ids.items) |n, x| {
                    if (std.mem.eql(u8, n, name)) break e.address(x);
                } else return error.UnknownCallee;
                try out.print(gpa, "{d}", .{addr});
                rest = rest[end + 2 ..];
            }
            try out.appendSlice(gpa, rest);
            var f = try pj.ir.parse(gpa, out.items);
            defer f.deinit();
            const t1 = us();
            try e.define(id, &f);
            tp[k] += t1 - t0;
            tc[k] += us() - t1;
        }
        if (k == 0) cold = us() - t00;
        const st = e.stats();
        if (st.last_error) |err| return err;
        code = st.code_bytes;
        for (names.items, ids.items) |n, id| {
            if (std.mem.eql(u8, n, args[4])) fun = e.ptr(id, @TypeOf(fun));
        }
    }
    var r: i64 = 0;
    for (0..reps) |k| {
        const s = us();
        r = fun(if (tagged) arg * 2 else arg);
        ms[k] = (us() - s) / 1e3;
    }
    var ru: std.c.rusage = undefined;
    _ = std.c.getrusage(0, &ru);
    _ = std.c.printf("%lld %.4f %.1f 0 %.1f %.1f %ld %zu\n", @as(c_longlong, if (tagged) r >> 1 else r), median(ms[0..reps]), median(tp[0..compiles]), median(tc[0..compiles]), cold, @as(c_long, @intCast(@divTrunc(ru.maxrss, 1 << 20))), code);
}

fn readFile(path: [:0]const u8) ![]u8 {
    const f = std.c.fopen(path, "r") orelse return error.OpenFailed;
    defer _ = std.c.fclose(f);
    const buf = try gpa.alloc(u8, 1 << 20);
    return buf[0..std.c.fread(buf.ptr, 1, buf.len, f)];
}

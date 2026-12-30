//! zpython's interface to zgc: counting, immortal objects, and the host
//! functions that zgc calls. GC mode links zgc's `perceus`, ARC mode its `rc`;
//! nothing in this file depends on which one it is. See docs/zgc.md.

const std = @import("std");
const zgc = @import("zgc");

/// The layout and the rules below were written for this `ZGC_API_VERSION`.
const api_version = 1;

comptime {
    if (zgc.api_version != api_version) {
        @compileError(std.fmt.comptimePrint(
            "zpython needs ZGC_API_VERSION {d}, but the pinned zgc has {d}; review runtime/memory.zig and docs/zgc.md",
            .{ api_version, zgc.api_version },
        ));
    }
}

/// The first two words of every object.
pub const Object = extern struct {
    /// Bits 0-31 count references. The rest belongs to zgc.
    header: u64,
    vtable: *const VTable,
};

pub const Visit = zgc.VisitFn;

/// What zgc asks an object's class for. Build it with `vtable`.
pub const VTable = zgc.VTab;

/// An object whose count has this bit is immortal: counting skips it.
/// A count that grows this far by itself stays there, so it cannot overflow.
const immortal_bit: u64 = 1 << 31;

pub fn isImmortal(object: *const Object) bool {
    return object.header & immortal_bit != 0;
}

/// Makes an object live forever. What it refers to must be immortal as well,
/// because the collector does not look inside an immortal object.
pub fn makeImmortal(object: *Object) void {
    object.header |= immortal_bit;
}

pub fn count(object: *const Object) u32 {
    return @truncate(object.header & zgc.CNT_MASK);
}

pub fn retain(object: *Object) void {
    if (isImmortal(object)) return;
    object.header += 1;
}

pub fn release(object: *Object) void {
    if (isImmortal(object)) return;
    std.debug.assert(count(object) != 0);
    object.header -= 1;
    const traced = object.vtable.cyclic != null;
    if (count(object) != 0) {
        // It may have been the last reference into a garbage cycle.
        if (traced) rt_cc_possible_root(object);
        return;
    }
    object.vtable.trav.?(object, releaseVisit);
    object.vtable.relo.?(object);
    // zgc frees a traced object itself when it still has it in a buffer.
    if (traced) rt_cc_dead(object) else object.vtable.freemem.?(object);
}

fn releaseVisit(child: ?*anyopaque) callconv(.c) void {
    if (child) |object| release(@ptrCast(@alignCast(object)));
}

/// The function table of the class `T`, which is an `extern struct` that starts
/// with `Object` and declares
///
/// - `cyclic`: whether an instance can be part of a reference cycle;
/// - `visitChildren(self, visitor)`: calls `visitor.visit` for each reference;
/// - `deinit(self)`: gives back what is not a reference, such as storage.
pub fn vtable(comptime T: type) *const VTable {
    const functions = struct {
        fn trav(object: ?*anyopaque, visit: ?Visit) callconv(.c) void {
            self(object).visitChildren(Visitor{ .function = visit.? });
        }
        fn relo(object: ?*anyopaque) callconv(.c) void {
            self(object).deinit();
        }
        fn freemem(object: ?*anyopaque) callconv(.c) void {
            if (T.cyclic) rt_free_trace(object, @sizeOf(T)) else rt_free(object, @sizeOf(T));
        }
        fn self(object: ?*anyopaque) *T {
            return @ptrCast(@alignCast(object.?));
        }
        const table: VTable = .{
            .rel = releaseVisit,
            .trav = trav,
            .relo = relo,
            .freemem = freemem,
            // The other form of this field, a list of offsets, would let the
            // collector read references past `Visitor`.
            .cyclic = if (T.cyclic) @ptrFromInt(1) else null,
        };
    };
    return &functions.table;
}

/// Hands references to zgc and hides the immortal ones: the collector takes
/// back a count for each reference it follows, and an immortal count never
/// comes back up.
pub const Visitor = struct {
    function: Visit,

    pub fn visit(self: Visitor, child: ?*Object) void {
        const object = child orelse return;
        if (!isImmortal(object)) self.function(object);
    }
};

/// Allocates an instance of `T` with one reference. The caller sets the fields
/// after `Object` before it does anything else with the instance.
pub fn create(comptime T: type) *T {
    comptime std.debug.assert(@offsetOf(T, "object") == 0);
    const memory = if (T.cyclic) rt_alloc_trace(@sizeOf(T)) else rt_alloc(@sizeOf(T));
    const instance: *T = @ptrCast(@alignCast(memory.?));
    instance.object = .{ .header = 1, .vtable = vtable(T) };
    return instance;
}

/// Frees every garbage cycle in GC mode. ARC mode has no collector, so this
/// does nothing there.
pub fn collect() void {
    rt_gc_collect();
}

pub const Stats = zgc.Stats;

pub fn stats() Stats {
    var result: Stats = .{};
    rt_gc_stats(&result);
    return result;
}

/// The name of the linked collector: "perceus" or "rc".
pub fn collectorName() [:0]const u8 {
    return std.mem.span(rt_gc_name());
}

/// Objects that are allocated and not freed. Only counted when zgc is built
/// with its leak check.
pub fn liveObjects() i64 {
    return live_objects;
}

extern fn rt_alloc(size: i64) ?*anyopaque;
extern fn rt_free(object: ?*anyopaque, size: i64) void;
extern fn rt_alloc_trace(size: i64) ?*anyopaque;
extern fn rt_free_trace(object: ?*anyopaque, size: i64) void;
extern fn rt_cc_possible_root(object: ?*anyopaque) void;
extern fn rt_cc_dead(object: ?*anyopaque) void;
extern fn rt_gc_collect() void;
extern fn rt_gc_name() [*:0]const u8;
extern fn rt_gc_stats(out: *Stats) void;

// The host side: zgc links against everything below.

var live_objects: i64 = 0;

/// Not zero while a release that was put off is being finished. zpython does
/// not put releases off yet (docs/zgc.md, "Gaps").
export var rt_rel_draining: c_int = 0;

// These two matter to collectors with deferred counting, and to objects that
// share a container. zpython has neither, but zgc writes to them.
export var rt_relo_owner: c_int = 0;
export threadlocal var rt_trav_mode: c_int = 0;

export fn rt_panic(message: [*:0]const u8) noreturn {
    std.debug.print("zpython: fatal error in zgc: {s}\n", .{message});
    std.process.abort();
}

export fn rt_nanos() i64 {
    var now: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &now) != 0) std.process.abort();
    return @as(i64, now.sec) * std.time.ns_per_s + now.nsec;
}

/// zgc's own statistics have the total and the longest pause.
export fn rt_gc_note_pause(_: i64) void {}

export fn rt_leak_obj(change: i64) void {
    live_objects += change;
}

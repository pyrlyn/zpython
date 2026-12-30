//! The object contract in one memory mode, with zgc's leak check on. The build
//! runs these tests once with each of the two libraries.

const std = @import("std");
const testing = std.testing;
const memory = @import("memory.zig");
const Object = memory.Object;

const gc = @import("options").gc;

/// Refers to nothing, so it cannot be part of a cycle.
const Leaf = extern struct {
    object: Object,

    pub const cyclic = false;
    var destroyed: usize = 0;

    pub fn visitChildren(_: *Leaf, _: memory.Visitor) void {}
    pub fn deinit(_: *Leaf) void {
        destroyed += 1;
    }
};

/// Refers to any two objects, so it can be part of a cycle.
const Pair = extern struct {
    object: Object,
    first: ?*Object = null,
    second: ?*Object = null,
    storage: *u64,

    pub const cyclic = true;
    var destroyed: usize = 0;

    pub fn visitChildren(self: *Pair, visitor: memory.Visitor) void {
        visitor.visit(self.first);
        visitor.visit(self.second);
    }
    pub fn deinit(self: *Pair) void {
        std.heap.c_allocator.destroy(self.storage);
        destroyed += 1;
    }
};

fn newLeaf() *Leaf {
    return memory.create(Leaf);
}

/// Takes over the references that it is given.
fn newPair(first: ?*Object, second: ?*Object) !*Pair {
    const storage = try std.heap.c_allocator.create(u64);
    const pair = memory.create(Pair);
    pair.first = first;
    pair.second = second;
    pair.storage = storage;
    return pair;
}

/// Stores a new reference to `value` and releases the old one.
fn set(field: *?*Object, value: ?*Object) void {
    if (value) |new| memory.retain(new);
    const old = field.*;
    field.* = value;
    if (old) |previous| memory.release(previous);
}

/// Two objects that refer to each other. The caller owns only the result.
fn newRing() !*Pair {
    const a = try newPair(null, null);
    const b = try newPair(null, null);
    a.first = &b.object;
    set(&b.first, &a.object);
    return a;
}

test "the build links the library that the mode names" {
    try testing.expectEqualStrings(if (gc) "perceus" else "rc", memory.collectorName());
}

test "an object that cannot be in a cycle dies at the last release" {
    const live = memory.liveObjects();
    const destroyed = Leaf.destroyed;
    const leaf = newLeaf();
    memory.retain(&leaf.object);
    try testing.expectEqual(2, memory.count(&leaf.object));
    memory.release(&leaf.object);
    try testing.expectEqual(live + 1, memory.liveObjects());
    memory.release(&leaf.object);
    try testing.expectEqual(live, memory.liveObjects());
    try testing.expectEqual(destroyed + 1, Leaf.destroyed);
}

test "an object that is in no cycle dies at the last release, and so does what it held" {
    const live = memory.liveObjects();
    const inner = try newPair(&newLeaf().object, null);
    const outer = try newPair(&inner.object, &newLeaf().object);
    try testing.expectEqual(live + 4, memory.liveObjects());
    memory.release(&outer.object);
    try testing.expectEqual(live, memory.liveObjects());
}

test "a buffered object is destroyed at the last release, and its memory waits for the collector" {
    const live = memory.liveObjects();
    const destroyed = Pair.destroyed;
    const pair = try newPair(&newLeaf().object, null);
    memory.retain(&pair.object);
    memory.release(&pair.object); // not the last one: the collector buffers it
    memory.release(&pair.object);
    try testing.expectEqual(destroyed + 1, Pair.destroyed);
    try testing.expectEqual(live + @intFromBool(gc), memory.liveObjects());
    memory.collect();
    try testing.expectEqual(live, memory.liveObjects());
    try testing.expectEqual(destroyed + 1, Pair.destroyed);
}

test "a garbage cycle is collected in GC mode and leaks in ARC mode" {
    const live = memory.liveObjects();
    const reclaimed = memory.stats().reclaimed;
    const ring = try newRing();
    set(&ring.second, &newLeaf().object);
    memory.release(ring.second.?);
    memory.release(&ring.object);
    try testing.expectEqual(live + 3, memory.liveObjects());

    memory.collect();
    if (gc) {
        try testing.expectEqual(live, memory.liveObjects());
        try testing.expectEqual(reclaimed + 2, memory.stats().reclaimed);
    } else {
        try testing.expectEqual(live + 3, memory.liveObjects());
        // Nothing but the cycle leaked: without it, everything goes.
        set(&ring.first, null);
        try testing.expectEqual(live, memory.liveObjects());
    }
}

test "a cycle that something still refers to survives a collection" {
    const live = memory.liveObjects();
    const ring = try newRing();
    memory.retain(&ring.object);
    memory.release(&ring.object); // a possible root that is alive
    memory.collect();
    try testing.expectEqual(live + 2, memory.liveObjects());
    try testing.expectEqual(2, memory.count(&ring.object));
    try testing.expectEqual(1, memory.count(ring.first.?));

    set(&ring.first, null);
    memory.release(&ring.object);
    memory.collect();
    try testing.expectEqual(live, memory.liveObjects());
}

test "nothing counts or collects an immortal object" {
    const leaf = newLeaf();
    memory.makeImmortal(&leaf.object);
    // The class of the objects below, which refers to itself.
    const class = try newPair(null, null);
    class.first = &class.object;
    memory.makeImmortal(&class.object);
    const leaf_header = leaf.object.header;
    const class_header = class.object.header;
    const live = memory.liveObjects();

    memory.retain(&class.object);
    memory.release(&class.object);
    memory.release(&class.object);
    memory.release(&leaf.object);

    for (0..100) |_| {
        const ring = try newRing();
        set(&ring.second, &class.object);
        const other: *Pair = @ptrCast(@alignCast(ring.first.?));
        set(&other.second, &leaf.object);
        if (!gc) set(&ring.first, null);
        memory.release(&ring.object);
    }
    memory.collect();
    try testing.expectEqual(live, memory.liveObjects());
    try testing.expectEqual(leaf_header, leaf.object.header);
    try testing.expectEqual(class_header, class.object.header);
}

test "GC mode collects without being asked" {
    if (!gc) return;
    const live = memory.liveObjects();
    const rings = 50_000;
    var most: i64 = 0;
    for (0..rings) |_| {
        memory.release(&(try newRing()).object);
        most = @max(most, memory.liveObjects() - live);
    }
    try testing.expect(most < rings);
    memory.collect();
    try testing.expectEqual(live, memory.liveObjects());
}

test "a random graph keeps exactly what can be reached" {
    const live = memory.liveObjects();
    var random_state: std.Random.DefaultPrng = .init(5);
    const random = random_state.random();
    var roots: [16]?*Object = @splat(null);

    var unasked: i64 = 0;
    for (0..10) |_| {
        const collections = memory.stats().collections;
        for (0..40_000) |_| {
            const root = &roots[random.uintLessThan(usize, roots.len)];
            const other = roots[random.uintLessThan(usize, roots.len)];
            switch (random.uintLessThan(u8, 8)) {
                0, 1, 2 => {
                    const pair = try newPair(null, null);
                    set(&pair.first, root.*);
                    set(&pair.second, other);
                    set(root, &pair.object);
                    memory.release(&pair.object);
                },
                3, 4, 5 => if (root.*) |object| {
                    const pair: *Pair = @ptrCast(@alignCast(object));
                    set(if (random.boolean()) &pair.first else &pair.second, other);
                },
                6 => set(root, other),
                else => set(root, null),
            }
        }
        unasked += memory.stats().collections - collections;
        memory.collect();

        var seen: std.AutoArrayHashMapUnmanaged(*Object, u32) = .empty;
        defer seen.deinit(testing.allocator);
        for (roots) |root| try reach(&seen, root);
        var next: usize = 0;
        while (next < seen.count()) : (next += 1) {
            const pair: *Pair = @ptrCast(@alignCast(seen.keys()[next]));
            try reach(&seen, pair.first);
            try reach(&seen, pair.second);
        }
        // In ARC mode the cycles that were dropped stay, and so do their references.
        for (seen.keys(), seen.values()) |object, references| {
            if (gc) try testing.expectEqual(references, memory.count(object)) else try testing.expect(memory.count(object) >= references);
        }
        const alive: usize = @intCast(memory.liveObjects() - live);
        if (gc) try testing.expectEqual(seen.count(), alive) else try testing.expect(alive >= seen.count());
    }

    for (&roots) |*root| set(root, null);
    memory.collect();
    // Those ran in the middle of a release.
    if (gc) try testing.expect(unasked > 0);
    if (gc) try testing.expectEqual(live, memory.liveObjects());
}

fn reach(seen: *std.AutoArrayHashMapUnmanaged(*Object, u32), reference: ?*Object) !void {
    const entry = try seen.getOrPutValue(testing.allocator, reference orelse return, 0);
    entry.value_ptr.* += 1;
}

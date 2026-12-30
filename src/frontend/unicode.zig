//! What the frontend needs to know about characters: which ones names consist
//! of, how names are normalized, and the characters of `\N{...}`. The tables
//! come from CPython; unicode.py and printable.py write and describe them.

const std = @import("std");
const printable = @import("printable.zig");
const Allocator = std.mem.Allocator;

/// Rows of `columns` integers, sorted by the first ones.
fn Table(comptime columns: usize) type {
    return struct {
        bytes: []const u8,

        const Row = [columns]u32;

        fn row(self: @This(), index: usize) Row {
            var result: Row = undefined;
            for (&result, 0..) |*cell, i| cell.* = std.mem.readInt(u32, self.bytes[(index * columns + i) * 4 ..][0..4], .little);
            return result;
        }

        /// The number of rows that are not greater than `key`.
        fn upTo(self: @This(), comptime keys: usize, key: [keys]u32) usize {
            var low: usize = 0;
            var high = self.bytes.len / @sizeOf(Row);
            while (low < high) {
                const middle = low + (high - low) / 2;
                const cells = self.row(middle);
                if (std.mem.order(u32, cells[0..keys], &key) == .gt) high = middle else low = middle + 1;
            }
            return low;
        }

        fn find(self: @This(), comptime keys: usize, key: [keys]u32) ?Row {
            const index = self.upTo(keys, key);
            if (index == 0) return null;
            const cells = self.row(index - 1);
            return if (std.mem.eql(u32, cells[0..keys], &key)) cells else null;
        }
    };
}

const Tables = struct {
    start: Table(1),
    @"continue": Table(1),
    decompositions: Table(3),
    characters: Table(1),
    compositions: Table(3),
    classes: Table(2),
};

const tables: Tables = tables: {
    const file = @embedFile("unicode_tables.bin");
    var result: Tables = undefined;
    var at: usize = 0;
    for (@typeInfo(Tables).@"struct".field_names, @typeInfo(Tables).@"struct".field_types) |name, T| {
        const size = std.mem.readInt(u32, file[at..][0..4], .little) * @sizeOf(T.Row);
        @field(result, name) = .{ .bytes = file[at + 4 ..][0..size] };
        at += 4 + size;
    }
    std.debug.assert(at == file.len);
    break :tables result;
};

/// Whether a name can start with this character.
pub fn startsName(c: u21) bool {
    return tables.start.upTo(1, .{c}) % 2 == 1;
}

/// Whether this character can be in a name after the first one.
pub fn continuesName(c: u21) bool {
    return tables.@"continue".upTo(1, .{c}) % 2 == 1;
}

/// What `str.isprintable` says about one character.
pub fn isPrintable(code: u21) bool {
    // An odd number of changes up to here means that the last one was to true.
    return std.sort.upperBound(u21, &printable.changes, code, struct {
        fn order(wanted: u21, change: u21) std.math.Order {
            return std.math.order(wanted, change);
        }
    }.order) % 2 == 1;
}

/// The name in the normalization form NFKC. `name` is valid UTF-8 with only
/// characters that names allow.
pub fn normalizeName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var text: std.ArrayList(u21) = .empty;
    var view = std.unicode.Utf8View.initUnchecked(name).iterator();
    while (view.nextCodepoint()) |c| {
        if (tables.decompositions.find(1, .{c})) |found| {
            for (0..found[2]) |i| try text.append(arena, @intCast(tables.characters.row(found[1] + i)[0]));
        } else try text.append(arena, c);
    }

    // Marks after a character in the order of their classes.
    const characters = text.items;
    for (1..characters.len) |i| {
        const class = classOf(characters[i]);
        if (class == 0) continue;
        var j = i;
        while (j > 0 and classOf(characters[j - 1]) > class) : (j -= 1) std.mem.swap(u21, &characters[j], &characters[j - 1]);
    }

    // Each character joins the last one of class 0, unless one between them
    // has the same class or a greater one.
    var length: usize = 0;
    var starter: ?usize = null;
    var last_class: u32 = 0;
    for (characters) |c| {
        const class = classOf(c);
        if (starter) |s| {
            if (length == s + 1 or last_class < class) if (compose(characters[s], c)) |composed| {
                characters[s] = composed;
                continue;
            };
        }
        if (class == 0) starter = length;
        last_class = class;
        characters[length] = c;
        length += 1;
    }

    var result: std.ArrayList(u8) = .empty;
    for (characters[0..length]) |c| {
        var buffer: [4]u8 = undefined;
        try result.appendSlice(arena, buffer[0 .. std.unicode.utf8Encode(c, &buffer) catch unreachable]);
    }
    return result.items;
}

fn classOf(c: u21) u32 {
    return if (tables.classes.find(1, .{c})) |found| found[1] else 0;
}

fn compose(a: u21, b: u21) ?u21 {
    // Hangul: a leading consonant and a vowel, and then a trailing consonant.
    const leading = 0x1100;
    const vowel = 0x1161;
    const trailing = 0x11a7;
    const syllable = 0xac00;
    if (a >= leading and a < leading + 19 and b >= vowel and b < vowel + 21) {
        return syllable + ((a - leading) * 21 + (b - vowel)) * 28;
    }
    if (a >= syllable and a < syllable + 19 * 21 * 28 and (a - syllable) % 28 == 0 and b > trailing and b < trailing + 28) {
        return a + (b - trailing);
    }
    return if (tables.compositions.find(2, .{ a, b })) |found| @intCast(found[2]) else null;
}

/// The names of all characters, with aliases. They are compressed, so the
/// first question reads them all, and later ones find them in a table.
pub const Names = struct {
    /// Empty before the first question.
    known: std.StringHashMapUnmanaged(u21) = .empty,
    ranges: std.ArrayList(Range) = .empty,

    /// The names "prefix-code", for the codes from `first` to `last`.
    const Range = struct { prefix: []const u8, first: u21, last: u21 };

    const compressed = @embedFile("unicode_names.bin");
    const max_length = 100;

    /// The character with this name, in any case.
    pub fn find(self: *Names, arena: Allocator, name: []const u8) Allocator.Error!?u21 {
        if (self.known.count() == 0) try self.read(arena);
        if (name.len > max_length) return null;
        var buffer: [max_length]u8 = undefined;
        const upper = std.ascii.upperString(&buffer, name);
        if (self.known.get(upper)) |c| return c;

        const dash = std.mem.findScalarLast(u8, upper, '-') orelse return null;
        const digits = upper[dash + 1 ..];
        // Exactly as CPython writes it: no sign, underscore or zeros in front.
        if (digits.len < 4 or digits.len > 6 or digits.len > 4 and digits[0] == '0') return null;
        for (digits) |digit| if (!std.ascii.isHex(digit)) return null;
        const c = std.fmt.parseInt(u24, digits, 16) catch unreachable;
        for (self.ranges.items) |range| {
            if (c >= range.first and c <= range.last and std.mem.eql(u8, range.prefix, upper[0..dash])) return @intCast(c);
        }
        return null;
    }

    fn read(self: *Names, arena: Allocator) Allocator.Error!void {
        var input: std.Io.Reader = .fixed(compressed);
        var text: std.Io.Writer.Allocating = .init(arena);
        var stream: std.compress.flate.Decompress = .init(&input, .zlib, &.{});
        _ = stream.reader.streamRemaining(&text.writer) catch return error.OutOfMemory;
        try self.known.ensureTotalCapacity(arena, @intCast(std.mem.countScalar(u8, text.written(), '\n')));
        var c: u21 = 0;
        var lines = std.mem.tokenizeScalar(u8, text.written(), '\n');
        while (lines.next()) |line| {
            c += 1;
            const semicolon = std.mem.findScalar(u8, line, ';') orelse {
                self.known.putAssumeCapacity(line, c);
                continue;
            };
            const code = line[0..semicolon];
            const name = line[semicolon + 1 ..];
            if (std.mem.findScalar(u8, code, '-')) |minus| {
                try self.ranges.append(arena, .{ .prefix = name, .first = parse(code[0..minus]), .last = parse(code[minus + 1 ..]) });
            } else {
                c = parse(code);
                self.known.putAssumeCapacity(name, c);
            }
        }
    }
};

fn parse(code: []const u8) u21 {
    return std.fmt.parseInt(u21, code, 16) catch unreachable;
}

const testing = std.testing;

test "which characters names consist of" {
    for ("azAZ_") |c| try testing.expect(startsName(c) and continuesName(c));
    for ("09") |c| try testing.expect(!startsName(c) and continuesName(c));
    for (" $\x00\x7f") |c| try testing.expect(!startsName(c) and !continuesName(c));
    try testing.expect(startsName('é') and startsName('日') and startsName(0x20000) and !startsName(0x10ffff));
    // A mark can only follow.
    try testing.expect(!startsName(0x301) and continuesName(0x301));
}

test "names are normalized" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "ﬁ", "fi" },
        .{ "Å", "Å" },
        .{ "e\u{301}", "é" },
        // The dot below goes first, whatever the order.
        .{ "q\u{307}\u{323}", "q\u{323}\u{307}" },
        .{ "a\u{323}\u{302}", "ậ" },
        .{ "\u{1112}\u{1161}\u{11ab}", "한" },
        .{ "하\u{11ab}", "한" },
        .{ "日本", "日本" },
    }) |pair| try testing.expectEqualStrings(pair[1], try normalizeName(arena.allocator(), pair[0]));
}

test "characters by name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var names: Names = .{};
    for ([_]struct { []const u8, ?u21 }{
        .{ "BULLET", '•' },
        .{ "latin small letter a", 'a' },
        .{ "LINE FEED", '\n' },
        .{ "VS256", 0xe01ef },
        .{ "CJK UNIFIED IDEOGRAPH-65E5", '日' },
        .{ "CJK UNIFIED IDEOGRAPH-065E5", null },
        .{ "CJK UNIFIED IDEOGRAPH-0041", null },
        .{ "CJK UNIFIED IDEOGRAPH-", null },
        .{ "CJK UNIFIED IDEOGRAPH", null },
        .{ "HANGUL SYLLABLE HAN", '한' },
        .{ "NO SUCH CHARACTER", null },
        .{ "", null },
    }) |row| try testing.expectEqual(row[1], try names.find(arena.allocator(), row[0]));
}

//! The values of numbers and strings, from their source text.

const std = @import("std");
const ast = @import("ast.zig");
const unicode = @import("unicode.zig");
const Allocator = std.mem.Allocator;

/// `Invalid` comes with a message in CPython's words.
pub const Error = Allocator.Error || error{Invalid};

/// CPython's default for `sys.set_int_max_str_digits`.
const max_digits = 4300;

/// `text` is a token of the tokenizer, so its form is right.
pub fn number(arena: Allocator, text: []const u8, message: *[]const u8) Error!ast.Literal {
    const kept = try withoutUnderscores(arena, text);
    if (kept.len > 2 and kept[0] == '0') switch (std.ascii.toLower(kept[1])) {
        'x' => return .{ .int = try powerOfTwo(arena, kept[2..], 4) },
        'o' => return .{ .int = try powerOfTwo(arena, kept[2..], 3) },
        'b' => return .{ .int = try powerOfTwo(arena, kept[2..], 1) },
        else => {},
    };
    if (std.ascii.toLower(kept[kept.len - 1]) == 'j') {
        return .{ .complex = std.fmt.parseFloat(f64, kept[0 .. kept.len - 1]) catch unreachable };
    }
    if (std.mem.findAny(u8, kept, ".eE") != null) {
        return .{ .float = std.fmt.parseFloat(f64, kept) catch unreachable };
    }
    if (kept.len > max_digits) {
        message.* = try std.fmt.allocPrint(arena, "Exceeds the limit ({d} digits) for integer string conversion: value has {d} digits; " ++
            "use sys.set_int_max_str_digits() to increase the limit - Consider hexadecimal for huge integer literals to avoid decimal conversion limits.", .{ max_digits, kept.len });
        return error.Invalid;
    }
    return .{ .int = try decimal(arena, kept) };
}

fn withoutUnderscores(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, '_') == null) return text;
    const result = try arena.alloc(u8, text.len - std.mem.countScalar(u8, text, '_'));
    _ = std.mem.replace(u8, text, "_", "", result);
    return result;
}

/// The magnitude as `ast.Literal` has it, of digits with `bits` bits each.
fn powerOfTwo(arena: Allocator, digits: []const u8, bits: u4) Allocator.Error![]const u8 {
    var result: std.ArrayList(u8) = try .initCapacity(arena, digits.len * bits / 8 + 1);
    var pending: u16 = 0;
    var count: u4 = 0;
    var at = digits.len;
    while (at > 0) {
        at -= 1;
        pending |= @as(u16, std.fmt.charToDigit(digits[at], 16) catch unreachable) << count;
        count += bits;
        if (count >= 8) {
            result.appendAssumeCapacity(@truncate(pending));
            pending >>= 8;
            count -= 8;
        }
    }
    if (count > 0) result.appendAssumeCapacity(@truncate(pending));
    return std.mem.trimEnd(u8, result.items, "\x00");
}

fn decimal(arena: Allocator, digits: []const u8) Allocator.Error![]const u8 {
    var limbs: std.ArrayList(u32) = .empty;
    var at: usize = 0;
    while (at < digits.len) {
        // Nine digits at a time, and the first ones may be fewer.
        const count = (digits.len - at - 1) % 9 + 1;
        var carry: u64 = std.fmt.parseInt(u32, digits[at..][0..count], 10) catch unreachable;
        for (limbs.items) |*limb| {
            const product = @as(u64, limb.*) * 1_000_000_000 + carry;
            limb.* = @truncate(product);
            carry = product >> 32;
        }
        if (carry != 0) try limbs.append(arena, @intCast(carry));
        at += count;
    }
    for (limbs.items) |*limb| limb.* = std.mem.nativeToLittle(u32, limb.*);
    return std.mem.trimEnd(u8, std.mem.sliceAsBytes(limbs.items), "\x00");
}

/// The text of a string between its quotes, or of a part of an f-string. A
/// lone surrogate is encoded like any other character.
pub fn string(arena: Allocator, names: *unicode.Names, text: []const u8, message: *[]const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, text, '\\') == null) return text;
    var result: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var at: usize = 0;
    while (at < text.len) {
        if (text[at] != '\\' or at + 1 == text.len) {
            try result.append(arena, text[at]);
            at += 1;
            continue;
        }
        const start = at;
        const kind = text[at + 1];
        at += 2;
        const c: u21 = switch (kind) {
            '\n' => continue,
            '0'...'7' => octal(text, &at),
            'x' => try hexadecimal(arena, text, start, &at, 2, "truncated \\xXX escape", message),
            'u' => try hexadecimal(arena, text, start, &at, 4, "truncated \\uXXXX escape", message),
            'U' => try hexadecimal(arena, text, start, &at, 8, "truncated \\UXXXXXXXX escape", message),
            'N' => named: {
                if (at == text.len or text[at] != '{') return invalid(arena, text, start, at, "malformed \\N character escape", message);
                const end = std.mem.findScalarPos(u8, text, at, '}');
                if (end == null or end == at + 1) {
                    return invalid(arena, text, start, end orelse text.len, "malformed \\N character escape", message);
                }
                const name = text[at + 1 .. end.?];
                at = end.? + 1;
                break :named try names.find(arena, name) orelse
                    return invalid(arena, text, start, at, "unknown Unicode character name", message);
            },
            else => simple(kind) orelse {
                // Not an escape: both stay.
                try result.appendSlice(arena, text[start..at]);
                continue;
            },
        };
        var buffer: [4]u8 = undefined;
        try result.appendSlice(arena, buffer[0 .. std.unicode.wtf8Encode(c, &buffer) catch unreachable]);
    }
    return result.items;
}

/// The same for bytes, which know fewer escapes. `text` is ASCII.
pub fn bytes(arena: Allocator, text: []const u8, message: *[]const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, text, '\\') == null) return text;
    var result: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var at: usize = 0;
    while (at < text.len) {
        if (text[at] != '\\' or at + 1 == text.len) {
            result.appendAssumeCapacity(text[at]);
            at += 1;
            continue;
        }
        const start = at;
        const kind = text[at + 1];
        at += 2;
        switch (kind) {
            '\n' => {},
            '0'...'7' => result.appendAssumeCapacity(@truncate(octal(text, &at))),
            'x' => {
                const value = if (at + 2 <= text.len) std.fmt.charToDigit(text[at], 16) catch null else null;
                const low = if (value != null) std.fmt.charToDigit(text[at + 1], 16) catch null else null;
                if (low == null) {
                    message.* = try std.fmt.allocPrint(arena, "(value error) invalid \\x escape at position {d}", .{start});
                    return error.Invalid;
                }
                result.appendAssumeCapacity(value.? * 16 + low.?);
                at += 2;
            },
            else => if (simple(kind)) |c| {
                result.appendAssumeCapacity(@intCast(c));
            } else result.appendSliceAssumeCapacity(text[start..at]),
        }
    }
    return result.items;
}

fn simple(kind: u8) ?u21 {
    return switch (kind) {
        '\\', '\'', '"' => kind,
        'a' => 0x07,
        'b' => 0x08,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 0x0b,
        else => null,
    };
}

/// Up to three digits, of which the first one is in front of `at`.
fn octal(text: []const u8, at: *usize) u21 {
    var value: u21 = text[at.* - 1] - '0';
    for (0..2) |_| {
        if (at.* == text.len or text[at.*] < '0' or text[at.*] > '7') break;
        value = value * 8 + (text[at.*] - '0');
        at.* += 1;
    }
    return value;
}

fn hexadecimal(arena: Allocator, text: []const u8, start: usize, at: *usize, count: usize, reason: []const u8, message: *[]const u8) Error!u21 {
    var value: u32 = 0;
    for (0..count) |_| {
        const digit = if (at.* < text.len) std.fmt.charToDigit(text[at.*], 16) catch null else null;
        value = value * 16 + (digit orelse return invalid(arena, text, start, at.*, reason, message));
        at.* += 1;
    }
    if (value > 0x10ffff) return invalid(arena, text, start, at.*, "illegal Unicode character", message);
    return @intCast(value);
}

fn invalid(arena: Allocator, text: []const u8, start: usize, end: usize, reason: []const u8, message: *[]const u8) Error {
    const first = position(text[0..start]);
    message.* = try std.fmt.allocPrint(arena, "(unicode error) 'unicodeescape' codec can't decode bytes in position {d}-{d}: {s}", .{
        first, first + position(text[start..end]) - 1, reason,
    });
    return error.Invalid;
}

/// CPython writes other characters than ASCII as `\UXXXXXXXX` before it
/// decodes a string, and its positions count these.
fn position(text: []const u8) usize {
    var result: usize = 0;
    for (text) |byte| {
        if (byte < 0x80) result += 1 else if (byte >= 0xc0) result += 10;
    }
    return result;
}

const testing = std.testing;

fn expectInt(expected: []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    try testing.expectEqualSlices(u8, expected, (try number(arena.allocator(), text, &message)).int);
}

test "integers" {
    try expectInt("", "0");
    try expectInt("", "0_0");
    try expectInt("\xff", "0xf_f");
    try expectInt("\x78\x56\x34\x12", "0x12345678");
    try expectInt("\xff\x01", "0o777");
    try expectInt("\x05", "0B1_01");
    try expectInt("\x00\xca\x9a\x3b", "1_000_000_000");
    try expectInt(&(@as([16]u8, @splat(0)) ++ .{1}), "340282366920938463463374607431768211456");
}

test "numbers with a fraction" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    for ([_]struct { []const u8, f64 }{
        .{ "1.", 1 }, .{ ".5", 0.5 }, .{ "1_0e1_0", 1e11 }, .{ "1e99999999999999999999", std.math.inf(f64) }, .{ "0777.5", 777.5 },
    }) |row| try testing.expectEqual(row[1], (try number(arena.allocator(), row[0], &message)).float);
    try testing.expectEqual(777, (try number(arena.allocator(), "0777j", &message)).complex);
}

test "strings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    var names: unicode.Names = .{};
    for ([_][2][]const u8{
        .{ "é", "é" },
        .{ "\\\\\\'\\n\\\nb\\d\\", "\\'\nb\\d\\" },
        .{ "\\0\\101\\777\\18", "\x00A\u{1ff}\x018" },
        .{ "\\xe9\\u65e5\\U0001f600\\ud800", "é日😀\xed\xa0\x80" },
        .{ "\\N{BULLET}.", "•." },
    }) |row| try testing.expectEqualStrings(row[1], try string(arena.allocator(), &names, row[0], &message));
    for ([_][2][]const u8{
        .{ "ab\\x1", "position 2-4: truncated \\xXX escape" },
        .{ "é\\u12", "position 10-13: truncated \\uXXXX escape" },
        .{ "\\U00110000", "position 0-9: illegal Unicode character" },
        .{ "\\N", "position 0-1: malformed \\N character escape" },
        .{ "\\N{no such}", "position 0-10: unknown Unicode character name" },
    }) |row| {
        try testing.expectError(error.Invalid, string(arena.allocator(), &names, row[0], &message));
        try testing.expectStringEndsWith(message, row[1]);
    }
    try testing.expectEqualStrings("\xff\x00\\u1\\", try bytes(arena.allocator(), "\\xff\\400\\u1\\", &message));
    try testing.expectError(error.Invalid, bytes(arena.allocator(), "a\\x1", &message));
    try testing.expectEqualStrings("(value error) invalid \\x escape at position 1", message);
}

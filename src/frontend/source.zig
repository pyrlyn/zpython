//! Turns the bytes of a Python file into the text that the tokenizer reads:
//! UTF-8 with "\n" at the end of each line.

const std = @import("std");
const Failure = @import("ast.zig").Failure;
const countCharacters = @import("tokenizer.zig").countCharacters;
const Allocator = std.mem.Allocator;

pub const Source = struct {
    text: []const u8,
    /// Set if a later line is not UTF-8; `text` ends before that line then.
    /// CPython decodes line by line, so a mistake in front of it comes first.
    invalid: ?Failure = null,
};

pub const Result = union(enum) {
    source: Source,
    failure: Failure,
};

const Encoding = enum { utf8, latin1, ascii };

/// Names as `encodingName` writes them.
const encodings: std.StaticStringMap(Encoding) = .initComptime(.{
    .{ "utf-8", .utf8 },
    .{ "utf8", .utf8 },
    .{ "u8", .utf8 },
    .{ "iso-8859-1", .latin1 },
    .{ "iso8859-1", .latin1 },
    .{ "latin1", .latin1 },
    .{ "latin", .latin1 },
    .{ "l1", .latin1 },
    .{ "cp819", .latin1 },
    .{ "ascii", .ascii },
    .{ "us-ascii", .ascii },
});

pub fn decode(arena: Allocator, file: []const u8) Allocator.Error!Result {
    if (std.mem.findScalar(u8, file, 0) != null) {
        return .{ .failure = .{ .type = "SyntaxError", .message = "source code string cannot contain null bytes", .line = 0, .column = 0 } };
    }
    const mark = "\xef\xbb\xbf";
    const marked = std.mem.startsWith(u8, file, mark);
    const bytes = file[if (marked) mark.len else 0..];

    var encoding: Encoding = .utf8;
    if (declaration(bytes)) |found| {
        const name = try encodingName(arena, found.name);
        encoding = encodings.get(name) orelse return .{ .failure = .{
            .type = "SyntaxError",
            .message = try std.fmt.allocPrint(arena, "unknown encoding: {s}", .{found.name}),
            .line = 0,
            .column = 0,
        } };
        if (marked and encoding != .utf8) return .{ .failure = .{
            .type = "SyntaxError",
            .message = try std.fmt.allocPrint(arena, "encoding problem: {s} with BOM", .{name}),
            .line = found.line,
            .column = 0,
        } };
    }

    var text: std.ArrayList(u8) = try .initCapacity(arena, bytes.len + 1);
    var at: usize = 0;
    while (at < bytes.len) {
        const c = bytes[at];
        if (c == '\r') {
            if (at + 1 == bytes.len or bytes[at + 1] != '\n') try text.append(arena, '\n');
            at += 1;
        } else if (c < 0x80) {
            try text.append(arena, c);
            at += 1;
        } else switch (encoding) {
            .utf8 => {
                const length = sequence(bytes[at..]) orelse return .{ .source = try invalid(arena, text.items, c) };
                try text.appendSlice(arena, bytes[at..][0..length]);
                at += length;
            },
            .latin1 => {
                try text.appendSlice(arena, &.{ 0xc0 | (c >> 6), 0x80 | (c & 0x3f) });
                at += 1;
            },
            .ascii => return .{ .failure = .{
                .type = "SyntaxError",
                .message = try std.fmt.allocPrint(arena, "'ascii' codec can't decode byte 0x{x:0>2} in position {d}: ordinal not in range(128)", .{ c, at }),
                .line = 0,
                .column = 0,
            } },
        }
    }
    if (text.items.len != 0 and text.items[text.items.len - 1] != '\n') try text.append(arena, '\n');
    return .{ .source = .{ .text = text.items } };
}

/// The length of the character at the start, or null if this is not UTF-8.
fn sequence(bytes: []const u8) ?usize {
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (length > bytes.len) return null;
    _ = std.unicode.utf8Decode(bytes[0..length]) catch return null;
    return length;
}

fn invalid(arena: Allocator, text: []const u8, byte: u8) Allocator.Error!Source {
    const start = if (std.mem.findScalarLast(u8, text, '\n')) |newline| newline + 1 else 0;
    const line: u32 = @intCast(std.mem.countScalar(u8, text, '\n') + 1);
    return .{ .text = text[0..start], .invalid = .{
        .type = "SyntaxError",
        .message = try std.fmt.allocPrint(arena, "Non-UTF-8 code starting with '\\x{x:0>2}' on line {d}, " ++
            "but no encoding declared; see https://peps.python.org/pep-0263/ for details", .{ byte, line }),
        .line = line,
        .column = countCharacters(text[start..]) + 1,
    } };
}

const Declaration = struct { name: []const u8, line: u32 };

/// The encoding that a comment in the first two lines names (PEP 263).
fn declaration(bytes: []const u8) ?Declaration {
    var lines = std.mem.splitAny(u8, bytes[0..@min(bytes.len, 1 << 12)], "\r\n");
    var line: u32 = 1;
    while (line <= 2) : (line += 1) {
        const content = lines.next() orelse return null;
        // "\r\n" is one end of a line.
        if (lines.index) |index| {
            if (bytes[index - 1] == '\r' and index < bytes.len and bytes[index] == '\n') lines.index = index + 1;
        }
        const trimmed = std.mem.trimStart(u8, content, " \t\x0c");
        if (trimmed.len == 0) continue;
        if (trimmed[0] != '#') return null;
        var rest = trimmed;
        while (std.mem.find(u8, rest, "coding")) |found| {
            rest = rest[found + "coding".len ..];
            if (rest.len == 0 or rest[0] != ':' and rest[0] != '=') continue;
            const name = std.mem.trimStart(u8, rest[1..], " \t");
            var length: usize = 0;
            while (length < name.len and (std.ascii.isAlphanumeric(name[length]) or std.mem.findScalar(u8, "-_.", name[length]) != null)) length += 1;
            if (length != 0) return .{ .name = name[0..length], .line = line };
        }
    }
    return null;
}

/// The name as CPython compares it: in lower case, with "-", and without what
/// Emacs adds, as in "utf-8-unix".
fn encodingName(arena: Allocator, declared: []const u8) Allocator.Error![]const u8 {
    const name = try std.ascii.allocLowerString(arena, declared);
    std.mem.replaceScalar(u8, name, '_', '-');
    if (isVariant(name, "utf-8")) return "utf-8";
    for ([_][]const u8{ "latin-1", "iso-8859-1", "iso-latin-1" }) |latin| {
        if (isVariant(name, latin)) return "iso-8859-1";
    }
    return name;
}

fn isVariant(name: []const u8, of: []const u8) bool {
    return std.mem.startsWith(u8, name, of) and (name.len == of.len or name[of.len] == '-');
}

const testing = std.testing;

fn expectText(expected: []const u8, file: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try decode(arena.allocator(), file);
    try testing.expectEqual(null, result.source.invalid);
    try testing.expectEqualStrings(expected, result.source.text);
}

fn expectFailure(line: u32, column: u32, message: []const u8, file: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const failure = switch (try decode(arena.allocator(), file)) {
        .failure => |failure| failure,
        .source => |source| source.invalid.?,
    };
    try testing.expectStringStartsWith(failure.message, message);
    try testing.expectEqual(line, failure.line);
    try testing.expectEqual(column, failure.column);
}

test "ends of lines" {
    try expectText("", "");
    try expectText("a\nb\n\nc\n", "a\r\nb\r\rc");
    try expectText("a\n", "\xef\xbb\xbfa\n");
}

test "encodings" {
    try expectText("# coding: Latin_1\n\"é\"\n", "# coding: Latin_1\n\"\xe9\"");
    try expectText("\n# vim: set fileencoding=iso-8859-1-unix :\né\n", "\r\n# vim: set fileencoding=iso-8859-1-unix :\r\n\xe9");
    try expectText("# coding: utf-8-sig\né\n", "# coding: utf-8-sig\né\n");
    try expectFailure(3, 1, "Non-UTF-8 code starting with '\\xe9' on line 3", "a\n# coding: latin-1\n\xe9\n");
    try expectFailure(1, 3, "Non-UTF-8 code starting with '\\xe0'", "é \xe0\x80\x80");
    try expectFailure(1, 1, "Non-UTF-8 code starting with '\\xed'", "\xed\xa0\x80");
    try expectFailure(0, 0, "unknown encoding: no-such", "# coding: no-such");
    try expectFailure(0, 0, "'ascii' codec can't decode byte 0xc3 in position 16", "# coding: ascii\n\xc3");
    try expectFailure(1, 0, "encoding problem: iso-8859-1 with BOM", "\xef\xbb\xbf# coding: latin-1");
    try expectFailure(0, 0, "source code string cannot contain null bytes", "a\x00");
}

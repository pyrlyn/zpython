//! Writes a syntax tree as `ast.dump(tree, include_attributes=True)` does.

const std = @import("std");
const ast = @import("ast.zig");
const printable = @import("printable.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Error = Writer.Error || Allocator.Error;

/// `gpa` is for integers that no machine type holds.
pub fn dump(gpa: Allocator, module: ast.Module, out: *Writer) Error!void {
    try value(gpa, out, module);
}

fn value(gpa: Allocator, out: *Writer, item: anytype) Error!void {
    const T = @TypeOf(item);
    switch (T) {
        bool => return out.writeByte(if (item) '1' else '0'),
        u32 => return out.print("{d}", .{item}),
        []const u8 => return string(out, item),
        ast.Literal => return literal(gpa, out, item),
        ast.Conversion => return if (item == .none) out.writeAll("-1") else out.print("{d}", .{@backingInt(item)}),
        else => {},
    }
    switch (@typeInfo(T)) {
        .@"enum" => try out.print("{t}()", .{item}),
        .optional => if (item) |some| try value(gpa, out, some) else try out.writeAll("None"),
        .pointer => |pointer| switch (pointer.size) {
            .one => try value(gpa, out, item.*),
            else => {
                try out.writeByte('[');
                for (item, 0..) |element, i| {
                    if (i != 0) try out.writeAll(", ");
                    try value(gpa, out, element);
                }
                try out.writeByte(']');
            },
        },
        .@"struct" => {
            var separator: []const u8 = "";
            if (@hasField(T, "kind")) {
                switch (item.kind) {
                    inline else => |fields_of_class, class| {
                        try out.print("{t}(", .{class});
                        try fields(gpa, out, fields_of_class, &separator);
                    },
                }
            } else {
                try out.writeAll(T.class ++ "(");
                try fields(gpa, out, item, &separator);
            }
            if (@hasField(T, "position")) try fields(gpa, out, item.position, &separator);
            try out.writeByte(')');
        },
        else => comptime unreachable,
    }
}

fn fields(gpa: Allocator, out: *Writer, item: anytype, separator: *[]const u8) Error!void {
    const info = @typeInfo(@TypeOf(item)).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        const field = @field(item, name);
        // ast.dump leaves out what a constructor would fill in.
        const omitted = switch (Field) {
            ast.Position => true,
            ast.Context => field == .Load,
            []const u8 => false,
            else => switch (@typeInfo(Field)) {
                .optional => field == null,
                .pointer => |pointer| pointer.size == .slice and field.len == 0,
                else => false,
            },
        };
        if (!omitted) {
            try out.print("{s}{s}=", .{ separator.*, name });
            separator.* = ", ";
            try value(gpa, out, field);
        }
    }
}

fn literal(gpa: Allocator, out: *Writer, item: ast.Literal) Error!void {
    switch (item) {
        .None, .True, .False, .Ellipsis => try out.print("{t}", .{item}),
        .int => |digits| try integer(gpa, out, digits),
        .float => |number| try float(out, number, ".0"),
        .complex => |imaginary| {
            try float(out, imaginary, "");
            try out.writeByte('j');
        },
        .str => |text| try string(out, text),
        .bytes => |data| {
            const quote = quoteFor(data);
            try out.writeByte('b');
            try out.writeByte(quote);
            for (data) |byte| try character(out, byte, byte < 0x7F, quote);
            try out.writeByte(quote);
        },
    }
}

fn integer(gpa: Allocator, out: *Writer, digits: []const u8) Error!void {
    if (digits.len <= 16) {
        var buffer: [16]u8 = @splat(0);
        @memcpy(buffer[0..digits.len], digits);
        return out.print("{d}", .{std.mem.readInt(u128, &buffer, .little)});
    }
    const Limb = std.math.big.Limb;
    const limbs = try gpa.alloc(Limb, digits.len / @sizeOf(Limb) + 1);
    defer gpa.free(limbs);
    @memset(limbs, 0);
    for (digits, 0..) |digit, i| {
        limbs[i / @sizeOf(Limb)] |= @as(Limb, digit) << @intCast(8 * (i % @sizeOf(Limb)));
    }
    var len = limbs.len;
    while (limbs[len - 1] == 0) len -= 1;
    const number: std.math.big.int.Const = .{ .limbs = limbs[0..len], .positive = true };
    const text = try number.toStringAlloc(gpa, 10, .lower);
    defer gpa.free(text);
    try out.writeAll(text);
}

/// Python's `repr` of a float that is not negative: the shortest digits that
/// read back as the same number, with an exponent below 1e-4 and from 1e16.
fn float(out: *Writer, number: f64, integral_suffix: []const u8) Writer.Error!void {
    if (std.math.isInf(number)) return out.writeAll("inf");
    var buffer: [std.fmt.float.bufferSize(.scientific, f64)]u8 = undefined;
    const text = std.fmt.float.render(&buffer, number, .{ .mode = .scientific }) catch unreachable;
    const e = std.mem.findScalar(u8, text, 'e').?;
    const exponent = std.fmt.parseInt(i32, text[e + 1 ..], 10) catch unreachable;
    if (exponent < -4 or exponent >= 16) {
        return out.print("{s}e{c}{d:0>2}", .{ text[0..e], @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
    }
    // The digits without the point, which stands after the first one.
    if (e > 1) buffer[1] = buffer[0];
    const digits = if (e > 1) buffer[1..e] else buffer[0..1];
    if (exponent < 0) {
        try out.writeAll("0.");
        try out.splatByteAll('0', @intCast(-exponent - 1));
        return out.writeAll(digits);
    }
    const whole: usize = @intCast(exponent + 1);
    if (digits.len > whole) return out.print("{s}.{s}", .{ digits[0..whole], digits[whole..] });
    try out.writeAll(digits);
    try out.splatByteAll('0', whole - digits.len);
    try out.writeAll(integral_suffix);
}

/// Python's `repr` of a string.
fn string(out: *Writer, text: []const u8) Writer.Error!void {
    const quote = quoteFor(text);
    try out.writeByte(quote);
    var rest = text;
    while (rest.len != 0) {
        // The reader has checked the string.
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch unreachable;
        const code = std.unicode.wtf8Decode(rest[0..len]) catch unreachable;
        if (code < 0x80) {
            try character(out, @intCast(code), code < 0x7F, quote);
        } else if (isPrintable(code)) {
            try out.writeAll(rest[0..len]);
        } else if (code <= 0xFF) {
            try out.print("\\x{x:0>2}", .{code});
        } else if (code <= 0xFFFF) {
            try out.print("\\u{x:0>4}", .{code});
        } else {
            try out.print("\\U{x:0>8}", .{code});
        }
        rest = rest[len..];
    }
    try out.writeByte(quote);
}

fn quoteFor(text: []const u8) u8 {
    return if (std.mem.findScalar(u8, text, '\'') != null and std.mem.findScalar(u8, text, '"') == null) '"' else '\'';
}

/// Writes a byte of a string or bytes literal, escaped if necessary.
fn character(out: *Writer, byte: u8, plain: bool, quote: u8) Writer.Error!void {
    switch (byte) {
        '\t' => try out.writeAll("\\t"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        else => {
            if (byte < ' ' or !plain) return out.print("\\x{x:0>2}", .{byte});
            if (byte == quote or byte == '\\') try out.writeByte('\\');
            try out.writeByte(byte);
        },
    }
}

fn isPrintable(code: u21) bool {
    // An odd number of changes up to here means that the last one was to true.
    return std.sort.upperBound(u21, &printable.changes, code, struct {
        fn order(wanted: u21, change: u21) std.math.Order {
            return std.math.order(wanted, change);
        }
    }.order) % 2 == 1;
}

const testing = std.testing;

fn expectLiteral(expected: []const u8, item: ast.Literal) !void {
    var buffer: [1024]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    try literal(testing.allocator, &out, item);
    try testing.expectEqualStrings(expected, out.buffered());
}

test "numbers as Python writes them" {
    try expectLiteral("0", .{ .int = "" });
    try expectLiteral("256", .{ .int = "\x00\x01" });
    try expectLiteral("340282366920938463463374607431768211456", .{ .int = &(@as([16]u8, @splat(0)) ++ .{1}) });
    try expectLiteral("0.0", .{ .float = 0 });
    try expectLiteral("1.0", .{ .float = 1 });
    try expectLiteral("120.0", .{ .float = 120 });
    try expectLiteral("12.5", .{ .float = 12.5 });
    try expectLiteral("0.0001", .{ .float = 1e-4 });
    try expectLiteral("1.5e-05", .{ .float = 1.5e-5 });
    try expectLiteral("9007199254740992.0", .{ .float = 9007199254740992 });
    try expectLiteral("1e+16", .{ .float = 1e16 });
    try expectLiteral("5e-324", .{ .float = 5e-324 });
    try expectLiteral("1.7976931348623157e+308", .{ .float = std.math.floatMax(f64) });
    try expectLiteral("inf", .{ .float = std.math.inf(f64) });
    try expectLiteral("1j", .{ .complex = 1 });
    try expectLiteral("0.5j", .{ .complex = 0.5 });
}

test "strings as Python writes them" {
    try expectLiteral("''", .{ .str = "" });
    try expectLiteral("\"it's\"", .{ .str = "it's" });
    try expectLiteral("'\\'\"'", .{ .str = "'\"" });
    try expectLiteral("'\\\\\\t\\n\\r\\x00\\x7f'", .{ .str = "\\\t\n\r\x00\x7f" });
    try expectLiteral("'\u{e9}\\x85\\u2028\u{1f600}\\U0010ffff\\ud800'", .{ .str = "\u{e9}\u{85}\u{2028}\u{1f600}\u{10ffff}\xed\xa0\x80" });
    try expectLiteral("b\"\\xff'\"", .{ .bytes = "\xff'" });
}
